# Cross-build x86_64 Khronos Vulkan Validation Layers (VK_LAYER_KHRONOS_validation).
# Replaces scripts/build-vulkan-validation-x86.sh (uses native CMake download/extract/JSON; zero jq).

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_require_clang23_wrappers()
flagon_clear_cross_env()

set(_out   "${VENDOR_DIR}/vulkan-validation")
set(_work  "${BUILD_ROOT_DIR}/vulkan-validation")
set(_deps  "${_work}/deps")
set(_stage "${_work}/stage")
file(MAKE_DIRECTORY "${_work}" "${_deps}" "${_stage}" "${_out}")

set(_ver       "vulkan-sdk-1.4.363.0")
set(_vh_sha    "4a078be12bef21cfebc09d878b77a63cff9d68f899254a0b00d0e37ef73e7f7e")
set(_vul_sha   "a5308b62e3bac84cf45c4d7dd5b830aabace4847fdb71f4fd7db3be034c2bebf")
set(_sh_sha    "5b3a0d099f5c7649e29c0938476c462e71d66ad89a0bde42fa1ba3eb476956c9")
set(_st_sha    "e6c83a215538fbfd265ccf398d3877985055df1273dbed73912bd05307664688")
set(_vvl_sha   "36720627913a591ae8ffc0f24b3c04f98af65242c9b7215d1944a85ff5b70e00")

set(_ccache_args "")
if(USE_CCACHE)
    set(_ccache_args -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
endif()

function(_cmake_dep src build prefix)
    file(REMOVE_RECURSE "${build}")
    flagon_run(
        COMMAND "${CMAKE_COMMAND}"
            -S "${src}" -B "${build}" -G Ninja
            "-DCMAKE_BUILD_TYPE=${CMAKE_SUB_BUILD_TYPE}"
            "-DCMAKE_C_COMPILER=${CLANG23_BIN}/clang23-macos-x86_64"
            "-DCMAKE_CXX_COMPILER=${CLANG23_BIN}/clangxx23-macos-x86_64"
            -DCMAKE_OSX_ARCHITECTURES=x86_64
            "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
            -DCMAKE_C_VISIBILITY_PRESET=hidden
            -DCMAKE_CXX_VISIBILITY_PRESET=hidden
            -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
            "-DCMAKE_C_FLAGS=${X86_64_ARCH_FLAGS}"
            "-DCMAKE_CXX_FLAGS=${X86_64_ARCH_FLAGS}"
            "-DCMAKE_INSTALL_PREFIX=${prefix}"
            "-DCMAKE_PREFIX_PATH=${_deps};${X86_DEPS}"
            "-DCMAKE_FIND_ROOT_PATH=${_deps};${X86_DEPS}"
            ${_ccache_args}
            ${ARGN}
    )
    flagon_run(COMMAND "${CMAKE_COMMAND}" --build "${build}" --parallel "${BUILD_JOBS}")
    flagon_run(COMMAND "${CMAKE_COMMAND}" --install "${build}")
endfunction()

flagon_download_verified("Vulkan-Utility-Libraries-${_ver}.tar.gz" "${_vul_sha}"
    "https://codeload.github.com/KhronosGroup/Vulkan-Utility-Libraries/tar.gz/refs/tags/${_ver}")
flagon_download_verified("SPIRV-Headers-${_ver}.tar.gz" "${_sh_sha}"
    "https://codeload.github.com/KhronosGroup/SPIRV-Headers/tar.gz/refs/tags/${_ver}")
flagon_download_verified("SPIRV-Tools-${_ver}.tar.gz" "${_st_sha}"
    "https://codeload.github.com/KhronosGroup/SPIRV-Tools/tar.gz/refs/tags/${_ver}")
flagon_download_verified("Vulkan-ValidationLayers-${_ver}.tar.gz" "${_vvl_sha}"
    "https://codeload.github.com/KhronosGroup/Vulkan-ValidationLayers/tar.gz/refs/tags/${_ver}")

if(NOT IS_DIRECTORY "${X86_DEPS}/share/cmake/VulkanHeaders")
    flagon_download_verified("Vulkan-Headers-${_ver}.tar.gz" "${_vh_sha}"
        "https://codeload.github.com/KhronosGroup/Vulkan-Headers/tar.gz/refs/tags/${_ver}")
    flagon_unpack_strip("Vulkan-Headers-${_ver}.tar.gz" "${_work}/vulkan-headers-src")
    _cmake_dep("${_work}/vulkan-headers-src" "${_work}/vulkan-headers-build" "${_deps}")
endif()

flagon_unpack_strip("Vulkan-Utility-Libraries-${_ver}.tar.gz" "${_work}/vul-src")
_cmake_dep("${_work}/vul-src" "${_work}/vul-build" "${_deps}" -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF -DBUILD_WERROR=OFF)

flagon_unpack_strip("SPIRV-Headers-${_ver}.tar.gz" "${_work}/spirv-headers-src")
_cmake_dep("${_work}/spirv-headers-src" "${_work}/spirv-headers-build" "${_deps}" -DSPIRV_HEADERS_ENABLE_TESTS=OFF)

flagon_unpack_strip("SPIRV-Tools-${_ver}.tar.gz" "${_work}/spirv-tools-src")
_cmake_dep("${_work}/spirv-tools-src" "${_work}/spirv-tools-build" "${_deps}"
    -DBUILD_SHARED_LIBS=OFF
    "-DSPIRV-Headers_SOURCE_DIR=${_work}/spirv-headers-src"
    -DSPIRV_SKIP_TESTS=ON -DSPIRV_SKIP_EXECUTABLES=ON -DSPIRV_WERROR=OFF -DSPIRV_TOOLS_BUILD_STATIC=ON)

flagon_unpack_strip("Vulkan-ValidationLayers-${_ver}.tar.gz" "${_work}/vvl-src")
file(REMOVE_RECURSE "${_stage}")
file(MAKE_DIRECTORY "${_stage}")
_cmake_dep("${_work}/vvl-src" "${_work}/vvl-build" "${_stage}"
    "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-headerpad_max_install_names -Wl,-dead_strip -Wl,-dead_strip_dylibs"
    -DUPDATE_DEPS=OFF -DBUILD_TESTS=OFF -DBUILD_WERROR=OFF -DUSE_MIMALLOC=OFF -DVVL_CODEGEN=OFF)

file(GLOB_RECURSE _dylib_candidates "${_stage}/*libVkLayer_khronos_validation.dylib")
file(GLOB_RECURSE _json_candidates  "${_stage}/*VkLayer_khronos_validation.json")
if(NOT _dylib_candidates OR NOT _json_candidates)
    message(FATAL_ERROR "Staged validation layer artifacts not found under ${_stage}")
endif()
list(GET _dylib_candidates 0 _dylib_src)
list(GET _json_candidates  0 _json_src)

set(_dylib_out "${_out}/libVkLayer_khronos_validation.dylib")
set(_json_out  "${_out}/VkLayer_khronos_validation.json")
file(COPY_FILE "${_dylib_src}" "${_dylib_out}")
flagon_run(COMMAND /usr/bin/install_name_tool -id "${_dylib_out}" "${_dylib_out}")
flagon_run(COMMAND /usr/bin/codesign --force --sign - "${_dylib_out}")

file(READ "${_json_src}" _manifest)
string(JSON _lib_json STRING_ENCODE "${_dylib_out}")
string(JSON _manifest SET "${_manifest}" layer library_path "${_lib_json}")
file(WRITE "${_json_out}" "${_manifest}\n")

file(REMOVE_RECURSE "${_work}")
file(TOUCH "${_out}/.built")
message(STATUS "Installed Vulkan Validation Layers to ${_out}")
