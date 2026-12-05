# Sign Wine launchers, Game.app, and winemetal.so for MetalFX & macOS Game Mode.
# Replaces scripts/sign-wine.sh. Usage: cmake -DWINE_ROOT=<dir> -P cmake/scripts/SignWine.cmake

cmake_minimum_required(VERSION 3.30)

if(NOT DEFINED WINE_ROOT OR "${WINE_ROOT}" STREQUAL "")
    message(FATAL_ERROR "SignWine.cmake: missing required -DWINE_ROOT=<dir>")
endif()

foreach(_rel bin/wine lib/wine/x86_64-unix/wine)
    set(_launcher "${WINE_ROOT}/${_rel}")
    if(NOT EXISTS "${_launcher}")
        message(FATAL_ERROR "Missing Wine launcher: ${_launcher}")
    endif()
    execute_process(
        COMMAND /usr/bin/codesign --force --sign - --identifier dev.cyyever.Flagon.wine --timestamp=none "${_launcher}"
        RESULT_VARIABLE _rc
    )
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "codesign failed on ${_launcher}")
    endif()
    execute_process(COMMAND /usr/bin/codesign --verify --strict "${_launcher}" RESULT_VARIABLE _rc)
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "codesign verify failed on ${_launcher}")
    endif()
endforeach()

set(_game_app "${WINE_ROOT}/Game.app")
if(IS_DIRECTORY "${_game_app}")
    execute_process(
        COMMAND /usr/bin/codesign --force --sign - --identifier dev.cyyever.Flagon.wine-game --timestamp=none "${_game_app}"
        RESULT_VARIABLE _rc
    )
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "codesign failed on ${_game_app}")
    endif()
    execute_process(COMMAND /usr/bin/codesign --verify --strict "${_game_app}" RESULT_VARIABLE _rc)
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "codesign verify failed on ${_game_app}")
    endif()
endif()

set(_winemetal "${WINE_ROOT}/lib/wine/x86_64-unix/winemetal.so")
if(EXISTS "${_winemetal}")
    execute_process(
        COMMAND /usr/bin/codesign --force --sign - --timestamp=none "${_winemetal}"
        RESULT_VARIABLE _rc
    )
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "codesign failed on ${_winemetal}")
    endif()
    execute_process(COMMAND /usr/bin/codesign --verify --strict "${_winemetal}" RESULT_VARIABLE _rc)
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "codesign verify failed on ${_winemetal}")
    endif()
endif()
