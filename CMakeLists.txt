cmake_minimum_required(VERSION 3.30)

project(Flagon VERSION 1.0.0 LANGUAGES NONE)

if(NOT APPLE)
    message(FATAL_ERROR "Flagon only supports macOS.")
endif()

# === Global Options ===
set(FLAGON_BUILD_JOBS "1" CACHE STRING "Default parallelism for sub-builds and Swift/Wine compilation")
set(FLAGON_MACOS_DEPLOYMENT_TARGET "27.0" CACHE STRING "Minimum macOS deployment target")
option(FLAGON_CCACHE "Use ccache when available for C/C++ sub-builds" ON)

list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake")

include(Toolchain)
include(Dependencies)

add_subdirectory(Flagon)
add_subdirectory(runtime/media)
add_subdirectory(runtime/x87-jit)

include(Proton)
include(Tests)

add_custom_target(all-stack
    DEPENDS install-app proton mullion
    COMMENT "Build and install Flagon.app, Proton Wine, and Mullion"
)
