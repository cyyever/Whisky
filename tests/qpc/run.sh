#!/usr/bin/env bash
# Isolated prefixes: never restart the game or change a game executable.
set -euo pipefail
project="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
wine_root="${1:-$HOME/Library/Application Support/com.isaacmarovitz.Whisky/Libraries/Wine}"
work="$(mktemp -d "${TMPDIR:-/private/tmp}/whisky-qpc.XXXXXX")"
echo "Artifacts: $work"
export WINEPREFIX="$work/prefix" WINEDEBUG=-all WINETEST_PLATFORM=wine WINETEST_DEBUG=1
export WINEDLLOVERRIDES='winemenubuilder.exe=d' WINEMSYNC=1
export DYLD_FALLBACK_LIBRARY_PATH="$wine_root/lib"
export PATH="$wine_root/bin:$PATH"
status=0
trap '"$wine_root/bin/wineserver" -k >/dev/null 2>&1 || true' EXIT
for arch in i686 x86_64; do
    cc="$project/vendor/llvm-mingw23/bin/$arch-w64-mingw32-clang"
    "$cc" -O2 -Wl,--allow-multiple-definition -D__WINESRC__ -D__WINE_PE_BUILD \
        -I"$project/vendor/proton-wine/build/include" \
        -I"$project/vendor/proton-wine/include" -I"$project/vendor/proton-wine/include/msvcrt" \
        "$project/tests/qpc/upstream.c" "$project/vendor/proton-wine/dlls/ntdll/tests/time.c" \
        -o "$work/upstream-$arch.exe" -lntdll -ladvapi32 -lucrtbase
    "$cc" -std=c23 -O2 -Wall -Wextra -Werror -msse2 \
        "$project/tests/qpc/stress.c" -o "$work/stress-$arch.exe"
    "$cc" -std=c23 -O2 -Wall -Wextra -Werror \
        "$project/tests/qpc/debugger.c" -o "$work/debugger-$arch.exe"
done
"$wine_root/bin/wine64" wineboot -u >"$work/wineboot.log" 2>&1
"$wine_root/bin/wineserver" -w
for arch in i686 x86_64; do
    for test in upstream stress debugger; do
        log="$work/$test-$arch.log"
        echo "=== $test $arch ==="
        if "$wine_root/bin/wine64" "$work/$test-$arch.exe" >"$log" 2>&1; then
            tail -6 "$log"
            case "$test" in
                upstream) summary='tests executed' ;;
                stress) summary='^failures=0 apcs=1000 ' ;;
                debugger) summary='^debugger=PASS ' ;;
            esac
            if ! rg -q "$summary" "$log"; then
                echo "FAIL: missing $test summary"
                status=1
            fi
            if [ "$test" = stress ]; then
                if rg -q '^fast_path=unavailable' "$log"; then
                    echo "NOTE: runtime has no fast path; this tests the baseline only"
                elif ! rg -q '^fast_path=enabled' "$log"; then
                    echo "FAIL: macOS QPC fast path was not enabled automatically"
                    status=1
                fi
            fi
        else
            echo "FAIL: $test exited with status $?"
            cat "$log"
            status=1
        fi
    done
done
echo "Artifacts: $work"
exit "$status"
