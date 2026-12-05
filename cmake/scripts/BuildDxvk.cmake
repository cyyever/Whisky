# Build DXVK (d3d8/d3d9 win32 + win64) as Wine builtins using llvm-mingw23.
# Replaces scripts/build-dxvk.sh (eliminates double-ccache wrapping & debug track).

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_require_llvm_mingw()

set(_src "${VENDOR_DIR}/dxvk")
flagon_check_submodule_pin("vendor/dxvk" "DXVK")

set(ENV{PATH} "/opt/homebrew/bin:/usr/bin:/bin")

set(_cross32 "${BUILD_ROOT_DIR}/dxvk-llvm23-win32.txt")
set(_cross64 "${BUILD_ROOT_DIR}/dxvk-llvm23-win64.txt")
flagon_write_mingw_cross_file("${_cross32}" "i686-w64-mingw32"   "x86"    "i686")
flagon_write_mingw_cross_file("${_cross64}" "x86_64-w64-mingw32" "x86_64" "x86_64")

set(_wine_lib "${INSTALL_DIR}/Wine/lib/wine")
if(NOT IS_DIRECTORY "${_wine_lib}/x86_64-windows" OR NOT IS_DIRECTORY "${_wine_lib}/i386-windows")
    message(FATAL_ERROR "Wine not installed at ${_wine_lib}; build 'proton' target first.")
endif()

set(_meson_opts
    --buildtype "${MESON_BUILDTYPE}"
    "-Db_ndebug=${MESON_NDEBUG}"
    "-Dstrip=${MESON_STRIP}"
    -Dcpp_std=c++26
    -Ddxbc-spirv:cpp_std=c++26
    -Ddxbc-spirv:enable_sm5=false
    -Dlibdisplay-info:pnp-ids=disabled
    -Denable_d3d9=true
    -Denable_d3d8=true
    -Denable_d3d10=false
    -Denable_d3d11=false
    -Denable_dxgi=false
)

set(_dlls d3d9/d3d9.dll d3d8/d3d8.dll)
set(_targets src/d3d9/d3d9.dll src/d3d8/d3d8.dll)

function(_build_dxvk_arch cross_file build_dir wine_arch arch_meson_args)
    set(_full_build "${_src}/${build_dir}")
    set(_cmd_file "${_full_build}/meson-private/cmd_line.txt")
    set(_arch_opts "-Dc_args=${arch_meson_args}" "-Dcpp_args=${arch_meson_args}")
    if(NOT EXISTS "${_full_build}/build.ninja" OR NOT EXISTS "${_cmd_file}")
        message(STATUS "Configuring DXVK (${wine_arch})")
        flagon_run(COMMAND meson setup --cross-file "${cross_file}" ${_meson_opts} ${_arch_opts} "${build_dir}" WORKING_DIRECTORY "${_src}")
    else()
        file(READ "${_cmd_file}" _cmd_txt)
        string(FIND "${_cmd_txt}" "${cross_file}" _has_cf)
        if(_has_cf EQUAL -1)
            flagon_run(COMMAND meson setup --wipe --cross-file "${cross_file}" ${_meson_opts} ${_arch_opts} "${build_dir}" WORKING_DIRECTORY "${_src}")
        else()
            flagon_run(COMMAND meson setup --reconfigure --cross-file "${cross_file}" ${_meson_opts} ${_arch_opts} "${build_dir}" WORKING_DIRECTORY "${_src}")
        endif()
    endif()

    message(STATUS "Building DXVK (${wine_arch}) with ${BUILD_JOBS} job(s)")
    flagon_run(COMMAND ninja -C "${_full_build}" -j "${BUILD_JOBS}" ${_targets})

    foreach(_dll IN LISTS _dlls)
        get_filename_component(_leaf "${_dll}" NAME)
        set(_dst "${_wine_lib}/${wine_arch}/${_leaf}")
        file(COPY_FILE "${_full_build}/src/${_dll}" "${_dst}")
        flagon_mark_wine_builtin("${_dst}")
    endforeach()
endfunction()

_build_dxvk_arch("${_cross32}" "build.w32" "i386-windows"   "['-march=haswell','-mprefer-vector-width=128','-mfpmath=sse']")
_build_dxvk_arch("${_cross64}" "build.w64" "x86_64-windows" "['-march=x86-64-v3','-mprefer-vector-width=128']")
message(STATUS "DXVK installed: d3d9/d3d8 (i386 + x86_64)")
