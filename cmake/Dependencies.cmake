# External / vendored dependency targets.
# Platform-specific macOS targets (llvm-x86, kosmickrisp, proxychains) are gated
# behind FLAGON_IS_MACOS so FreeBSD builds only what it needs.

set(FLAGON_LLVM_MINGW_STAMP "${FLAGON_VENDOR_DIR}/llvm-mingw23/.built")
set(FLAGON_X86_DEPS_STAMP   "${FLAGON_X86_DEPS}/.built")
set(FLAGON_FFMPEG_STAMP     "${FLAGON_FFMPEG_DIR}/lib/libavcodec.a")
set(FLAGON_HOST_CURL_DIR    "${FLAGON_VENDOR_DIR}/host-curl")
set(FLAGON_HOST_CURL_STAMP  "${FLAGON_HOST_CURL_DIR}/.built")
set(_cmake_scripts          "${CMAKE_SOURCE_DIR}/cmake/scripts")
set(_script_common_args
    "-DFLAGON_BUILD_JOBS=${FLAGON_BUILD_JOBS}"
    "-DFLAGON_BUILD_TYPE=${CMAKE_BUILD_TYPE}"
)

add_custom_target(host-curl
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
            -P "${_cmake_scripts}/BuildHostCurl.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building host static libcurl + GnuTLS (vendor/host-curl, ${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)

add_custom_target(llvm-mingw
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
            -P "${_cmake_scripts}/BuildLlvmMingw.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building LLVM 23 Windows PE cross-toolchain (vendor/llvm-mingw23)"
    USES_TERMINAL
)

add_custom_target(x86-deps
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
            -P "${_cmake_scripts}/BuildX86Deps.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building x86_64 Wine runtime dependencies (vendor/x86-deps, ${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)

add_custom_target(ffmpeg
    COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
            -P "${_cmake_scripts}/BuildFfmpeg.cmake"
    WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
    COMMENT "Building pruned x86_64 FFmpeg (vendor/ffmpeg-x86, ${CMAKE_BUILD_TYPE})"
    USES_TERMINAL
)

if(FLAGON_IS_MACOS)
    set(FLAGON_LLVM_X86_STAMP "${FLAGON_VENDOR_DIR}/llvm23-x86_64/.built")
    set(FLAGON_KK_STAMP       "${FLAGON_VENDOR_DIR}/kosmickrisp/libvulkan_kosmickrisp.dylib")
    set(FLAGON_VVL_STAMP      "${FLAGON_VENDOR_DIR}/vulkan-validation/.built")

    add_custom_target(llvm-x86
        COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
                -P "${_cmake_scripts}/BuildLlvmX86.cmake"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Building LLVM 23 x86_64 static libraries (vendor/llvm23-x86_64, ${CMAKE_BUILD_TYPE})"
        USES_TERMINAL
    )

    add_custom_target(kosmickrisp
        COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
                -P "${_cmake_scripts}/BuildKosmicKrisp.cmake"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Building Mesa KosmicKrisp Vulkan-on-Metal driver (${CMAKE_BUILD_TYPE})"
        USES_TERMINAL
    )

    add_custom_target(vulkan-validation
        COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
                -P "${_cmake_scripts}/BuildVulkanValidation.cmake"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Building x86_64 Khronos Vulkan Validation Layers (${CMAKE_BUILD_TYPE})"
        USES_TERMINAL
    )

    add_custom_target(proxychains
        COMMAND ${FLAGON_BUILD_ENV} "${CMAKE_COMMAND}" ${_script_common_args}
                -P "${_cmake_scripts}/BuildProxyChains.cmake"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Building x86_64 proxychains-ng (${CMAKE_BUILD_TYPE})"
        USES_TERMINAL
    )
endif()
