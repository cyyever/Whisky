#!/usr/bin/env bash
# Reproduce a delayed GUI queue replaying APP_DEACTIVATED after activation.
# Uses a disposable bottle and briefly switches the desktop focus to Finder.
# Usage: tests/app-activation-stale-test.sh [all|i686|x86_64]
# WHISKY_WINE=/absolute/path/to/build/wine selects an uninstalled build.
# Requires Accessibility and Screen Recording permission; unavailable focus
# control or an unobserved round trip is an error, never a passing test.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/common.sh"

WORK=$(mktemp -d /private/tmp/whisky-focus-stale.XXXXXX)
mkdir "$WORK/prefix"
eval "$(bottle_shellenv "$WORK/prefix")"
export WINEDEBUG="${WINEDEBUG:--all,+event}"
export WINEDLLOVERRIDES="winemenubuilder.exe=d"
COMPILER_DIR=$(whisky_llvm_mingw_dir)
echo "Focus regression results: $WORK (WINEMSYNC=$WINEMSYNC)"

for arch in i686 x86_64; do
    "$COMPILER_DIR/$arch-w64-mingw32-clang" -std=gnu23 -O2 -Wall -Wextra \
        "$PROJECT_DIR/tests/app-activation-stale-test.c" -luser32 \
        -o "$WORK/probe-$arch.exe"
done
clang -fobjc-arc -Wall -Wextra -framework AppKit -framework ApplicationServices \
    "$PROJECT_DIR/tests/lib/focus-window.m" -o "$WORK/focus-window"
"$WORK/focus-window" --check

python3 - "$WORK" "${1:-all}" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import time

work = Path(sys.argv[1])
wine = os.environ.get("WHISKY_WINE", "wine")
server = os.environ.get("WHISKY_WINESERVER", "wineserver")
if "WHISKY_WINE" in os.environ and "WHISKY_WINESERVER" not in os.environ:
    # build/wine can be a symlink into build/tools/wine; its server is still
    # build/server/wineserver, beside the launcher path supplied by the caller.
    parent = Path(wine).absolute().parent
    server = str(parent / "server/wineserver" if (parent / "server/wineserver").exists()
                 else parent / "wineserver")
architectures = ["i686", "x86_64"]
if sys.argv[2] != "all":
    if sys.argv[2] not in architectures:
        sys.exit("Expected all, i686, or x86_64")
    architectures = [sys.argv[2]]


def wait_text(process, log, marker, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if marker in log.read_text(errors="replace").splitlines():
            return
        if process.poll() is not None:
            raise RuntimeError(f"Probe exited before {marker}; see {log}")
        time.sleep(0.05)
    raise RuntimeError(f"Timeout waiting for {marker}; see {log}")


failures = 0
try:
    print("Initializing disposable bottle...", flush=True)
    with (work / "initialize.log").open("w") as output:
        subprocess.run([wine, "cmd", "/c", "exit", "0"], stdout=output,
                       stderr=subprocess.STDOUT, timeout=180, check=True)
    for arch in architectures:
        log = work / f"{arch}.log"
        print(f"Switching {arch} probe to Finder and back...", flush=True)
        with log.open("w") as output:
            process = subprocess.Popen([wine, str(work / f"probe-{arch}.exe")],
                                       stdout=output, stderr=subprocess.STDOUT)
            try:
                wait_text(process, log, "READY", 60)
                subprocess.run([str(work / "focus-window"), "activation-stale-event"],
                               timeout=10, check=True)
                wait_text(process, log, "ARMED", 10)
                subprocess.run([str(work / "focus-window"), "--away"], timeout=10, check=True)
                wait_text(process, log, "DEACTIVATED", 10)
                # The probe can finish immediately when activation is delivered,
                # before the native helper gets a chance to click its title bar.
                focus = subprocess.run([str(work / "focus-window"), "activation-stale-event"],
                                       timeout=10)
                if focus.returncode and not any(marker in log.read_text(errors="replace")
                                                for marker in ("PASS ", "FAIL ")):
                    raise RuntimeError(f"Could not restore probe focus; see {log}")
                # The probe itself allows 45 seconds for the event handshake,
                # plus bounded worker cleanup. Let it report its own verdict.
                code = process.wait(timeout=60)
                contents = log.read_text(errors="replace")
                passed = code == 0 and "WORKER_DRAINED" in contents and "PASS " in contents
                failures += not passed
                interval = contents.split("\nFOCUS_RESTORED\n", 1)[-1].split("\nWORKER_DRAINED\n", 1)[0]
                deliveries = interval.count("macdrv_handle_event APP_DEACTIVATED ")
                print(f"{'PASS' if passed else 'FAIL'} {arch}: exit={code}, "
                      f"late_deactivation_handlers={deliveries}, log={log}", flush=True)
                if not passed:
                    print(contents, flush=True)
            finally:
                if process.poll() is None:
                    process.terminate()
except (OSError, RuntimeError, subprocess.SubprocessError) as error:
    print(f"INCOMPLETE: {error}", file=sys.stderr)
    failures += 1
finally:
    # This server belongs only to the disposable prefix created above.
    # -k returns 1 when the server already exited. -w verifies it is gone.
    subprocess.run([server, "-k"], timeout=10, check=False)
    subprocess.run([server, "-w"], timeout=10, check=True)
sys.exit(bool(failures))
PY
