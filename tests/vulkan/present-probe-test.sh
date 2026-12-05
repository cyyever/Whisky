#!/usr/bin/env bash
#
# present-probe-test — does KosmicKrisp's real presentation path tear?
#
#   tests/vulkan/present-probe-test.sh [seconds]
#
# WHY. Every offscreen probe of the driver's draw path passes, but the game
# artifact (a fullscreen quad losing exactly one of its two triangles) lives
# in what offscreen rendering cannot reach: the swapchain. Every present runs
# kk_CmdBlitImage2 -> vk_meta_blit, a 6-vertex triangle-list blit into the
# CAMetalDrawable. So: a real NSWindow + CAMetalLayer + VK_EXT_metal_surface
# FIFO swapchain, a render loop that only clears each frame to an alternating
# solid colour (even = red, odd = blue) and presents -- no app-side geometry.
# The window must always be ONE solid colour; a diagonal split between the
# two colours is the blit quad losing a triangle.
#
# The probe self-checks (captures its own window ~once a second and compares
# the two diagonal corners); this runner just builds and runs it. Note the
# probe window takes focus and flashes red/blue for the duration -- keep the
# run short when working interactively.
#
# Exit code: 0 = every self-check saw one solid colour, 1 = a split was seen
# (or the build/run failed).
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VKH="$PROJECT_DIR/vendor/x86-deps/include"
VKL="$PROJECT_DIR/vendor/x86-deps/lib"
ICD="$PROJECT_DIR/vendor/kosmickrisp/kosmickrisp_icd.x86_64.json"
SRC="$PROJECT_DIR/tests/vulkan/vk-present-probe.m"
EXE="$PROJECT_DIR/tests/vulkan/vk-present-probe"

[ -f "$VKH/vulkan/vulkan.h" ] || { echo "SKIP: no x86 vulkan-headers (make x86-deps)"; exit 0; }
[ -f "$ICD" ] || { echo "SKIP: no KosmicKrisp ICD (cmake --build build/cmake --target kosmickrisp)"; exit 0; }

if [ ! -x "$EXE" ] || [ "$SRC" -nt "$EXE" ]; then
    SDK="$(xcrun --show-sdk-path)"
    HOST_CC="/opt/homebrew/opt/llvm/bin/clang"
    [ -x "$HOST_CC" ] || HOST_CC="$(xcrun --find clang)"
    "$HOST_CC" -arch x86_64 -isysroot "$SDK" -std=gnu23 -fobjc-arc -ftrivial-auto-var-init=zero -Wno-deprecated-declarations \
        -framework Cocoa -framework QuartzCore -framework ImageIO \
        -I"$VKH" -o "$EXE" "$SRC" \
        -L"$VKL" -lvulkan -Wl,-rpath,"$VKL" || exit 1
fi

# Flags through to the probe; a bare number is the duration.
#   -dropped   presents with no presented handler registered -- the state a
#              switched-away window leaves the swapchain in. Waits must still
#              finish (~500 ms each, the WSI's synthesized completion) instead
#              of hanging forever the way SSFIV did on cmd-tab.
#   -occlusion cmd-tab equivalent, with the handler left in place.
VK_DRIVER_FILES="$ICD" arch -x86_64 "$EXE" "${@:-10}"
