#!/usr/bin/env bash
# Run silent audio exit regressions in a disposable bottle. WINEMSYNC=0 tests server waits.
# WHISKY_WINE=/absolute/path/to/build/wine selects an uninstalled Wine build.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/lib/common.sh"

WORK=$(mktemp -d /private/tmp/whisky-audio-exit.XXXXXX)
mkdir "$WORK/prefix"
eval "$(bottle_shellenv "$WORK/prefix")"
export WINEDEBUG=-all
export WINEDLLOVERRIDES="winemenubuilder.exe=d"
COMPILER_DIR=$(whisky_llvm_mingw_dir)
echo "Audio exit results: $WORK (WINEMSYNC=$WINEMSYNC)"

for arch in i686 x86_64; do
    "$COMPILER_DIR/$arch-w64-mingw32-clang" -std=gnu23 -O2 -Wall -Wextra \
        "$PROJECT_DIR/tests/audio/coreaudio-exit-test.c" -lole32 -luuid \
        -o "$WORK/audio-exit-$arch.exe"
done

python3 - "$WORK" "${1:-all}" <<'PY'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

work = Path(sys.argv[1])
wine = os.environ.get("WHISKY_WINE", "wine")
modes = ["normal", "process-exit", "terminate-thread", "terminate-timer"]
if sys.argv[2] != "all":
    if sys.argv[2] not in modes:
        sys.exit("Expected normal, process-exit, terminate-thread, terminate-timer, or all")
    modes = [sys.argv[2]]


def run(command, name, timeout, inspect_timer=False):
    log = work / (name + ".log")
    with log.open("wb") as output:
        process = subprocess.Popen(command, stdout=output, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        try:
            if inspect_timer:
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline and process.poll() is None:
                    if "TIMER_TERMINATED" in log.read_text(errors="replace"):
                        break
                    time.sleep(0.05)
                if "TIMER_TERMINATED" not in log.read_text(errors="replace"):
                    raise RuntimeError(f"Timer termination was not reached, see {log}")
                subprocess.run(["sample", str(process.pid), "1", "10", "-file",
                                str(work / (name + ".sample"))],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=8, check=True)
            return process.wait(timeout=timeout), log
        except subprocess.TimeoutExpired:
            # A Windows process can signal termination before native pthread cleanup
            # finishes. Wait for the Unix process, and preserve its stack on a hang.
            try:
                subprocess.run(["sample", str(process.pid), "1", "10", "-file",
                                str(work / (name + ".sample"))],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               timeout=8, check=False)
            except (OSError, subprocess.TimeoutExpired):
                pass
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
            return 124, log
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()


failures = 0
try:
    code, log = run([wine, "cmd", "/c", "exit", "0"], "initialize", 90)
    if code:
        sys.exit(f"Bottle initialization failed ({code}), see {log}")
    for arch in ("i686", "x86_64"):
        for mode in modes:
            name = f"{arch}-{mode}"
            expected = 37 if mode in ("process-exit", "terminate-thread") else 0
            code, log = run([wine, str(work / f"audio-exit-{arch}.exe"), mode], name, 15,
                            inspect_timer=mode == "terminate-timer")
            started = "AUDIO_READY" in log.read_text(errors="replace")
            passed = code == expected and started
            timer_status = ""
            if mode == "terminate-timer":
                stack = (work / (name + ".sample")).read_text()
                timer_exited = "_os_workgroup_tsd_cleanup" not in stack and ": audio_client_timer" not in stack
                passed &= timer_exited
                timer_status = f", native_timer_exited={timer_exited}"
            failures += not passed
            print(f"{'PASS' if passed else 'FAIL'} {name}: exit={code}, "
                  f"expected={expected}, audio_ready={started}{timer_status}, log={log}", flush=True)
finally:
    subprocess.run(["wineserver", "-k"], timeout=10, check=False)
sys.exit(bool(failures))
PY
