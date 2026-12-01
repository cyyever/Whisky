#!/usr/bin/env bash
#
# proton-ntdll-sync-test.sh — Run Valve Proton's official dlls/ntdll/tests/sync.c
# conformance suite (429 NT sync assertions: WaitOnAddress, events, mutants,
# semaphores, keyed events, RTL resources, TID alerts, I/O completion port
# scheduling + close-while-waiting, NtDelayExecution/APC, and RtlBarrier)
# on macOS under both WINEMSYNC=1 (inproc Mach msync) and WINEMSYNC=0.
#
# Usage: tests/proton-ntdll-sync-test.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WINE_PREFIX_BIN="${WHISKY_WINE_BIN:-$HOME/Library/Application Support/com.isaacmarovitz.Whisky/Libraries/Wine/bin}"
WINE="${WHISKY_WINE:-$WINE_PREFIX_BIN/wine64}"
WS="${WINESERVER:-$WINE_PREFIX_BIN/wineserver}"
SYNC_SRC="$PROJECT_DIR/vendor/proton-wine/dlls/ntdll/tests/sync.c"

[ -x "$WINE" ] || { echo "SKIP: wine64 not found at $WINE"; exit 0; }
[ -f "$SYNC_SRC" ] || { echo "SKIP: Proton ntdll sync test source not found at $SYNC_SRC"; exit 0; }

PE_CC64=""
if [ -x "$PROJECT_DIR/vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang" ]; then
    PE_CC64="$PROJECT_DIR/vendor/llvm-mingw23/bin/x86_64-w64-mingw32-clang"
elif command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
    PE_CC64="$(command -v x86_64-w64-mingw32-gcc)"
else
    echo "SKIP: x86_64 MinGW compiler not found"
    exit 0
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/whisky-proton-sync.XXXXXX")"
cleanup() {
    WINEPREFIX="$WORK/pfx-msync1" "$WS" -k >/dev/null 2>&1 || true
    WINEPREFIX="$WORK/pfx-msync0" "$WS" -k >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cat > "$WORK/testlist.c" <<'EOF'
#define STANDALONE
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include "wine/test.h"
extern void func_sync(void);
const struct test winetest_testlist[] = {
    { "sync", func_sync },
    { 0, 0 }
};
const char *__cdecl __wine_dbg_strdup(const char *str)
{
    return wine_dbg_sprintf("%s", str ? str : "(null)");
}
EOF

echo "=== 1. Compile Proton official dlls/ntdll/tests/sync.c ==="
"$PE_CC64" -O2 -Wl,--allow-multiple-definition \
    -isystem "$PROJECT_DIR/vendor/proton-wine/build/include" \
    -isystem "$PROJECT_DIR/vendor/proton-wine/include" \
    -o "$WORK/ntdll_sync_test.exe" \
    "$WORK/testlist.c" "$SYNC_SRC" \
    -lntdll -ladvapi32 -lkernel32 -luser32

run_sync_mode() {
    local mode="$1"
    local pfx="$WORK/pfx-msync${mode}"
    local out="$WORK/sync-msync${mode}.out"
    local err="$WORK/sync-msync${mode}.err"
    local dbg="-all"
    [ "$mode" = "1" ] && dbg="-all,err+msync"

    mkdir -p "$pfx"
    echo "=== 2.${mode} Run Proton ntdll/tests/sync.c (WINEMSYNC=${mode}) ==="
    WINEPREFIX="$pfx" WINEMSYNC="$mode" WINEDEBUG=-all \
        "$WINE" cmd /c exit 0 >/dev/null 2>&1 || true

    local rc=0
    WINEPREFIX="$pfx" WINEMSYNC="$mode" WINEDEBUG="$dbg" \
        perl -e 'alarm 45; exec @ARGV' "$WINE" "$WORK/ntdll_sync_test.exe" sync \
        >"$out" 2>"$err" || rc=$?

    cat "$out"
    WINEPREFIX="$pfx" "$WS" -k >/dev/null 2>&1 || true

    if [ "$rc" -ne 0 ]; then
        echo "FAIL: Proton ntdll/tests/sync.c failed under WINEMSYNC=${mode} (exit=$rc)" >&2
        cat "$err" >&2
        exit 1
    fi
    if [ "$mode" = "1" ] && grep -q "err:msync:" "$err"; then
        echo "FAIL: unexpected err:msync: during Proton ntdll/tests/sync.c:" >&2
        grep "err:msync:" "$err" | head -10 >&2
        exit 1
    fi
    if ! grep -q "0 failures" "$out"; then
        echo "FAIL: Proton ntdll/tests/sync.c did not report 0 failures under WINEMSYNC=${mode}" >&2
        exit 1
    fi
}

run_sync_mode 1
run_sync_mode 0

echo "RESULT: OK (Proton ntdll/tests/sync.c passed under WINEMSYNC=1 and WINEMSYNC=0)"
