#!/bin/bash
#
# clang-tidy-scan.sh <dxvk|mesa|wine> [file-regex]
#
# Runs the repo's curated clang-tidy check set (see .clang-tidy at the root)
# against one vendored backend. For dxvk/mesa it uses the compile_commands.json
# emitted by meson; for wine it directly scans Whisky's patched C23 Unixlib and
# arm64 wineserver sources without needing bear. Writes a teed report to the
# scratch dir. Analysis only: never builds, never applies fixes.
#
# Backends:
#   dxvk        vendor/dxvk/build.w64    — D3D9/D3D11, C++, mingw cross (UPSTREAM)
#   mesa        vendor/mesa/build-x86_64 — KosmicKrisp Vulkan driver, C (UPSTREAM)
#   wine        vendor/proton-wine       — Whisky-patched Wine Unixlib & arm64 wineserver (C23)

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# The ARM Homebrew llvm keg carries clang-tidy / run-clang-tidy.
export PATH="/opt/homebrew/opt/llvm/bin:$PATH"
require_tools clang-tidy run-clang-tidy

cd "$PROJECT_DIR"

backend="${1:-}"
regex="${2:-}"

# Report sink: session scratchpad if the harness provided one, else repo scratch.
SCRATCH="${WHISKY_SCRATCH:-$PROJECT_DIR/scratchpad}"
mkdir -p "$SCRATCH"
report="$SCRATCH/clang-tidy-${backend}.txt"

usage() {
    echo "usage: clang-tidy-scan.sh <dxvk|mesa|wine> [file-regex]" >&2
    exit 2
}

# compute_toolchain_args <build_dir> <file_regex>
#
# Emits (one per line) the -extra-arg-before / -extra-arg flags that let the
# llvm-keg clang-tidy actually PARSE this backend's TUs — without them the
# static analyzer never runs, it just dies on "file not found".
#
# Why it's needed: the compile_commands.json was emitted for a *different*
# compiler than clang-tidy's clang — x86_64-w64-mingw32-g++ for the PE code
# (DXVK), Apple clang (`-arch x86_64`) for Mesa. clang doesn't know those compilers' builtin
# `-isystem` dirs or their implied target, so <cstdint>/<dlfcn.h>/<windows.h>
# all vanish. We ask the *real* compiler for its search dirs and target, then
# feed them back to clang-tidy.
#
# The profile (mingw cross vs macOS native) is auto-detected from the first DB
# entry matching the scan regex — backend subtrees are single-toolchain, so one
# profile fits a scoped scan.
compute_toolchain_args() {
    local build_dir="$1" regex="$2"
    local db="$build_dir/compile_commands.json"
    [ -f "$db" ] || return 0

    # Representative TU: real compiler (leading ccache stripped), -arch, and
    # language, parsed from the first entry whose canonical path matches regex.
    local info comp arch lang
    info=$(python3 - "$db" "$regex" <<'PY'
import json, os, re, shlex, sys
db, rx = sys.argv[1], re.compile(sys.argv[2])
entries = json.load(open(db))
pick = None
for e in entries:
    absf = os.path.normpath(os.path.join(e["directory"], e["file"]))
    if rx.search(absf):
        pick = e
        break
pick = pick or entries[0]
toks = shlex.split(pick["command"]) if pick.get("command") else pick["arguments"]
i = 0
while i < len(toks) and (toks[i].endswith("ccache") or toks[i].endswith("sccache")):
    i += 1
comp = toks[i]
arch = ""
for j, t in enumerate(toks):
    if t == "-arch" and j + 1 < len(toks):
        arch = toks[j + 1]
ext = pick["file"].rsplit(".", 1)[-1].lower()
lang = "c++" if ext in ("cpp", "cc", "cxx", "c++", "mm") else "c"
print(comp)
print(arch)
print(lang)
PY
)
    { read -r comp; read -r arch; read -r lang; } <<<"$info"
    [ -n "$comp" ] || return 0

    # Probe the real compiler for its builtin system-include search dirs. Probe
    # as C++ so C++ TUs get their stdlib (the C dirs are a subset, harmless to C
    # TUs). Drop the gcc-internal include/ + include-fixed/ dirs: they hold GCC's
    # own intrinsic headers (adxintrin.h, ia32intrin.h, ... full of
    # __builtin_ia32_* that clang doesn't define) — clang must use its own
    # resource-dir copies instead.
    local probe_arch=()
    [ -n "$arch" ] && probe_arch=(-arch "$arch")
    local dirs
    dirs=$(echo | "$comp" "${probe_arch[@]+"${probe_arch[@]}"}" -E -Wp,-v -xc++ - 2>&1 \
        | awk '/#include <\.\.\.> search starts here:/{f=1;next}/End of search list/{f=0}f{sub(/^ +/,"");sub(/ \(framework directory\)$/,"");print}' \
        | grep -vE '/lib/gcc/[^/]+/[0-9][^/]*/include(-fixed)?$' || true)

    # Target: mingw needs the cross triple (so _WIN32 etc. are predefined and the
    # mingw headers' #ifdef __MINGW32__ paths compile); native macOS needs the
    # SDK sysroot so <dlfcn.h> and the frameworks resolve.
    local triple
    triple=$("$comp" -dumpmachine 2>/dev/null || true)
    if printf '%s' "$triple" | grep -q mingw; then
        printf -- '-extra-arg-before=--target=%s\n' "$triple"
    else
        printf -- '-extra-arg-before=--target=%s-apple-macos\n' "${arch:-x86_64}"
        local sdk
        sdk=$(xcrun --show-sdk-path 2>/dev/null || true)
        if [ -n "$sdk" ]; then
            printf -- '-extra-arg-before=-isysroot\n'
            printf -- '-extra-arg-before=%s\n' "$sdk"
        fi
    fi
    local d
    while IFS= read -r d; do
        [ -n "$d" ] && printf -- '-extra-arg-before=-isystem%s\n' "$d"
    done <<<"$dirs"

    # Let clang tolerate the gcc-only flags/attributes left in the compile
    # command rather than erroring out of the whole TU.
    printf -- '%s\n' '-extra-arg=-Wno-unknown-warning-option' \
        '-extra-arg=-Qunused-arguments' \
        '-extra-arg=-Wno-unknown-attributes'
}

case "$backend" in
    dxvk)
        builddir="vendor/dxvk/build.w64"
        default_regex="vendor/dxvk/src/"
        ;;
    mesa)
        builddir="vendor/mesa/build-x86_64"
        default_regex="vendor/mesa/src/kosmickrisp/"
        ;;
    wine)
        sdk="$(xcrun --show-sdk-path)"
        wine_build="$PROJECT_DIR/vendor/proton-wine/build"
        [ -d "$wine_build/include" ] || {
            echo "ERROR: $wine_build/include missing — configure/build proton-wine first" >&2
            exit 1
        }
        echo "=== clang-tidy scan: wine (C23 Unixlib & arm64 wineserver) -> $report ==="
        : > "$report"
        wine_files=(
            vendor/proton-wine/dlls/winecoreaudio.drv/coreaudio.c
            vendor/proton-wine/dlls/ntdll/unix/msync_obj.c
            vendor/proton-wine/dlls/ntdll/unix/msync_select.c
            vendor/proton-wine/dlls/ntdll/unix/msync_shm.c
            vendor/proton-wine/dlls/ntdll/unix/msync_wait.c
            vendor/proton-wine/server/msync.c
            vendor/proton-wine/server/mach.c
            vendor/proton-wine/server/registry.c
        )
        for wf in "${wine_files[@]}"; do
            [ -f "$wf" ] || continue
            if [ -n "$regex" ] && ! printf '%s\n' "$wf" | grep -Eq "$regex"; then
                continue
            fi
            echo "--- scanning $wf ---" | tee -a "$report"
            case "$wf" in
                vendor/proton-wine/server/*)
                    clang-tidy --quiet "$wf" -- \
                        -target arm64-apple-macos"$WHISKY_MACOS_DEPLOYMENT_TARGET" \
                        -isysroot "$sdk" -std=gnu23 -D__WINESRC__ -DWINE_UNIX_LIB \
                        -DBINDIR='"/usr/local/bin"' -DDATADIR='"/usr/local/share"' \
                        -I"$wine_build/server" -Ivendor/proton-wine/server \
                        -I"$wine_build/include" -Ivendor/proton-wine/include \
                        -Qunused-arguments 2>&1 | tee -a "$report" || true
                    ;;
                vendor/proton-wine/dlls/ntdll/unix/*)
                    clang-tidy --quiet "$wf" -- \
                        -target x86_64-apple-macos"$WHISKY_MACOS_DEPLOYMENT_TARGET" \
                        -isysroot "$sdk" -std=gnu23 -D__WINESRC__ -DWINE_UNIX_LIB \
                        -D_NTSYSTEM_ -D_ACRTIMP= -DWINBASEAPI= \
                        -I"$wine_build/dlls/ntdll" -Ivendor/proton-wine/dlls/ntdll \
                        -I"$wine_build/include" -Ivendor/proton-wine/include \
                        -Qunused-arguments 2>&1 | tee -a "$report" || true
                    ;;
                *)
                    wdir="$(dirname "$wf")"
                    wrel="${wdir#vendor/proton-wine/}"
                    clang-tidy --quiet "$wf" -- \
                        -target x86_64-apple-macos"$WHISKY_MACOS_DEPLOYMENT_TARGET" \
                        -isysroot "$sdk" -std=gnu23 -D__WINESRC__ -DWINE_UNIX_LIB \
                        -I"$wine_build/$wrel" -I"$wdir" \
                        -I"$wine_build/include" -Ivendor/proton-wine/include \
                        -Qunused-arguments 2>&1 | tee -a "$report" || true
                    ;;
            esac
        done
        echo "=== done: $report ==="
        exit 0
        ;;
    ""|-h|--help)
        usage
        ;;
    *)
        echo "ERROR: unknown backend '$backend'" >&2
        usage
        ;;
esac

echo "=== clang-tidy scan: $backend -> $report ==="

[ -f "$builddir/compile_commands.json" ] || {
    echo "ERROR: $builddir/compile_commands.json missing — build $backend first" >&2
    exit 1
}

# Default the file filter to this backend's own src/ so upstream deps and meson
# subprojects are skipped.
[ -n "$regex" ] || regex="$default_regex"

# Feed clang-tidy the real toolchain's system-include dirs + target so the
# clang-analyzer checks actually run (see compute_toolchain_args). Built into an
# array with a while-read loop — /bin/bash on macOS is 3.2, no mapfile.
extra_args=()
while IFS= read -r _a; do
    [ -n "$_a" ] && extra_args+=("$_a")
done < <(compute_toolchain_args "$builddir" "$regex")

# run-clang-tidy fans out across cores; -quiet drops the per-file progress spam.
run-clang-tidy -p "$builddir" -quiet "${extra_args[@]+"${extra_args[@]}"}" "$regex" 2>&1 | tee "$report"

echo "=== done: $report ==="
