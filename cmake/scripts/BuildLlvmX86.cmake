# Cross-build LLVM 23 static libraries for Mullion's x86_64 Wine bridge.
# Replaces scripts/build-llvm-x86.sh.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_require_clang23_wrappers()

set(_ver    "23.1.7")
set(_sha    "dad1251bcc0b96000c6dc68097b571b7de9794cb77c30c0adbd35d297de6923c")
set(_file   "llvm-project-${_ver}.src.tar.xz")
set(_url    "https://github.com/llvm/llvm-project/releases/download/llvmorg-${_ver}/${_file}")
set(_src    "${VENDOR_DIR}/llvm23-source/llvm-project-${_ver}.src")
set(_build  "${VENDOR_DIR}/llvm23-build-x86_64")
set(_prefix "${VENDOR_DIR}/llvm23-x86_64")

flagon_download_verified("${_file}" "${_sha}" "${_url}")

if(NOT EXISTS "${_src}/llvm/CMakeLists.txt")
    file(MAKE_DIRECTORY "${VENDOR_DIR}/llvm23-source")
    message(STATUS "Extracting ${_file}")
    file(ARCHIVE_EXTRACT INPUT "${DOWNLOADS_DIR}/${_file}" DESTINATION "${VENDOR_DIR}/llvm23-source")
endif()

set(ENV{CCACHE_DISABLE} "1")
message(STATUS "Configuring LLVM ${_ver} for x86_64 macOS (Clang 23, ${BUILD_TYPE})")
flagon_run(
    COMMAND "${CMAKE_COMMAND}"
        -S "${_src}/llvm"
        -B "${_build}"
        -G Ninja
        "-DCMAKE_BUILD_TYPE=${CMAKE_SUB_BUILD_TYPE}"
        "-DCMAKE_C_COMPILER=${CLANG23_BIN}/clang23-macos-x86_64"
        "-DCMAKE_CXX_COMPILER=${CLANG23_BIN}/clangxx23-macos-x86_64"
        -DCMAKE_CXX_STANDARD=26
        -DCMAKE_C_VISIBILITY_PRESET=hidden
        -DCMAKE_CXX_VISIBILITY_PRESET=hidden
        -DCMAKE_VISIBILITY_INLINES_HIDDEN=ON
        "-DCMAKE_INSTALL_PREFIX=${_prefix}"
        -DCMAKE_OSX_ARCHITECTURES=x86_64
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
        "-DCMAKE_C_FLAGS=${X86_64_ARCH_FLAGS}"
        "-DCMAKE_CXX_FLAGS=${X86_64_ARCH_FLAGS}"
        -DLLVM_HOST_TRIPLE=x86_64-apple-darwin
        -DLLVM_DEFAULT_TARGET_TRIPLE=x86_64-apple-darwin
        -DLLVM_TARGETS_TO_BUILD=
        -DLLVM_ENABLE_PROJECTS=
        "-DLLVM_ENABLE_ASSERTIONS=${LLVM_ASSERTIONS}"
        -DLLVM_ENABLE_RTTI=OFF
        -DLLVM_ENABLE_ZLIB=OFF
        -DLLVM_ENABLE_ZSTD=OFF
        -DLLVM_ENABLE_LIBXML2=OFF
        -DLLVM_ENABLE_TERMINFO=OFF
        -DLLVM_ENABLE_LIBEDIT=OFF
        -DLLVM_ENABLE_CURSES=OFF
        -DLLVM_ENABLE_BACKTRACES=OFF
        -DLLVM_ENABLE_CRASH_OVERRIDES=OFF
        -DLLVM_ENABLE_OCAMLDOC=OFF
        -DLLVM_ENABLE_BINDINGS=OFF
        -DLLVM_ENABLE_PLUGINS=OFF
        -DLLVM_BUILD_LLVM_DYLIB=OFF
        -DLLVM_LINK_LLVM_DYLIB=OFF
        -DLLVM_INCLUDE_TESTS=OFF
        -DLLVM_BUILD_TESTS=OFF
        -DLLVM_INCLUDE_BENCHMARKS=OFF
        -DLLVM_INCLUDE_EXAMPLES=OFF
        -DLLVM_BUILD_EXAMPLES=OFF
        -DLLVM_INCLUDE_DOCS=OFF
        -DLLVM_BUILD_DOCS=OFF
        -DLLVM_INCLUDE_UTILS=OFF
        -DLLVM_BUILD_UTILS=OFF
        -DLLVM_OPTIMIZED_TABLEGEN=ON
)

message(STATUS "Building LLVM ${_ver} static libraries with ${BUILD_JOBS} job(s)")
flagon_run(
    COMMAND ninja -C "${_build}" -j "${BUILD_JOBS}"
            install-llvm-libraries install-llvm-headers install-llvm-config
)

execute_process(COMMAND "${_prefix}/bin/llvm-config" --version OUTPUT_VARIABLE _actual_ver OUTPUT_STRIP_TRAILING_WHITESPACE)
execute_process(COMMAND "${_prefix}/bin/llvm-config" --host-target OUTPUT_VARIABLE _actual_tgt OUTPUT_STRIP_TRAILING_WHITESPACE)
execute_process(COMMAND "${_prefix}/bin/llvm-config" --assertion-mode OUTPUT_VARIABLE _asserts OUTPUT_STRIP_TRAILING_WHITESPACE)
if(NOT "${_actual_ver}" STREQUAL "${_ver}" OR NOT _actual_tgt MATCHES "^x86_64-" OR NOT "${_asserts}" STREQUAL "${LLVM_ASSERTIONS}")
    message(FATAL_ERROR "LLVM verification failed: version=${_actual_ver} target=${_actual_tgt} assertions=${_asserts}")
endif()

file(REMOVE_RECURSE "${_build}")
file(TOUCH "${_prefix}/.built")
message(STATUS "LLVM ${_actual_ver} installed for ${_actual_tgt} at ${_prefix}")
