# Build x86_64 proxychains-ng and install libproxychains4.dylib into Libraries/ProxyChains.
# Replaces scripts/build-proxychains.sh.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
flagon_require_clang23_wrappers()

set(_src  "${VENDOR_DIR}/proxychains-ng")
set(_repo "https://github.com/rofl0r/proxychains-ng")
set(_pin  "v4.17")

if(NOT EXISTS "${_src}/.git")
    message(STATUS "Cloning proxychains-ng ${_pin}")
    flagon_run(COMMAND git clone --branch "${_pin}" --depth 1 "${_repo}" "${_src}")
else()
    execute_process(COMMAND git -C "${_src}" checkout -q "${_pin}" OUTPUT_QUIET ERROR_QUIET)
endif()

message(STATUS "Building proxychains-ng (x86_64, ${BUILD_TYPE}) from ${_src}")
flagon_run(COMMAND ./configure WORKING_DIRECTORY "${_src}")
execute_process(COMMAND /Library/Developer/CommandLineTools/usr/bin/make -s clean WORKING_DIRECTORY "${_src}" OUTPUT_QUIET ERROR_QUIET)
flagon_run(
    COMMAND /Library/Developer/CommandLineTools/usr/bin/make -s
            "CC=${CLANG23_BIN}/clang23-macos-x86_64 ${X86_64_ARCH_FLAGS} ${AUTOTOOLS_OPT_FLAGS} -Wno-error=incompatible-function-pointer-types"
            libproxychains4.dylib
    WORKING_DIRECTORY "${_src}"
)

set(_dylib "${_src}/libproxychains4.dylib")
execute_process(COMMAND /usr/bin/lipo -archs "${_dylib}" OUTPUT_VARIABLE _archs OUTPUT_STRIP_TRAILING_WHITESPACE)
if(NOT _archs MATCHES "x86_64")
    message(FATAL_ERROR "libproxychains4.dylib is not x86_64 (got: ${_archs})")
endif()
if(STRIP_ARTIFACTS)
    flagon_run(COMMAND /usr/bin/strip -x "${_dylib}")
endif()

file(MAKE_DIRECTORY "${INSTALL_DIR}/ProxyChains")
file(COPY_FILE "${_dylib}" "${INSTALL_DIR}/ProxyChains/libproxychains4.dylib")
message(STATUS "Installed ${INSTALL_DIR}/ProxyChains/libproxychains4.dylib")
