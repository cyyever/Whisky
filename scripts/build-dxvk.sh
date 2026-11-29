#!/bin/bash
set -e

# Build DXVK -- d3d9 and d3d8, 32- and 64-bit PE,
# cross-compiled with mingw-w64 -- and install them as the Wine *builtin* DLLs,
# overwriting wined3d's (broken for D3D9 on macOS, and capped at feature level 9_3
# for D3D11 on its GL 2.1). Mullion provides D3D10/11/12 and DXGI directly on Metal.
# proton-wine patch 0006 defaults the shipped DLLs to
# builtin in the load order, so no bottle needs a WINEDLLOVERRIDES. DXVK renders
# through winevulkan on KosmicKrisp.
#
# d3d8 is a thin wrapper over DXVK's d3d9 (it calls Direct3DCreate9 from d3d9.dll),
# and d3d10core over its d3d11, so each ships with the DLL it wraps.
# Transform feedback (stream output) comes from patches/mesa/0004, a backport of
# mesa!44928; drop that patch once the MR lands upstream.
# Must run AFTER `make proton`, which rebuilds Wine/lib; build-proton-x86.sh
# restores these builtins from the build trees, so the order only matters on the
# first build.
#
# Requires: ARM brew mingw-w64 + meson + ninja. The ~/.local/bin meson has a
# broken interpreter — keep it off PATH.

source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
whisky_ccache_guard   # honor WHISKY_CCACHE=0 for the meson build
DXVK_SRC="$PROJECT_DIR/vendor/dxvk"

export PATH="/opt/homebrew/bin:/usr/bin:/bin"

require_tools meson ninja

LLVM_MINGW_BIN="$(whisky_llvm_mingw_dir)"
CROSS_DIR="$PROJECT_DIR/build"
mkdir -p "$CROSS_DIR"

write_dxvk_cross() {
    local out="$1" prefix="$2" cpu_family="$3" cpu="$4"
    local tmp="$out.tmp.$$"
    cat > "$tmp" <<EOF
[binaries]
c = '$LLVM_MINGW_BIN/${prefix}-clang'
cpp = '$LLVM_MINGW_BIN/${prefix}-clang++'
ar = '$LLVM_MINGW_BIN/${prefix}-ar'
strip = '$LLVM_MINGW_BIN/${prefix}-strip'
windres = '$LLVM_MINGW_BIN/${prefix}-windres'

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'windows'
cpu_family = '$cpu_family'
cpu = '$cpu'
endian = 'little'
EOF
    if [ -f "$out" ] && cmp -s "$tmp" "$out"; then
        rm -f "$tmp"
    else
        mv "$tmp" "$out"
    fi
}

DXVK_CROSS32="$CROSS_DIR/dxvk-llvm23-win32.txt"
DXVK_CROSS64="$CROSS_DIR/dxvk-llvm23-win64.txt"
write_dxvk_cross "$DXVK_CROSS32" "i686-w64-mingw32" "x86" "i686"
write_dxvk_cross "$DXVK_CROSS64" "x86_64-w64-mingw32" "x86_64" "x86_64"

echo "=== Building DXVK from $DXVK_SRC ==="

check_submodule_pin vendor/dxvk DXVK
apply_patches "$DXVK_SRC" "$PROJECT_DIR/patches/dxvk" DXVK

MESON_OPTS=(
    -Dcpp_std=c++26
    -Ddxbc-spirv:cpp_std=c++26
    # Manufacturer names from hwdata's pnp.ids are diagnostic-only and not
    # needed to enumerate displays or render games. The macOS build host has
    # no hwdata package, so disable this build-time lookup table explicitly.
    -Dlibdisplay-info:pnp-ids=disabled
    -Denable_d3d9=true
    -Denable_d3d8=true
    -Denable_d3d10=false
    -Denable_d3d11=false
    -Denable_dxgi=false
)

# <build-tree path>, relative to src/ -- the DLLs this script installs, and the
# ones build-proton-x86.sh restores after every Wine install (it keeps its own
# copy of this list; keep the two in step).
DXVK_DLLS=(d3d9/d3d9.dll d3d8/d3d8.dll)

# WHISKY_DXVK_DEBUG=1 keeps symbols. A stripped release build is the right
# default, but it is also why a crash inside DXVK reads as a bare address: the
# dxvk-shader-n thread faulting at 0x0 symbolised as `__wine_reserve + 2063996129`,
# which names nothing. Same optimisation level, so the timing that produced the
# crash is not what changes.
if [ "${WHISKY_DXVK_DEBUG:-0}" = 1 ]; then
    MESON_OPTS+=( --buildtype debugoptimized )
    echo "=== DXVK: keeping symbols (WHISKY_DXVK_DEBUG=1) ==="
else
    MESON_OPTS+=( --buildtype release --strip )
fi

setup_arch() {  # <cross-file> <build-dir> <install-subdir>
    local cross_file="$1" build_dir="$2" subdir="$3"
    # Clang natively handles Win32/Win64 32-byte stack realignment (avoiding
    # MinGW GCC Bug 54412), so DXVK's util_bit.h allows full x86-64-v3 / haswell.
    local arch_opts=()
    if [ "$subdir" = "win32" ]; then
        arch_opts=(
            "-Dc_args=['-march=haswell','-mprefer-vector-width=128','-mfpmath=sse']"
            "-Dcpp_args=['-march=haswell','-mprefer-vector-width=128','-mfpmath=sse']"
        )
    else
        arch_opts=(
            "-Dc_args=['-march=x86-64-v3','-mprefer-vector-width=128']"
            "-Dcpp_args=['-march=x86-64-v3','-mprefer-vector-width=128']"
        )
    fi
    local cmd_file="$DXVK_SRC/$build_dir/meson-private/cmd_line.txt"
    if [ ! -d "$DXVK_SRC/$build_dir" ]; then
        echo "=== Configuring DXVK ($subdir, Clang) ==="
        (cd "$DXVK_SRC" && meson setup --cross-file "$cross_file" "${MESON_OPTS[@]}" "${arch_opts[@]}" "$build_dir")
    elif ! grep -Fq "$cross_file" "$cmd_file" 2>/dev/null ||
         ! meson configure "$DXVK_SRC/$build_dir" 2>/dev/null | grep -q 'libdisplay-info:pnp-ids'; then
        echo "=== Recreating DXVK configuration ($subdir, switching to Clang cross-file) ==="
        (cd "$DXVK_SRC" && meson setup --wipe --cross-file "$cross_file" "${MESON_OPTS[@]}" "${arch_opts[@]}" "$build_dir")
    else
        echo "=== Reconfiguring DXVK ($subdir, Clang) ==="
        (cd "$DXVK_SRC" && meson setup --reconfigure --cross-file "$cross_file" "${MESON_OPTS[@]}" "${arch_opts[@]}" "$build_dir")
    fi
}

# Install DXVK as the Wine *builtin* DLLs (overwriting wined3d's). `patches/proton-wine`
# 0006 defaults them to builtin in the load order, so no bottle needs a
# WINEDLLOVERRIDES. win64 -> x86_64-windows, win32 -> i386-windows.
WINE_LIB="$INSTALL_DIR/Wine/lib/wine"
[ -d "$WINE_LIB/x86_64-windows" ] || {
    echo "ERROR: Wine not installed at $WINE_LIB. Run 'make proton' first." >&2; exit 1; }

build_arch() {  # <build-dir> <wine-arch-dir>
    local build_dir="$1" wine_arch="$2"
    echo "=== Building DXVK ($wine_arch) ==="
    local dll total jobs
    # Both arches build at once, so whisky_ncpu is always split between them
    # (prevents 2x10 ninja workers from spawning 20 g++ processes on 8 cores).
    total=$(whisky_ncpu) || return 1
    jobs=(-j "$(( total / 2 > 0 ? total / 2 : 1 ))")
    ninja -C "$DXVK_SRC/$build_dir" "${jobs[@]}" "${DXVK_DLLS[@]/#/src/}"
    echo "=== Installing DXVK as Wine builtins ($wine_arch) ==="
    for dll in "${DXVK_DLLS[@]}"; do
        cp "$DXVK_SRC/$build_dir/src/$dll" "$WINE_LIB/$wine_arch/${dll##*/}"
        mark_wine_builtin "$WINE_LIB/$wine_arch/${dll##*/}"
    done
}

setup_arch "$DXVK_CROSS32" build.w32 win32
setup_arch "$DXVK_CROSS64" build.w64 win64

# The two ninja builds use independent build dirs and only read the shared
# subprojects, so run them in parallel (wall-clock ~= the slower single arch).
build_arch build.w32 i386-windows &
pid_w32=$!
build_arch build.w64 x86_64-windows &
pid_w64=$!
build_failed=0
wait "$pid_w32" || build_failed=1
wait "$pid_w64" || build_failed=1
[ "$build_failed" -eq 0 ] || { echo "ERROR: a DXVK build failed" >&2; exit 1; }

# The KosmicKrisp Vulkan loader swap lives in build-proton-x86.sh (it owns
# Wine/lib and re-copies it on every build, so a swap here would be clobbered
# by the next `make proton`). Run `make proton` after building the KosmicKrisp
# driver to (re-)assert it.

echo "=== Done! ==="
for dll in "${DXVK_DLLS[@]}"; do
    file "$WINE_LIB/i386-windows/${dll##*/}" "$WINE_LIB/x86_64-windows/${dll##*/}"
done
