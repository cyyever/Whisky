# Build and install Mullion (D3D10/D3D11/D3D12/DXGI -> Metal) as Wine builtins.
# Replaces scripts/build-mullion.sh and scripts/lib/mullion.sh.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_require_clang23_wrappers()
flagon_require_llvm_mingw()

set(_src   "${VENDOR_DIR}/mullion")
set(_build "${VENDOR_DIR}/mullion-build-x86_64")
set(_stage "${VENDOR_DIR}/mullion-install-x86_64")

if(NOT EXISTS "${_src}/meson.build")
    message(FATAL_ERROR "Mullion source missing at ${_src}; run 'cmake --build build/cmake --target submodule'.")
endif()
flagon_check_submodule_pin("vendor/mullion" "Mullion")
if(NOT EXISTS "${_src}/include/native/directx/d3d11.h")
    message(FATAL_ERROR "Mullion's nested headers are missing under ${_src}/include/native/directx.")
endif()

# Verify x86_64 LLVM 23 static libraries
if(DEFINED ENV{WHISKY_MULLION_LLVM} AND NOT "$ENV{WHISKY_MULLION_LLVM}" STREQUAL "")
    set(_llvm_prefix "$ENV{WHISKY_MULLION_LLVM}")
else()
    set(_llvm_prefix "${VENDOR_DIR}/llvm23-x86_64")
endif()
if(NOT EXISTS "${_llvm_prefix}/bin/llvm-config")
    message(FATAL_ERROR "Mullion needs x86_64 LLVM 23 at ${_llvm_prefix}; run 'cmake --build build/cmake --target llvm-x86'.")
endif()
execute_process(COMMAND "${_llvm_prefix}/bin/llvm-config" --version OUTPUT_VARIABLE _lv OUTPUT_STRIP_TRAILING_WHITESPACE)
execute_process(COMMAND "${_llvm_prefix}/bin/llvm-config" --host-target OUTPUT_VARIABLE _lt OUTPUT_STRIP_TRAILING_WHITESPACE)
if(NOT _lv MATCHES "^23\\." OR NOT _lt MATCHES "^x86_64-")
    message(FATAL_ERROR "Invalid LLVM for Mullion at ${_llvm_prefix}: version=${_lv} target=${_lt}")
endif()

set(_wine_build "${VENDOR_DIR}/proton-wine/build")
set(_wine_lib   "${INSTALL_DIR}/Wine/lib/wine")
if(NOT IS_DIRECTORY "${_wine_build}/dlls/ntdll/x86_64-windows" OR NOT IS_DIRECTORY "${_wine_lib}/x86_64-windows")
    message(FATAL_ERROR "Proton Wine build/install missing; build 'proton' target first.")
endif()

set(_cross64 "${BUILD_ROOT_DIR}/mullion-llvm23-win64.txt")
set(_native  "${BUILD_ROOT_DIR}/mullion-llvm23-native.txt")
flagon_write_mingw_cross_file("${_cross64}" "x86_64-w64-mingw32" "x86_64" "x86_64")
flagon_write_if_changed("${_native}" "[binaries]
c = '${CLANG23_BIN}/clang23-macos-x86_64'
cpp = '${CLANG23_BIN}/clangxx23-macos-x86_64'
objc = '${CLANG23_BIN}/clang23-macos-x86_64'
objcpp = '${CLANG23_BIN}/clangxx23-macos-x86_64'
")

# Prepend mounted Apple MobileAsset MetalToolchain cryptex (zero Xcode.app required)
set(_metal_prefix "")
file(GLOB _metal_dirs "/private/var/run/com.apple.security.cryptexd/mnt/com.apple.MobileAsset.MetalToolchain-*/Metal.xctoolchain/usr/metal/current/bin")
foreach(_mt IN LISTS _metal_dirs)
    if(EXISTS "${_mt}/metal")
        set(_metal_prefix "${_mt}:")
        break()
    endif()
endforeach()
set(ENV{PATH} "${_metal_prefix}/opt/homebrew/opt/llvm/bin:/opt/homebrew/bin:/usr/bin:/bin")

set(_tests_opt "false")
if(DEFINED ENV{WHISKY_MULLION_TESTS} AND NOT "$ENV{WHISKY_MULLION_TESTS}" STREQUAL "")
    set(_tests_opt "$ENV{WHISKY_MULLION_TESTS}")
endif()

set(_meson_opts
    --cross-file "${_cross64}"
    --native-file "${_native}"
    --prefix "${_stage}"
    --buildtype "${MESON_BUILDTYPE}"
    "-Db_ndebug=${MESON_NDEBUG}"
    "-Dstrip=${MESON_STRIP}"
    "-Dnative_llvm_path=${_llvm_prefix}"
    "-Dwine_build_path=${_wine_build}"
    -Dwine_builtin_dll=true
    -Dbuild_airconv_for_windows=false
    "-Dc_args=['-march=x86-64-v3','-mprefer-vector-width=128']"
    "-Dcpp_args=['-march=x86-64-v3','-mprefer-vector-width=128']"
    -Denable_d3d12=true
    "-Denable_tests=${_tests_opt}"
)

set(_cmd_file "${_build}/meson-private/cmd_line.txt")
if(NOT EXISTS "${_build}/build.ninja" OR NOT EXISTS "${_cmd_file}")
    flagon_run(COMMAND meson setup ${_meson_opts} "${_build}" WORKING_DIRECTORY "${_src}")
else()
    file(READ "${_cmd_file}" _cmd_txt)
    string(FIND "${_cmd_txt}" "${_native}" _has_nat)
    string(FIND "${_cmd_txt}" "${_cross64}" _has_x64)
    string(FIND "${_cmd_txt}" "lstdc++exp" _has_gcc)
    if(_has_nat EQUAL -1 OR _has_x64 EQUAL -1 OR NOT _has_gcc EQUAL -1)
        file(REMOVE_RECURSE "${_build}")
        flagon_run(COMMAND meson setup ${_meson_opts} "${_build}" WORKING_DIRECTORY "${_src}")
    else()
        string(FIND "${_cmd_txt}" "buildtype = ${MESON_BUILDTYPE}" _has_bt)
        string(FIND "${_cmd_txt}" "b_ndebug = ${MESON_NDEBUG}" _has_ndbg)
        string(FIND "${_cmd_txt}" "strip = ${MESON_STRIP}" _has_strip)
        string(FIND "${_cmd_txt}" "enable_tests = ${_tests_opt}" _has_tests)
        string(FIND "${_cmd_txt}" "native_llvm_path = ${_llvm_prefix}" _has_llvm)
        string(FIND "${_cmd_txt}" "wine_build_path = ${_wine_build}" _has_wb)
        string(FIND "${_cmd_txt}" "prefix = ${_stage}" _has_pfx)
        string(FIND "${_cmd_txt}" "x86-64-v3" _has_isa)
        if(_has_bt EQUAL -1 OR _has_ndbg EQUAL -1 OR _has_strip EQUAL -1 OR _has_tests EQUAL -1 OR _has_llvm EQUAL -1 OR _has_wb EQUAL -1 OR _has_pfx EQUAL -1 OR _has_isa EQUAL -1)
            flagon_run(COMMAND meson setup --reconfigure ${_meson_opts} "${_build}" WORKING_DIRECTORY "${_src}")
        endif()
    endif()
endif()

message(STATUS "Building Mullion for x86_64 Wine with ${BUILD_JOBS} job(s)")
if(_tests_opt STREQUAL "true")
    flagon_run(COMMAND ninja -C "${_build}" -j "${BUILD_JOBS}")
    flagon_run(COMMAND meson install -C "${_build}" --quiet)
else()
    # Build only the Wine builtin DLLs and winemetal.so (skip host_texel_forms /
    # verify_air_build which invokes xcrun under Rosetta x86_64).
    flagon_run(COMMAND ninja -C "${_build}" -j "${BUILD_JOBS}"
        src/winemetal/unix/winemetal.so
        src/winemetal/winemetal.dll
        src/dxgi/dxgi.dll
        src/d3d10/d3d10core.dll
        src/d3d11/d3d11.dll
        src/d3d12/d3d12.dll
        src/d3d12/d3d12core.dll
    )
    flagon_run(COMMAND meson install -C "${_build}" --no-rebuild --quiet)
endif()

message(STATUS "Installing Mullion builtins to ${_wine_lib}")
file(GLOB _stage_dlls "${_stage}/x86_64-windows/*.dll")
foreach(_dll IN LISTS _stage_dlls)
    # Stamp Wine builtin signature in stage so SHA-256 comparison matches installed copies
    # and Wine permits winemetal.dll to load its paired winemetal.so Unix library.
    flagon_mark_wine_builtin("${_dll}")
    get_filename_component(_base "${_dll}" NAME)
    set(_dst "${_wine_lib}/x86_64-windows/${_base}")
    set(_need_copy TRUE)
    if(EXISTS "${_dst}")
        file(SHA256 "${_dll}" _h1)
        file(SHA256 "${_dst}" _h2)
        if("${_h1}" STREQUAL "${_h2}")
            set(_need_copy FALSE)
        endif()
    endif()
    if(_need_copy)
        file(COPY_FILE "${_dll}" "${_dst}")
    endif()
endforeach()

set(_wm_src "${_stage}/x86_64-unix/winemetal.so")
set(_wm_dst "${_wine_lib}/x86_64-unix/winemetal.so")
set(_wm_updated FALSE)
if(EXISTS "${_wm_dst}")
    file(SHA256 "${_wm_src}" _w1)
    file(SHA256 "${_wm_dst}" _w2)
    if(NOT "${_w1}" STREQUAL "${_w2}")
        set(_wm_updated TRUE)
    endif()
else()
    set(_wm_updated TRUE)
endif()
if(_wm_updated)
    file(REMOVE "${_wm_dst}")
    file(COPY_FILE "${_wm_src}" "${_wm_dst}")
    flagon_run(COMMAND /usr/bin/codesign --force --sign - "${_wm_dst}")
endif()

foreach(_req d3d10core.dll d3d11.dll d3d12.dll d3d12core.dll dxgi.dll winemetal.dll)
    set(_req_path "${_wine_lib}/x86_64-windows/${_req}")
    if(NOT EXISTS "${_req_path}")
        message(FATAL_ERROR "Mullion install incomplete: missing ${_req}")
    endif()
    file(READ "${_req_path}" _sig_hex OFFSET 64 LIMIT 16 HEX)
    # "Wine builtin DLL" in ASCII hex
    if(NOT "${_sig_hex}" STREQUAL "57696e65206275696c74696e20444c4c")
        message(FATAL_ERROR "Mullion builtin signature missing on ${_req_path} (got ${_sig_hex})")
    endif()
endforeach()
if(NOT EXISTS "${_wm_dst}")
    message(FATAL_ERROR "Mullion install incomplete: missing winemetal.so")
endif()

if(_wm_updated)
    flagon_prewarm_rosetta_aot("${_wm_dst}")
endif()
message(STATUS "Mullion installed as the x86_64 Wine Direct3D backend.")
