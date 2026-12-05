cmake_minimum_required(VERSION 3.30)

project(Flagon VERSION 1.0.0 LANGUAGES NONE)

set(FLAGON_IS_MACOS   FALSE)
set(FLAGON_IS_FREEBSD FALSE)
if(APPLE)
    set(FLAGON_IS_MACOS TRUE)
elseif(CMAKE_SYSTEM_NAME STREQUAL "FreeBSD")
    set(FLAGON_IS_FREEBSD TRUE)
else()
    message(FATAL_ERROR "Flagon supports macOS and FreeBSD (detected: ${CMAKE_SYSTEM_NAME}).")
endif()

# === Global Options ===
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE "Release" CACHE STRING "Build type (Release, RelWithDebInfo, MinSizeRel, Debug)" FORCE)
endif()
set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS Release RelWithDebInfo MinSizeRel Debug)
if(NOT CMAKE_BUILD_TYPE MATCHES "^(Release|RelWithDebInfo|MinSizeRel|Debug)$")
    message(FATAL_ERROR "Unsupported CMAKE_BUILD_TYPE='${CMAKE_BUILD_TYPE}'. Expected Release, RelWithDebInfo, MinSizeRel, or Debug.")
endif()
message(STATUS "Flagon build type: ${CMAKE_BUILD_TYPE}")

set(CMAKE_C_VISIBILITY_PRESET hidden)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)
set(FLAGON_BUILD_JOBS "1" CACHE STRING "Default parallelism for sub-builds and Swift/Wine compilation")
if(FLAGON_IS_MACOS)
    set(FLAGON_MACOS_DEPLOYMENT_TARGET "27.0" CACHE STRING "Minimum macOS deployment target")
endif()
option(FLAGON_CCACHE "Use ccache when available for C/C++ sub-builds" ON)

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake")

include(Toolchain)
include(Dependencies)

add_subdirectory(runtime/http)
if(FLAGON_IS_MACOS)
    add_subdirectory(Flagon)
endif()
add_subdirectory(runtime/media)
add_subdirectory(runtime/x87-jit)

include(Proton)
include(Tests)

if(FLAGON_IS_MACOS)
    add_custom_target(all-stack
        DEPENDS install-app proton mullion
        COMMENT "Build and install Flagon.app, Proton Wine, and Mullion"
    )
else()
    add_custom_target(all-stack
        DEPENDS proton dxvk
        COMMENT "Build and install Proton Wine and DXVK"
    )
endif()
