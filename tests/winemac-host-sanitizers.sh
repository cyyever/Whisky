#!/usr/bin/env bash
# Native unit tests of the real Wine focus and main-thread completion functions.
# Peripheral Win32/Cocoa APIs are test doubles; this is not full Wine/game TSan.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="${WHISKY_WINEMAC_SOURCE:-$PROJECT_DIR/vendor/proton-wine/dlls/winemac.drv}"
CC="${CC:-/opt/homebrew/opt/llvm/bin/clang}"
CXX="${CXX:-/opt/homebrew/opt/llvm/bin/clang++}"
WORK=$(mktemp -d /private/tmp/whisky-winemac-san.XXXXXX)
echo "Winemac sanitizer results: $WORK"
python3 "$PROJECT_DIR/tests/winemac/extract.py" "$SOURCE" "$WORK"
# The SDK's official inline OSAtomic implementation makes legacy atomic
# accesses visible to TSan too, so reverting to mixed access is detectable.
BASE=(-O1 -g -fno-omit-frame-pointer -DOSATOMIC_USE_INLINED=1
      -I"$WORK" -I"$PROJECT_DIR/tests/winemac" -I"$SOURCE")
export ASAN_OPTIONS="halt_on_error=1:detect_stack_use_after_return=1"
export UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1"
export TSAN_OPTIONS="halt_on_error=1:external_symbolizer_path=/opt/homebrew/opt/llvm/bin/llvm-symbolizer"
for san in address,undefined thread; do
    FLAGS=(-fsanitize="$san" -fno-sanitize-recover=all)
    "$CC" -std=gnu23 "${BASE[@]}" "${FLAGS[@]}" -c \
        "$PROJECT_DIR/tests/winemac/focus-driver.c" -o "$WORK/focus-$san.o"
    "$CXX" -std=c++26 "${BASE[@]}" "${FLAGS[@]}" \
        "$PROJECT_DIR/tests/winemac/focus-order.cpp" "$WORK/focus-$san.o" -o "$WORK/focus-$san"
    "$WORK/focus-$san" > "$WORK/focus-$san.log" 2>&1 || { cat "$WORK/focus-$san.log"; exit 1; }
    cat "$WORK/focus-$san.log"
    for name in main-thread event-delivery; do
        "$CC" -std=gnu23 "${BASE[@]}" "${FLAGS[@]}" -fblocks -framework Foundation \
            "$PROJECT_DIR/tests/winemac/$name.m" -o "$WORK/$name-$san"
        "$WORK/$name-$san" > "$WORK/$name-$san.log" 2>&1 || { cat "$WORK/$name-$san.log"; exit 1; }
        cat "$WORK/$name-$san.log"
    done
    echo "PASS: winemac ($san)"
done
