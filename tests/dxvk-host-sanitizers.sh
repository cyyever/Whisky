#!/usr/bin/env bash
#
# tests/dxvk-host-sanitizers.sh — build and run host regression tests for DXVK's
# src/util/ headers under LLVM ASan+UBSan and TSan, in C++17 (the upstream
# baseline) and C++26 (what Whisky builds with).
#
# DXVK upstream has no unit tests and its CI never uses Clang or sanitizers, so
# bugs like bitvector::set() shifting by >= 32 or the racy Lazy<T> only show up
# here. The fixes live in the cyyever/dxvk fork that vendor/dxvk pins; see
# tests/dxvk/util_regression.cpp for what each check guards.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DXVK="$PROJECT_DIR/vendor/dxvk"
[ -d "$DXVK/src/util" ] || { echo "SKIP: vendor/dxvk not present"; exit 0; }

if [ -x /opt/homebrew/opt/llvm/bin/clang++ ]; then
    CXX=/opt/homebrew/opt/llvm/bin/clang++
else
    CXX="$(xcrun --find clang++)"
fi
SDK="$(xcrun --show-sdk-path)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/whisky-dxvk-san.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

SRC="$PROJECT_DIR/tests/dxvk/util_regression.cpp"
BASE=(-arch arm64 -isysroot "$SDK" -O1 -g -fno-omit-frame-pointer
      -Wno-deprecated-declarations -I"$DXVK/src" -I"$DXVK/include")

for std in c++17 c++26; do
    "$CXX" "${BASE[@]}" -std="$std" -fsanitize=address,undefined -fno-sanitize-recover=all \
        "$SRC" -o "$WORK/asan-$std"
    UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1" \
        ASAN_OPTIONS="detect_stack_use_after_return=1:halt_on_error=1" "$WORK/asan-$std" >/dev/null

    "$CXX" "${BASE[@]}" -std="$std" -fsanitize=thread "$SRC" -o "$WORK/tsan-$std"
    TSAN_OPTIONS="halt_on_error=1" "$WORK/tsan-$std" >/dev/null

    echo "PASS: dxvk/util_regression ($std: ASan+UBSan + TSan)"
done
