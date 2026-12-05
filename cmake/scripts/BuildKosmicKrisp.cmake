# Build Mesa's KosmicKrisp Vulkan driver (Vulkan-on-Metal) as x86_64 for Rosetta.
# Replaces scripts/build-kosmickrisp-x86.sh.
#
# Two-phase build so no x86_64 LLVM toolchain is needed:
#   1) arm64 native build of mesa_clc and vtn_bindgen2 using ARM Homebrew LLVM/SPIRV.
#   2) x86_64 cross build of KosmicKrisp with -Dmesa-clc=system pointing at phase-1 tools.
# Output: vendor/kosmickrisp/libvulkan_kosmickrisp.dylib + kosmickrisp_icd.x86_64.json.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_require_clang23_wrappers()

set(_mesa_src "${VENDOR_DIR}/mesa")
set(_out_dir  "${VENDOR_DIR}/kosmickrisp")

# ARM brew meson/ninja + keg-only llvm (phase 1 needs llvm-config).
set(ENV{PATH} "${BREW_PREFIX}/opt/llvm/bin:${BREW_PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin")
flagon_link_probe()

set(_x86_cc  "${CLANG23_BIN}/clang23-macos-x86_64")
set(_x86_cxx "${CLANG23_BIN}/clangxx23-macos-x86_64")
set(_arm_cc  "${CLANG23_BIN}/clang23-macos-arm64")
set(_arm_cxx "${CLANG23_BIN}/clangxx23-macos-arm64")

# This payload only needs the KosmicKrisp Vulkan-on-Metal driver for macOS.
set(_minimal_options
    -Dc_std=gnu23
    -Dcpp_std=c++26
    -Dgles1=disabled -Dgles2=disabled -Degl=disabled -Dglx=disabled
    -Dgbm=disabled -Dglvnd=disabled -Dvideo-codecs= -Dvulkan-layers= -Dtools=
    -Dxmlconfig=disabled -Dexpat=disabled -Ddisplay-info=disabled
    -Dlibunwind=disabled -Dvalgrind=disabled -Dlmsensors=disabled
    -Dxlib-lease=disabled -Dgallium-va=disabled -Dgallium-rusticl=false
    -Dgallium-extra-hud=false -Dintel-rt=disabled -Dteflon=false
    -Dperfetto=false -Dgpuvis=false -Dsysprof=false -Dhtml-docs=disabled
    -Dandroid-libbacktrace=disabled -Dandroid-stub=false -Dselinux=false
    -Dbuild-tests=false
)

# Verify submodule pin before applying out-of-tree patches/mesa/*.patch.
flagon_check_submodule_pin("vendor/mesa" "Mesa")
flagon_apply_patches("${_mesa_src}" "${REPO_ROOT}/patches/mesa" "Mesa")

# Drop a meson build directory if any Homebrew Cellar path cached in build.ninja
# disappeared after a `brew upgrade`.
function(_drop_if_stale build_dir)
    if(NOT EXISTS "${build_dir}/build.ninja")
        return()
    endif()
    file(READ "${build_dir}/build.ninja" _ninja_txt)
    string(REGEX MATCHALL "/opt/homebrew/Cellar/[^/]+/[^/ :\"\r\n]+" _cellar_paths "${_ninja_txt}")
    if(_cellar_paths)
        list(REMOVE_DUPLICATES _cellar_paths)
        foreach(_p IN LISTS _cellar_paths)
            if(NOT IS_DIRECTORY "${_p}")
                get_filename_component(_bname "${build_dir}" NAME)
                message(STATUS "${_bname} was configured against ${_p}, which is gone; rebuilding from scratch")
                file(REMOVE_RECURSE "${build_dir}")
                return()
            endif()
        endforeach()
    endif()
endfunction()

set(_tools_build "${_mesa_src}/build-arm64-tools")
set(_tools_bin   "${_tools_build}/staged-bin")
_drop_if_stale("${_tools_build}")

message(STATUS "=== Phase 1: arm64 mesa_clc / vtn_bindgen2 ===")
set(_tools_native_file "${BUILD_ROOT_DIR}/mesa-arm64-darwin-native.ini")
flagon_write_if_changed("${_tools_native_file}" "[binaries]
c = '${_arm_cc}'
cpp = '${_arm_cxx}'
objc = '${_arm_cc}'
objcpp = '${_arm_cxx}'
")

set(_tools_setup
    meson setup "${_tools_build}" "${_mesa_src}"
    --native-file "${_tools_native_file}"
    -Dbuildtype=release -Db_ndebug=true
    -Dplatforms=macos -Dvulkan-drivers= -Dgallium-drivers= -Dopengl=false
    -Dmesa-clc=enabled -Dinstall-mesa-clc=true -Dzstd=disabled
    ${_minimal_options}
)
if(EXISTS "${_tools_build}/build.ninja")
    file(READ "${_tools_build}/build.ninja" _tb_ninja)
    string(FIND "${_tb_ninja}" "${_arm_cc}" _has_arm_cc)
    if(_has_arm_cc EQUAL -1)
        file(REMOVE_RECURSE "${_tools_build}")
    else()
        list(APPEND _tools_setup --reconfigure)
    endif()
endif()
flagon_run(COMMAND ${_tools_setup})
flagon_run(COMMAND ninja -C "${_tools_build}" -j "${BUILD_JOBS}"
    src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2)

file(MAKE_DIRECTORY "${_tools_bin}")
file(COPY_FILE "${_tools_build}/src/compiler/clc/mesa_clc"     "${_tools_bin}/mesa_clc")
file(COPY_FILE "${_tools_build}/src/compiler/spirv/vtn_bindgen2" "${_tools_bin}/vtn_bindgen2")

set(_driver_build "${_mesa_src}/build-x86_64")
set(_cross_file   "${BUILD_ROOT_DIR}/mesa-x86_64-darwin-cross.ini")
flagon_write_if_changed("${_cross_file}" "[binaries]
c = '${_x86_cc}'
cpp = '${_x86_cxx}'
objc = '${_x86_cc}'
objcpp = '${_x86_cxx}'
ar = 'ar'
strip = 'strip'
pkg-config = '${BREW_PREFIX}/bin/pkg-config'

[built-in options]
c_args = ['-march=x86-64-v3', '-mprefer-vector-width=128']
cpp_args = ['-march=x86-64-v3', '-mprefer-vector-width=128']
objc_args = ['-march=x86-64-v3', '-mprefer-vector-width=128']
objcpp_args = ['-march=x86-64-v3', '-mprefer-vector-width=128']

[host_machine]
system = 'darwin'
cpu_family = 'x86_64'
cpu = 'x86_64'
endian = 'little'

[properties]
needs_exe_wrapper = false
")

message(STATUS "=== Phase 2: x86_64 KosmicKrisp driver ===")
set(ENV{PATH} "${_tools_bin}:$ENV{PATH}")
set(ENV{PKG_CONFIG_LIBDIR} "${X86_DEPS}/lib/pkgconfig:${X86_DEPS}/share/pkgconfig")

_drop_if_stale("${_driver_build}")
set(_recorded "${_driver_build}/meson-private/cmd_line.txt")
set(_rebuild_driver FALSE)
if(IS_DIRECTORY "${_driver_build}")
    if(EXISTS "${_recorded}")
        file(READ "${_recorded}" _rec_txt)
        string(FIND "${_rec_txt}" "${_cross_file}" _has_cf)
        if(_has_cf EQUAL -1)
            set(_rebuild_driver TRUE)
        endif()
    endif()
    if(NOT _rebuild_driver AND EXISTS "${_driver_build}/build.ninja")
        file(READ "${_driver_build}/build.ninja" _drv_ninja)
        string(FIND "${_drv_ninja}" "${_x86_cc}" _has_x86_cc)
        if(_has_x86_cc EQUAL -1)
            set(_rebuild_driver TRUE)
        endif()
    endif()
endif()
if(_rebuild_driver)
    message(STATUS "Build dir uses a stale cross-file or compiler; rebuilding from scratch")
    file(REMOVE_RECURSE "${_driver_build}")
endif()

set(_meson_args
    "${_driver_build}" "${_mesa_src}"
    --cross-file "${_cross_file}"
    "-Dbuildtype=${MESON_BUILDTYPE}" "-Db_ndebug=${MESON_NDEBUG}" -Dplatforms=macos
    -Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dopengl=false
    -Dmesa-clc=system -Dllvm=disabled -Dspirv-tools=disabled -Dzstd=disabled
    ${_minimal_options}
)
if(IS_DIRECTORY "${_driver_build}")
    list(APPEND _meson_args --reconfigure)
endif()
flagon_run(COMMAND meson setup ${_meson_args})
flagon_run(COMMAND ninja -C "${_driver_build}" -j "${BUILD_JOBS}")

message(STATUS "=== Installing to ${_out_dir} ===")
file(MAKE_DIRECTORY "${_out_dir}")
set(_dylib       "${_driver_build}/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib")
set(_stage_dylib "${_out_dir}/.libvulkan_kosmickrisp.dylib.stage")
set(_final_dylib "${_out_dir}/libvulkan_kosmickrisp.dylib")

file(COPY_FILE "${_dylib}" "${_stage_dylib}")
if(STRIP_ARTIFACTS)
    flagon_run(COMMAND /usr/bin/strip -x "${_stage_dylib}")
endif()
flagon_run(COMMAND /usr/bin/codesign --force --sign - --timestamp=none "${_stage_dylib}")

set(_changed TRUE)
if(EXISTS "${_final_dylib}")
    file(SHA256 "${_stage_dylib}" _h_new)
    file(SHA256 "${_final_dylib}" _h_old)
    if("${_h_new}" STREQUAL "${_h_old}")
        set(_changed FALSE)
    endif()
endif()
if(_changed)
    file(RENAME "${_stage_dylib}" "${_final_dylib}")
    flagon_prewarm_rosetta_aot("${_final_dylib}")
else()
    file(REMOVE "${_stage_dylib}")
endif()

file(GLOB _icd_candidates "${_driver_build}/src/kosmickrisp/vulkan/*_icd.*.json")
list(SORT _icd_candidates)
if(NOT _icd_candidates)
    message(FATAL_ERROR "Could not locate generated KosmicKrisp ICD JSON under ${_driver_build}/src/kosmickrisp/vulkan/")
endif()
list(GET _icd_candidates 0 _icd_src)
file(READ "${_icd_src}" _icd_txt)
string(JSON _api_version ERROR_VARIABLE _json_err GET "${_icd_txt}" ICD api_version)
if(_json_err OR "${_api_version}" STREQUAL "")
    message(FATAL_ERROR "Could not read ICD api_version from ${_icd_src}: ${_json_err}")
endif()

file(WRITE "${_out_dir}/kosmickrisp_icd.x86_64.json" "{
    \"ICD\": {
        \"api_version\": \"${_api_version}\",
        \"library_path\": \"${_final_dylib}\"
    },
    \"file_format_version\": \"1.0.0\"
}
")

message(STATUS "=== Done ===")
execute_process(COMMAND /usr/bin/file "${_final_dylib}")
execute_process(
    COMMAND /usr/bin/strings "${_final_dylib}"
    OUTPUT_VARIABLE _dylib_strings
    ERROR_QUIET
)
string(REGEX MATCHALL "MTL4[^\n]*" _mtl4_hits "${_dylib_strings}")
list(LENGTH _mtl4_hits _mtl4_count)
message(STATUS "MTL4 symbol references: ${_mtl4_count}")
