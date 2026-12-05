# Pure CMake bundle assembler for Flagon.app (zero Xcode, zero bash, zero jq).
# Required -D variables:
#   REPO_ROOT, BIN_PATH, INFO_PLIST_SRC, APP_BUNDLE

cmake_minimum_required(VERSION 3.30)

foreach(_v REPO_ROOT BIN_PATH INFO_PLIST_SRC APP_BUNDLE)
    if(NOT DEFINED ${_v} OR "${${_v}}" STREQUAL "")
        message(FATAL_ERROR "AssembleApp.cmake: missing required -D${_v}=...")
    endif()
endforeach()

set(CONTENTS   "${APP_BUNDLE}/Contents")
set(MACOS_DIR  "${CONTENTS}/MacOS")
set(RES_DIR    "${CONTENTS}/Resources")
set(FLAGON_RES "${REPO_ROOT}/Flagon/Resources")
set(APPICONSET "${FLAGON_RES}/Assets.xcassets/AppIcon.appiconset")

file(MAKE_DIRECTORY "${MACOS_DIR}" "${RES_DIR}")

# 1. Executable + PkgInfo
file(COPY_FILE "${BIN_PATH}" "${MACOS_DIR}/Flagon")
file(CHMOD "${MACOS_DIR}/Flagon" PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE GROUP_READ GROUP_EXECUTE WORLD_READ WORLD_EXECUTE)
file(WRITE "${CONTENTS}/PkgInfo" "APPL????")

# 2. Pack AppIcon.icns from PNGs (Apple ICNS v2 PNG chunks via native CMake hex + /usr/bin/xxd)
function(_be32_hex value out_var)
    math(EXPR _h "${value}" OUTPUT_FORMAT HEXADECIMAL)
    string(SUBSTRING "${_h}" 2 -1 _h)
    string(LENGTH "${_h}" _len)
    while(_len LESS 8)
        set(_h "0${_h}")
        math(EXPR _len "${_len} + 1")
    endwhile()
    set(${out_var} "${_h}" PARENT_SCOPE)
endfunction()

set(_icns_entries
    "69637034:16R64x1.png"   # icp4 (16x16)
    "69633131:16@2x.png"     # ic11 (32x32)
    "69637035:32R64x1.png"   # icp5 (32x32)
    "69633132:32@2x.png"     # ic12 (64x64)
    "69633037:128R128x1.png" # ic07 (128x128)
    "69633133:128@2x.png"    # ic13 (256x256)
    "69633038:256R256x1.png" # ic08 (256x256)
    "69633134:256@2x.png"    # ic14 (512x512)
    "69633039:512R512x1.png" # ic09 (512x512)
    "69633130:512@2x.png"    # ic10 (1024x1024)
)

set(_icns_body_hex "")
set(_icns_body_bytes 0)
foreach(_entry IN LISTS _icns_entries)
    string(REGEX REPLACE ":.*" "" _ostype_hex "${_entry}")
    string(REGEX REPLACE "^[^:]+:" "" _png_name "${_entry}")
    set(_png_path "${APPICONSET}/${_png_name}")
    file(SIZE "${_png_path}" _sz)
    math(EXPR _chunk_len "${_sz} + 8")
    math(EXPR _icns_body_bytes "${_icns_body_bytes} + ${_chunk_len}")
    _be32_hex(${_chunk_len} _len_hex)
    file(READ "${_png_path}" _png_hex HEX)
    string(APPEND _icns_body_hex "${_ostype_hex}${_len_hex}${_png_hex}")
endforeach()

math(EXPR _icns_total "${_icns_body_bytes} + 8")
_be32_hex(${_icns_total} _total_hex)
set(_tmp_dir "${APP_BUNDLE}/../.flagon-assemble-tmp")
file(MAKE_DIRECTORY "${_tmp_dir}")
file(WRITE "${_tmp_dir}/AppIcon.hex" "69636e73${_total_hex}${_icns_body_hex}")
execute_process(
    COMMAND /usr/bin/xxd -r -p "${_tmp_dir}/AppIcon.hex" "${RES_DIR}/AppIcon.icns"
    RESULT_VARIABLE _rc
)
if(NOT _rc EQUAL 0)
    message(FATAL_ERROR "Failed to pack AppIcon.icns (xxd exit ${_rc})")
endif()

# 3. Runtime font & Metal shader source (compiled at runtime via MTLDevice.makeLibrary(source:))
file(COPY_FILE "${FLAGON_RES}/Assets.xcassets/FlagonSeal.dataset/FlagonSeal.ttf" "${RES_DIR}/FlagonSeal.ttf")
file(COPY_FILE "${REPO_ROOT}/Flagon/Views/Cards/WinePourShader.metal" "${RES_DIR}/WinePourShader.metal")

# 4. Compile Localizable.xcstrings JSON -> binary plist <lang>.lproj/Localizable.strings
file(READ "${FLAGON_RES}/Localizable.xcstrings" _xc_json)
string(JSON _str_count LENGTH "${_xc_json}" strings)
set(_langs "")
math(EXPR _str_last "${_str_count} - 1")
foreach(_i RANGE 0 ${_str_last})
    string(JSON _key MEMBER "${_xc_json}" strings ${_i})
    string(JSON _loc_len ERROR_VARIABLE _loc_err LENGTH "${_xc_json}" strings "${_key}" localizations)
    if(_loc_err OR _loc_len EQUAL 0)
        continue()
    endif()
    math(EXPR _loc_last "${_loc_len} - 1")
    foreach(_j RANGE 0 ${_loc_last})
        string(JSON _lang MEMBER "${_xc_json}" strings "${_key}" localizations ${_j})
        string(JSON _val_raw ERROR_VARIABLE _val_err GET_RAW "${_xc_json}" strings "${_key}" localizations "${_lang}" stringUnit value)
        if(_val_err)
            continue()
        endif()
        if(NOT DEFINED "_lang_json_${_lang}")
            set("_lang_json_${_lang}" "{}")
            list(APPEND _langs "${_lang}")
        endif()
        string(JSON "_lang_json_${_lang}" SET "${_lang_json_${_lang}}" "${_key}" "${_val_raw}")
    endforeach()
endforeach()

foreach(_lang IN LISTS _langs)
    file(MAKE_DIRECTORY "${RES_DIR}/${_lang}.lproj")
    set(_json_file "${_tmp_dir}/${_lang}.json")
    file(WRITE "${_json_file}" "${_lang_json_${_lang}}")
    execute_process(
        COMMAND /usr/bin/plutil -convert binary1 -o "${RES_DIR}/${_lang}.lproj/Localizable.strings" "${_json_file}"
        RESULT_VARIABLE _rc
    )
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR "plutil failed for ${_lang}.lproj/Localizable.strings (exit ${_rc})")
    endif()
endforeach()

# 5. Info.plist + build stamps (SHA, UTC date, Proton Wine patch digest)
set(PLIST "${CONTENTS}/Info.plist")
file(COPY_FILE "${INFO_PLIST_SRC}" "${PLIST}")

execute_process(
    COMMAND git -C "${REPO_ROOT}" rev-parse --short HEAD
    OUTPUT_VARIABLE _sha
    OUTPUT_STRIP_TRAILING_WHITESPACE
    RESULT_VARIABLE _git_rc
)
if(NOT _git_rc EQUAL 0 OR "${_sha}" STREQUAL "")
    set(_sha "unknown")
else()
    execute_process(
        COMMAND git -C "${REPO_ROOT}" diff --quiet HEAD --ignore-submodules=dirty
        RESULT_VARIABLE _dirty_rc
    )
    if(NOT _dirty_rc EQUAL 0)
        set(_sha "${_sha}-dirty")
    endif()
endif()

string(TIMESTAMP _stamp "%Y-%m-%dT%H:%M:%SZ" UTC)

file(GLOB _patches "${REPO_ROOT}/patches/proton-wine/*.patch")
list(SORT _patches)
set(_patch_concat "${_tmp_dir}/patches.cat")
file(WRITE "${_patch_concat}" "")
foreach(_p IN LISTS _patches)
    file(READ "${_p}" _p_hex HEX)
    file(APPEND "${_tmp_dir}/patches.hex" "${_p_hex}")
endforeach()
set(_digest "")
if(EXISTS "${_tmp_dir}/patches.hex")
    execute_process(COMMAND /usr/bin/xxd -r -p "${_tmp_dir}/patches.hex" "${_patch_concat}" RESULT_VARIABLE _rc)
    if(_rc EQUAL 0)
        file(SHA256 "${_patch_concat}" _full_sha)
        string(SUBSTRING "${_full_sha}" 0 16 _digest)
    endif()
endif()

function(_set_plist_str key val)
    execute_process(
        COMMAND /usr/libexec/PlistBuddy -c "Add :${key} string ${val}" "${PLIST}"
        RESULT_VARIABLE _add_rc
        OUTPUT_QUIET ERROR_QUIET
    )
    if(NOT _add_rc EQUAL 0)
        execute_process(
            COMMAND /usr/libexec/PlistBuddy -c "Set :${key} ${val}" "${PLIST}"
            RESULT_VARIABLE _set_rc
        )
        if(NOT _set_rc EQUAL 0)
            message(FATAL_ERROR "Failed to set Info.plist key ${key}")
        endif()
    endif()
endfunction()

_set_plist_str(FlagonBuildSHA "${_sha}")
_set_plist_str(FlagonBuildDate "${_stamp}")
_set_plist_str(FlagonWinePatchDigest "${_digest}")

file(REMOVE_RECURSE "${_tmp_dir}")

# 6. Ad-hoc sign with entitlements
execute_process(
    COMMAND /usr/bin/codesign --force --sign -
            --entitlements "${FLAGON_RES}/Flagon.entitlements"
            "${APP_BUNDLE}"
    RESULT_VARIABLE _cs_rc
)
if(NOT _cs_rc EQUAL 0)
    message(FATAL_ERROR "codesign failed for ${APP_BUNDLE} (exit ${_cs_rc})")
endif()
