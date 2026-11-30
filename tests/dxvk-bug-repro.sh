#!/usr/bin/env bash
# Run production-code regressions. --verify-old additionally overlays one
# historical buggy file at a time in a temporary source copy (never vendor/).
# Native DirectX headers and production thread.cpp/sync_scoped.cpp are used.
# Rendering cases test flag accumulation and SWVP naming expressions only,
# not the surrounding GPU feature selection or command submission.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DXVK="$ROOT/vendor/dxvk"
VERIFY_OLD=0
case "${1:-}" in '') ;; --verify-old) VERIFY_OLD=1 ;; *) echo "Usage: $0 [--verify-old]" >&2; exit 2 ;; esac
CXX="${CXX:-/opt/homebrew/opt/llvm/bin/clang++}"
[ -x "$CXX" ] || { echo "ERROR: LLVM clang++ required" >&2; exit 1; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/dxvk-repro.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp -R "$DXVK/src" "$WORK/src"

# Extract the real flag assignments and name expression, not copies in tests.
# Fail closed if their shape changes: maintain the harness alongside the source.
extract_expressions() {
    local context="$WORK/src/dxvk/dxvk_context.cpp" swvp="$WORK/src/d3d9/d3d9_swvp_emu.cpp"
    local local_flag secondary_flag name_expr
    local_flag="$(sed -n '/renderingInfo.flags .*VK_RENDERING_LOCAL_READ_CONCURRENT_ACCESS_CONTROL_BIT_KHR;/p' "$context")"
    secondary_flag="$(sed -n '/renderingInfo.flags .*VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT;/p' "$context")"
    name_expr="$(sed -n 's/.*\(str::format("unused".*\.c_str()\).*/dxvk::\1/p' "$swvp")"
    for expression in "$local_flag" "$secondary_flag" "$name_expr"; do
        [ -n "$expression" ] && [ "$(printf '%s\n' "$expression" | wc -l | tr -d ' ')" -eq 1 ] || {
            echo "ERROR: production expression changed; update extraction harness" >&2; exit 1;
        }
    done
    cat > "$WORK/production_expressions.h" <<HEADER
inline VkRenderingFlags productionRenderingFlags(bool local, bool secondary) {
  VkRenderingInfo renderingInfo{};
  if (local) { $local_flag }
  if (secondary) { $secondary_flag }
  return renderingInfo.flags;
}
inline std::string productionUnusedName(uint32_t unusedCount) {
  return std::string($name_expr);
}
HEADER
}
BASE=(-std=c++26 -O1 -g -fno-omit-frame-pointer -Wno-macro-redefined
      -Wno-deprecated-declarations -I"$WORK" -I"$WORK/src"
      -I"$DXVK/include/native/windows" -I"$DXVK/include/native/directx"
      -I"$DXVK/include" -I"$DXVK/include/vulkan/include")
build() {
    local sanitizer="$1" output="$2"
    "$CXX" "${BASE[@]}" -fsanitize="$sanitizer" -fno-sanitize-recover=all \
        "$ROOT/tests/dxvk/bug_repro.cpp" "$WORK/src/util/thread.cpp" \
        "$WORK/src/util/sync/sync_scoped.cpp" -o "$output"
}
export ASAN_OPTIONS=halt_on_error=1:detect_stack_use_after_return=1
export UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1
export TSAN_OPTIONS=halt_on_error=1
extract_expressions
build address,undefined "$WORK/fixed"
for test in bitvector align guard-move guard-self-move sampler rendering swvp; do
    "$WORK/fixed" "$test"
done
build thread "$WORK/fixed-tsan"
"$WORK/fixed-tsan" lazy

if [ "$VERIFY_OLD" -eq 1 ]; then
    while read -r test revision file pattern; do
        echo "Checking historical negative control: $test ($revision)"
        git -C "$DXVK" show "$revision:$file" > "$WORK/${file}.old"
        cp "$WORK/$file" "$WORK/${file}.fixed"
        mv "$WORK/${file}.old" "$WORK/$file"
        if [ "$test" = guard-self-move ]; then
            # Isolate the self-move defect from the separate move-ctor defect.
            sed 's/std::exchange(m_lock, nullptr)/std::exchange(other.m_lock, nullptr)/' \
                "$WORK/$file" > "$WORK/guard-fixed-ctor.h"
            cp "$WORK/guard-fixed-ctor.h" "$WORK/$file"
        fi
        extract_expressions
        sanitizer=address,undefined
        [ "$test" != lazy ] || sanitizer=thread
        build "$sanitizer" "$WORK/old" > "$WORK/compile.log" 2>&1 || {
            cat "$WORK/compile.log" >&2
            echo "FAIL: historical control must compile, not merely fail to build" >&2; exit 1;
        }
        if "$WORK/old" "$test" > "$WORK/old.log" 2>&1; then
            echo "FAIL: historical $test unexpectedly passed" >&2; exit 1
        fi
        if ! grep -Eq "$pattern" "$WORK/old.log"; then
            cat "$WORK/old.log" >&2
            echo "FAIL: historical $test failed for an unexpected reason" >&2; exit 1
        fi
        grep -Em1 "$pattern" "$WORK/old.log"
        echo "PASS: historical $test reproduced"
        mv "$WORK/${file}.fixed" "$WORK/$file"
    done <<'CONTROLS'
bitvector b19b9a00^ src/util/util_bit.h shift.exponent
align b19b9a00^ src/util/util_math.h align.truncated
lazy b19b9a00^ src/util/util_lazy.h ThreadSanitizer:.data.race
guard-move b19b9a00^ src/util/sync/sync_scoped.h AddressSanitizer|runtime.error:|moved.*guard
guard-self-move b19b9a00^ src/util/sync/sync_scoped.h guard.released.lock.early
sampler 9bf72ac4^ src/d3d8/d3d8_util.h unmapped.stage.must.be.empty
rendering c573d5db^ src/dxvk/dxvk_context.cpp secondary.flag.overwrote.local-read.flag
swvp b381f708^ src/d3d9/d3d9_swvp_emu.cpp SWVP.unused.name.is.not.concatenated
CONTROLS
fi
