# Flagon macOS SwiftUI Application — built directly with Command Line Tools `swiftc`
# and macOS CLI utilities (plutil, codesign). Zero Xcode.app / SPM dependencies.

file(GLOB_RECURSE FLAGON_SWIFT_SOURCES CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/*.swift"
)
list(SORT FLAGON_SWIFT_SOURCES)

file(GLOB FLAGON_ICON_PNGS CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Assets.xcassets/AppIcon.appiconset/*.png"
)

set(FLAGON_BIN_OUT         "${CMAKE_CURRENT_BINARY_DIR}/Flagon")
set(FLAGON_APP_BUNDLE      "${CMAKE_BINARY_DIR}/Flagon.app")
set(FLAGON_INFO_PLIST      "${CMAKE_CURRENT_BINARY_DIR}/Info.plist")
set(FLAGON_ASSEMBLE_SCRIPT "${CMAKE_CURRENT_SOURCE_DIR}/cmake/AssembleApp.cmake")
set(FLAGON_INSTALL_SCRIPT  "${CMAKE_CURRENT_SOURCE_DIR}/cmake/InstallApp.cmake")

configure_file(
    "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Info.plist.in"
    "${FLAGON_INFO_PLIST}"
    @ONLY
)

set(_swift_flags
    -target "arm64-apple-macosx${FLAGON_SWIFT_DEPLOYMENT_TARGET}"
    -sdk "${FLAGON_SWIFT_SDK}"
    ${FLAGON_SWIFT_PLUGIN_FLAGS}
    -module-cache-path "${CMAKE_CURRENT_BINARY_DIR}/ModuleCache"
    -swift-version 6
    -module-name Flagon
    -parse-as-library
    ${FLAGON_SWIFT_OPT_FLAGS}
    -Xlinker -dead_strip
    -Xlinker -dead_strip_dylibs
    -j "${FLAGON_BUILD_JOBS}"
    -framework AppKit
    -framework SwiftUI
    -framework Metal
    -framework MetalKit
    -framework CoreText
    -framework UniformTypeIdentifiers
    -framework OSLog
    -import-objc-header "${FLAGON_HTTP_INCLUDE_DIR}/flagon_http.h"
    ${FLAGON_HTTP_LINK_FLAGS}
)

add_custom_command(
    OUTPUT "${FLAGON_BIN_OUT}"
    COMMAND "${FLAGON_SWIFTC}" ${_swift_flags} ${FLAGON_SWIFT_SOURCES} "${FLAGON_HTTP_LIB}" -o "${FLAGON_BIN_OUT}"
    DEPENDS ${FLAGON_SWIFT_SOURCES} "${FLAGON_HTTP_LIB}" "${FLAGON_HTTP_INCLUDE_DIR}/flagon_http.h" "${FLAGON_HOST_CURL_STAMP}"
    COMMENT "Compiling Flagon Swift binary (Release)"
    VERBATIM
)

add_custom_command(
    OUTPUT "${FLAGON_APP_BUNDLE}/Contents/MacOS/Flagon"
    COMMAND "${CMAKE_COMMAND}"
            "-DREPO_ROOT=${CMAKE_SOURCE_DIR}"
            "-DBIN_PATH=${FLAGON_BIN_OUT}"
            "-DINFO_PLIST_SRC=${FLAGON_INFO_PLIST}"
            "-DAPP_BUNDLE=${FLAGON_APP_BUNDLE}"
            -P "${FLAGON_ASSEMBLE_SCRIPT}"
    DEPENDS
        "${FLAGON_BIN_OUT}"
        "${FLAGON_INFO_PLIST}"
        "${FLAGON_ASSEMBLE_SCRIPT}"
        "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Flagon.entitlements"
        "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Localizable.xcstrings"
        "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Assets.xcassets/FlagonSeal.dataset/FlagonSeal.ttf"
        "${CMAKE_CURRENT_SOURCE_DIR}/Views/Cards/WinePourShader.metal"
        ${FLAGON_ICON_PNGS}
    COMMENT "Assembling ${FLAGON_APP_BUNDLE}"
    VERBATIM
)

add_custom_target(app ALL
    DEPENDS "${FLAGON_APP_BUNDLE}/Contents/MacOS/Flagon"
)

add_custom_target(install-app
    COMMAND "${CMAKE_COMMAND}" "-DAPP_BUNDLE=${FLAGON_APP_BUNDLE}" -P "${FLAGON_INSTALL_SCRIPT}"
    DEPENDS app "${FLAGON_INSTALL_SCRIPT}"
    COMMENT "Installing Flagon.app to /Applications/Flagon.app"
    USES_TERMINAL
)

add_custom_target(run
    COMMAND /usr/bin/open /Applications/Flagon.app
    DEPENDS install-app
    COMMENT "Launching /Applications/Flagon.app"
)

# --- Swift formatting / linting (never run automatically during build) ---
add_custom_target(lint
    COMMAND /usr/bin/env swift format lint --strict -r "${CMAKE_CURRENT_SOURCE_DIR}"
    COMMENT "Checking Swift formatting with swift-format"
)

add_custom_target(format
    COMMAND /usr/bin/env swift format --in-place -r "${CMAKE_CURRENT_SOURCE_DIR}"
    COMMENT "Formatting Swift sources in place with swift-format"
)

find_program(FLAGON_SWIFTLINT NAMES swiftlint)
if(FLAGON_SWIFTLINT)
    add_custom_target(lint-swiftlint
        COMMAND "${FLAGON_SWIFTLINT}" lint --strict
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        COMMENT "Running strict SwiftLint checks"
    )
endif()
