# Toolchain discovery for macOS (pure Command Line Tools + Homebrew LLVM 23, zero Xcode)
# and FreeBSD (base/ports Clang + native x86_64 host).

set(FLAGON_SCRIPTS_DIR    "${CMAKE_SOURCE_DIR}/scripts")
set(FLAGON_VENDOR_DIR     "${CMAKE_SOURCE_DIR}/vendor")
set(FLAGON_X86_DEPS       "${FLAGON_VENDOR_DIR}/x86-deps")
set(FLAGON_FFMPEG_DIR     "${FLAGON_VENDOR_DIR}/ffmpeg-x86")
set(FLAGON_LLVM_MINGW_BIN "${FLAGON_VENDOR_DIR}/llvm-mingw23/bin")

# Unified x86-64-v3 / Haswell ISA baseline shared by macOS Rosetta 2 and FreeBSD x86_64.
set(FLAGON_X86_64_ARCH_FLAGS "-march=x86-64-v3" "-mprefer-vector-width=128")
set(FLAGON_I386_ARCH_FLAGS   "-march=haswell" "-mprefer-vector-width=128" "-mfpmath=sse")

# Derive optimization/debug flags for C/C++ and Swift targets from CMAKE_BUILD_TYPE.
if(CMAKE_BUILD_TYPE STREQUAL "Release")
    set(FLAGON_C_OPT_FLAGS     -O2 -DNDEBUG)
    set(FLAGON_SWIFT_OPT_FLAGS -O -whole-module-optimization)
    set(FLAGON_STRIP_BINARIES  TRUE)
elseif(CMAKE_BUILD_TYPE STREQUAL "MinSizeRel")
    set(FLAGON_C_OPT_FLAGS     -Os -DNDEBUG)
    set(FLAGON_SWIFT_OPT_FLAGS -Osize -whole-module-optimization)
    set(FLAGON_STRIP_BINARIES  TRUE)
elseif(CMAKE_BUILD_TYPE STREQUAL "RelWithDebInfo")
    set(FLAGON_C_OPT_FLAGS     -O2 -g -DNDEBUG)
    set(FLAGON_SWIFT_OPT_FLAGS -O -g -whole-module-optimization)
    set(FLAGON_STRIP_BINARIES  FALSE)
else()
    set(FLAGON_C_OPT_FLAGS     -O0 -g)
    set(FLAGON_SWIFT_OPT_FLAGS -Onone -g)
    set(FLAGON_STRIP_BINARIES  FALSE)
endif()

if(FLAGON_IS_MACOS)
    set(FLAGON_INSTALL_DIR "$ENV{HOME}/Library/Application Support/dev.cyyever.Flagon/Libraries")

    # --- macOS SDK (prefer Command Line Tools directly, never require Xcode.app) ---
    set(_clt_sdk "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk")
    if(IS_DIRECTORY "${_clt_sdk}/usr/include")
        get_filename_component(FLAGON_MACOS_SDK "${_clt_sdk}" REALPATH)
    else()
        execute_process(
            COMMAND /usr/bin/xcrun --show-sdk-path
            OUTPUT_VARIABLE FLAGON_MACOS_SDK
            OUTPUT_STRIP_TRAILING_WHITESPACE
            RESULT_VARIABLE _sdk_rc
        )
        if(NOT _sdk_rc EQUAL 0 OR NOT IS_DIRECTORY "${FLAGON_MACOS_SDK}/usr/include")
            message(FATAL_ERROR "macOS SDK not found. Install Command Line Tools: xcode-select --install")
        endif()
    endif()
    message(STATUS "macOS SDK (CLT): ${FLAGON_MACOS_SDK}")

    # SwiftUI on macOS 27.2 SDK requires libSwiftUIMacros.dylib which Apple currently omits
    # from Command Line Tools. Prefer CLT's MacOSX26.sdk for Swift when libSwiftUIMacros is
    # absent from CLT so building Flagon.app stays 100% Xcode-free.
    set(FLAGON_SWIFT_SDK "${FLAGON_MACOS_SDK}")
    set(FLAGON_SWIFT_DEPLOYMENT_TARGET "${FLAGON_MACOS_DEPLOYMENT_TARGET}")
    set(FLAGON_SWIFT_PLUGIN_FLAGS "")
    if(EXISTS "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib")
        set(FLAGON_SWIFT_PLUGIN_FLAGS "-plugin-path" "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins")
    elseif(IS_DIRECTORY "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk/usr/include")
        get_filename_component(FLAGON_SWIFT_SDK "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk" REALPATH)
        set(FLAGON_SWIFT_DEPLOYMENT_TARGET "26.0")
    endif()
    message(STATUS "Swift SDK (CLT): ${FLAGON_SWIFT_SDK} (target macOS ${FLAGON_SWIFT_DEPLOYMENT_TARGET})")

    find_program(FLAGON_SWIFTC
        NAMES swiftc
        PATHS /Library/Developer/CommandLineTools/usr/bin /usr/bin
        NO_DEFAULT_PATH
    )
    if(NOT FLAGON_SWIFTC)
        find_program(FLAGON_SWIFTC NAMES swiftc REQUIRED)
    endif()
    message(STATUS "Swift compiler:  ${FLAGON_SWIFTC}")

    find_program(FLAGON_PLUTIL   NAMES plutil   PATHS /usr/bin REQUIRED)
    find_program(FLAGON_CODESIGN NAMES codesign PATHS /usr/bin REQUIRED)
    find_program(FLAGON_AR       NAMES ar       PATHS /Library/Developer/CommandLineTools/usr/bin /usr/bin REQUIRED)

    find_program(FLAGON_CLANG23   NAMES clang   PATHS /opt/homebrew/opt/llvm/bin NO_DEFAULT_PATH REQUIRED)
    find_program(FLAGON_CLANGXX23 NAMES clang++ PATHS /opt/homebrew/opt/llvm/bin NO_DEFAULT_PATH REQUIRED)
    message(STATUS "Clang 23:        ${FLAGON_CLANG23}")

    set(FLAGON_CLANG23_WRAPPER_DIR "${CMAKE_SOURCE_DIR}/build/clang23-macos-bin")
    file(MAKE_DIRECTORY "${FLAGON_CLANG23_WRAPPER_DIR}")

    function(_flagon_write_clang_wrapper name tool arch)
        set(_dst "${FLAGON_CLANG23_WRAPPER_DIR}/${name}")
        set(_content "#!/bin/sh\nexec \"${tool}\" -arch ${arch} -mmacosx-version-min=${FLAGON_MACOS_DEPLOYMENT_TARGET} -isysroot \"${FLAGON_MACOS_SDK}\" -ftrivial-auto-var-init=zero -Qunused-arguments \"$@\"\n")
        set(_existing "")
        if(EXISTS "${_dst}")
            file(READ "${_dst}" _existing)
        endif()
        if(NOT _existing STREQUAL _content)
            file(WRITE "${_dst}" "${_content}")
            file(CHMOD "${_dst}" PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE GROUP_READ GROUP_EXECUTE WORLD_READ WORLD_EXECUTE)
        endif()
    endfunction()

    _flagon_write_clang_wrapper(clang23-macos-x86_64   "${FLAGON_CLANG23}"   x86_64)
    _flagon_write_clang_wrapper(clangxx23-macos-x86_64 "${FLAGON_CLANGXX23}" x86_64)
    _flagon_write_clang_wrapper(clang23-macos-arm64    "${FLAGON_CLANG23}"   arm64)
    _flagon_write_clang_wrapper(clangxx23-macos-arm64  "${FLAGON_CLANGXX23}" arm64)

    set(FLAGON_X86_CC    "${FLAGON_CLANG23_WRAPPER_DIR}/clang23-macos-x86_64")
    set(FLAGON_X86_CXX   "${FLAGON_CLANG23_WRAPPER_DIR}/clangxx23-macos-x86_64")
    set(FLAGON_ARM64_CC  "${FLAGON_CLANG23_WRAPPER_DIR}/clang23-macos-arm64")
    set(FLAGON_ARM64_CXX "${FLAGON_CLANG23_WRAPPER_DIR}/clangxx23-macos-arm64")
    set(FLAGON_HOST_CXX  "${FLAGON_ARM64_CXX}")
else()
    # FreeBSD native x86_64 host
    set(FLAGON_INSTALL_DIR "$ENV{HOME}/.local/share/flagon/Libraries")
    find_program(FLAGON_AR      NAMES ar      REQUIRED)
    find_program(FLAGON_X86_CC  NAMES clang23 clang cc  REQUIRED)
    find_program(FLAGON_X86_CXX NAMES clang++23 clang++ c++ REQUIRED)
    set(FLAGON_HOST_CXX "${FLAGON_X86_CXX}")
endif()

if(FLAGON_CCACHE)
    set(FLAGON_CCACHE_ENV "WHISKY_CCACHE=1")
else()
    set(FLAGON_CCACHE_ENV "WHISKY_CCACHE=0")
endif()

set(FLAGON_BUILD_ENV
    ${CMAKE_COMMAND} -E env
    "WHISKY_BUILD_JOBS=${FLAGON_BUILD_JOBS}"
    "${FLAGON_CCACHE_ENV}"
)
if(FLAGON_IS_MACOS)
    list(APPEND FLAGON_BUILD_ENV
        "MACOSX_DEPLOYMENT_TARGET=${FLAGON_MACOS_DEPLOYMENT_TARGET}"
        "SDKROOT=${FLAGON_MACOS_SDK}"
    )
endif()
