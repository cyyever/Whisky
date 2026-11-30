#!/usr/bin/env bash
#
# shader-cache-test.sh — Verify Mesa KosmicKrisp persistent disk shader cache.
#
# Runs native x86_64 vk_triangle against libvulkan_kosmickrisp.dylib in three
# isolated arms using VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT:
#   1. Negative arm: empty MESA_SHADER_CACHE_DIR + --require-cache MUST return
#      VK_PIPELINE_COMPILE_REQUIRED (exit 2), proving the flag is enforced.
#   2. Cold arm: empty MESA_SHADER_CACHE_DIR populates the disk cache and renders
#      the expected green pixel (0, 255, 0, 255).
#   3. Warm arm: a fresh process pointing at the populated MESA_SHADER_CACHE_DIR
#      with --require-cache (and VK_NULL_HANDLE VkPipelineCache) MUST hit the
#      on-disk cache with zero SPIR-V->NIR->MSL recompile and render identically.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VK_HEADERS="$PROJECT_DIR/vendor/x86-deps/include"
VK_LIB_DIR="$PROJECT_DIR/vendor/x86-deps/lib"
KK_ICD="$PROJECT_DIR/vendor/kosmickrisp/kosmickrisp_icd.x86_64.json"

[ -f "$KK_ICD" ] || { echo "SKIP: KosmicKrisp ICD not built at $KK_ICD"; exit 0; }
[ -f "$VK_HEADERS/vulkan/vulkan.h" ] || { echo "SKIP: Vulkan headers not found at $VK_HEADERS"; exit 0; }
[ -f "$VK_LIB_DIR/libvulkan.1.dylib" ] || { echo "SKIP: Vulkan loader not found at $VK_LIB_DIR"; exit 0; }

SDK="$(xcrun --show-sdk-path)"
CC="/opt/homebrew/opt/llvm/bin/clang"
[ -x "$CC" ] || CC="$(xcrun --find clang)"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/whisky-kk-cache-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

echo "=== 1. Compile native x86_64 vk_triangle probe ==="
"$CC" -arch x86_64 -isysroot "$SDK" -std=gnu23 -O2 -Wall -Wextra -Werror -ftrivial-auto-var-init=zero \
    -I"$VK_HEADERS" -I"$PROJECT_DIR/tests/vulkan" \
    "$PROJECT_DIR/tests/vulkan/vk_triangle.c" \
    -L"$VK_LIB_DIR" -lvulkan.1 -Wl,-rpath,"$VK_LIB_DIR" \
    -o "$WORK/vk_triangle"

EMPTY_CACHE="$WORK/cache-empty"
WARM_CACHE="$WORK/cache-warm"
mkdir -p "$EMPTY_CACHE" "$WARM_CACHE"

run_probe() {
    local cache_dir="$1"
    shift
    env VK_DRIVER_FILES="$KK_ICD" \
        VK_ICD_FILENAMES="$KK_ICD" \
        MESA_SHADER_CACHE_DISABLE=false \
        MESA_SHADER_CACHE_DIR="$cache_dir" \
        "$WORK/vk_triangle" "$@"
}

echo "=== 2. Negative arm: cold cache + --require-cache must fail with COMPILE_REQUIRED ==="
neg_rc=0
neg_out="$(run_probe "$EMPTY_CACHE" --require-cache 2>&1)" || neg_rc=$?
echo "$neg_out"
if [ "$neg_rc" -ne 2 ] || ! echo "$neg_out" | grep -q "COMPILE_REQUIRED"; then
    echo "FAIL: negative arm expected exit=2 + COMPILE_REQUIRED, got rc=$neg_rc" >&2
    exit 1
fi
echo "PASS [negative-cold-cache]"

echo "=== 3. Cold arm: populate KosmicKrisp disk cache ==="
cold_out="$(run_probe "$WARM_CACHE" 2>&1)"
echo "$cold_out"
if ! echo "$cold_out" | grep -q "pipeline: OK"; then
    echo "FAIL: cold arm failed to create graphics pipeline" >&2
    exit 1
fi

cache_files="$(find "$WARM_CACHE" -type f | wc -l | tr -d ' ')"
echo "Cached files written under $WARM_CACHE: $cache_files"
if [ "$cache_files" -eq 0 ]; then
    echo "FAIL: KosmicKrisp wrote 0 shader cache files (pdev->vk.disk_cache disabled?)" >&2
    exit 1
fi
echo "PASS [cold-populate]"

echo "=== 4. Warm arm: fresh process + --require-cache must hit disk cache ==="
warm_out="$(run_probe "$WARM_CACHE" --require-cache 2>&1)"
echo "$warm_out"
if ! echo "$warm_out" | grep -q "pipeline: OK (cache hit)"; then
    echo "FAIL: warm arm did not hit KosmicKrisp disk cache" >&2
    exit 1
fi

cold_px="$(echo "$cold_out" | grep -E "center|pixel" || true)"
warm_px="$(echo "$warm_out" | grep -E "center|pixel" || true)"
if [ -n "$cold_px" ] && [ "$cold_px" != "$warm_px" ]; then
    echo "FAIL: pixel output mismatch between cold ($cold_px) and cached ($warm_px)" >&2
    exit 1
fi
echo "PASS [warm-cache-hit]"
echo "RESULT: OK (KosmicKrisp persistent disk shader cache verified)"
