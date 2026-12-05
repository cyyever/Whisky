# Shared helpers for Flagon's pure-CMake (`cmake -P`) build scripts.
# Replaces duplicated shell boilerplate (fetch, unpack, write_if_changed,
# mark_wine_builtin, check_submodule_pin, prewarm_rosetta_aot, cross-file gen).

cmake_minimum_required(VERSION 3.30)

set(FLAGON_IS_MACOS   FALSE)
set(FLAGON_IS_FREEBSD FALSE)
if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Darwin")
    set(FLAGON_IS_MACOS TRUE)
elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL "FreeBSD")
    set(FLAGON_IS_FREEBSD TRUE)
endif()

get_filename_component(REPO_ROOT "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
set(VENDOR_DIR     "${REPO_ROOT}/vendor")
set(BUILD_ROOT_DIR "${REPO_ROOT}/build")
set(DOWNLOADS_DIR  "${BUILD_ROOT_DIR}/downloads")
if(FLAGON_IS_MACOS)
    set(INSTALL_DIR "$ENV{HOME}/Library/Application Support/dev.cyyever.Flagon/Libraries")
else()
    set(INSTALL_DIR "$ENV{HOME}/.local/share/flagon/Libraries")
endif()
set(X86_DEPS       "${VENDOR_DIR}/x86-deps")
set(FFMPEG_DIR     "${VENDOR_DIR}/ffmpeg-x86")
set(LLVM_MINGW_DIR "${VENDOR_DIR}/llvm-mingw23")
set(LLVM_MINGW_BIN "${LLVM_MINGW_DIR}/bin")
set(CLANG23_BIN    "${BUILD_ROOT_DIR}/clang23-macos-bin")

set(MACOS_DEPLOYMENT_TARGET "27.0")
if(FLAGON_IS_MACOS)
    set(ENV{MACOSX_DEPLOYMENT_TARGET} "${MACOS_DEPLOYMENT_TARGET}")
endif()
set(X86_64_ARCH_FLAGS "-march=x86-64-v3 -mprefer-vector-width=128")
set(I386_ARCH_FLAGS   "-march=haswell -mprefer-vector-width=128 -mfpmath=sse")

if(DEFINED FLAGON_BUILD_JOBS AND NOT "${FLAGON_BUILD_JOBS}" STREQUAL "")
    set(BUILD_JOBS "${FLAGON_BUILD_JOBS}")
elseif(DEFINED ENV{WHISKY_BUILD_JOBS} AND NOT "$ENV{WHISKY_BUILD_JOBS}" STREQUAL "")
    set(BUILD_JOBS "$ENV{WHISKY_BUILD_JOBS}")
else()
    set(BUILD_JOBS "1")
endif()

# Unified CMake build-type profile propagated to CMake, Meson, Autotools, FFmpeg, LLVM, and Wine.
if(DEFINED FLAGON_BUILD_TYPE AND NOT "${FLAGON_BUILD_TYPE}" STREQUAL "")
    set(BUILD_TYPE "${FLAGON_BUILD_TYPE}")
elseif(DEFINED CMAKE_BUILD_TYPE AND NOT "${CMAKE_BUILD_TYPE}" STREQUAL "")
    set(BUILD_TYPE "${CMAKE_BUILD_TYPE}")
else()
    set(BUILD_TYPE "Release")
endif()

if(BUILD_TYPE STREQUAL "Release")
    set(CMAKE_SUB_BUILD_TYPE "Release")
    set(MESON_BUILDTYPE      "release")
    set(MESON_NDEBUG         "true")
    set(MESON_STRIP          "true")
    set(LLVM_ASSERTIONS      "OFF")
    set(AUTOTOOLS_OPT_FLAGS  "-O2 -DNDEBUG")
    set(WINE_UNIX_OPT_FLAGS  "-O2 -DNDEBUG")
    set(WINE_PE_OPT_FLAGS    "-O2 -DNDEBUG")
    set(FFMPEG_DEBUG_FLAGS   --disable-debug --enable-stripping)
    set(STRIP_ARTIFACTS      TRUE)
elseif(BUILD_TYPE STREQUAL "MinSizeRel")
    set(CMAKE_SUB_BUILD_TYPE "MinSizeRel")
    set(MESON_BUILDTYPE      "minsize")
    set(MESON_NDEBUG         "true")
    set(MESON_STRIP          "true")
    set(LLVM_ASSERTIONS      "OFF")
    set(AUTOTOOLS_OPT_FLAGS  "-Os -DNDEBUG")
    set(WINE_UNIX_OPT_FLAGS  "-Os -DNDEBUG")
    set(WINE_PE_OPT_FLAGS    "-Os -DNDEBUG")
    set(FFMPEG_DEBUG_FLAGS   --disable-debug --enable-small --enable-stripping)
    set(STRIP_ARTIFACTS      TRUE)
elseif(BUILD_TYPE STREQUAL "RelWithDebInfo")
    set(CMAKE_SUB_BUILD_TYPE "RelWithDebInfo")
    set(MESON_BUILDTYPE      "debugoptimized")
    set(MESON_NDEBUG         "true")
    set(MESON_STRIP          "false")
    set(LLVM_ASSERTIONS      "OFF")
    set(AUTOTOOLS_OPT_FLAGS  "-O2 -g -DNDEBUG")
    set(WINE_UNIX_OPT_FLAGS  "-O2 -g -DNDEBUG")
    set(WINE_PE_OPT_FLAGS    "-O2 -g -DNDEBUG")
    set(FFMPEG_DEBUG_FLAGS   --enable-debug=2 --disable-stripping)
    set(STRIP_ARTIFACTS      FALSE)
elseif(BUILD_TYPE STREQUAL "Debug")
    set(CMAKE_SUB_BUILD_TYPE "Debug")
    set(MESON_BUILDTYPE      "debug")
    set(MESON_NDEBUG         "false")
    set(MESON_STRIP          "false")
    set(LLVM_ASSERTIONS      "ON")
    set(AUTOTOOLS_OPT_FLAGS  "-O0 -g")
    set(WINE_UNIX_OPT_FLAGS  "-O0 -g")
    set(WINE_PE_OPT_FLAGS    "-O0 -g")
    set(FFMPEG_DEBUG_FLAGS   --enable-debug=3 --disable-stripping)
    set(STRIP_ARTIFACTS      FALSE)
else()
    message(FATAL_ERROR "Unsupported FLAGON_BUILD_TYPE='${BUILD_TYPE}'. Expected Release, RelWithDebInfo, MinSizeRel, or Debug.")
endif()

if(DEFINED ENV{WHISKY_CCACHE} AND "$ENV{WHISKY_CCACHE}" STREQUAL "0")
    set(USE_CCACHE FALSE)
    set(ENV{CCACHE_DISABLE} "1")
else()
    find_program(_ccache_exe NAMES ccache PATHS /opt/homebrew/bin /usr/bin)
    if(_ccache_exe AND NOT "$ENV{CCACHE_DISABLE}" STREQUAL "1")
        set(USE_CCACHE TRUE)
    else()
        set(USE_CCACHE FALSE)
    endif()
endif()

if(IS_DIRECTORY "/Library/Developer/CommandLineTools")
    set(ENV{DEVELOPER_DIR} "/Library/Developer/CommandLineTools")
endif()

if(FLAGON_IS_MACOS)
    find_program(_flagon_brew_exe NAMES brew PATHS /opt/homebrew/bin /usr/local/bin)
    if(_flagon_brew_exe)
        execute_process(
            COMMAND "${_flagon_brew_exe}" --prefix
            OUTPUT_VARIABLE BREW_PREFIX
            OUTPUT_STRIP_TRAILING_WHITESPACE
        )
    elseif(IS_DIRECTORY "/opt/homebrew")
        set(BREW_PREFIX "/opt/homebrew")
    else()
        set(BREW_PREFIX "/usr/local")
    endif()
else()
    set(BREW_PREFIX "/usr/local")
endif()

function(flagon_run)
    cmake_parse_arguments(PARSE_ARGV 0 ARG "" "WORKING_DIRECTORY;ERROR_MSG" "COMMAND")
    set(_opts "")
    if(ARG_WORKING_DIRECTORY)
        list(APPEND _opts WORKING_DIRECTORY "${ARG_WORKING_DIRECTORY}")
    endif()
    execute_process(COMMAND ${ARG_COMMAND} ${_opts} RESULT_VARIABLE _rc)
    if(NOT _rc EQUAL 0)
        if(ARG_ERROR_MSG)
            message(FATAL_ERROR "${ARG_ERROR_MSG} (exit ${_rc})")
        else()
            string(JOIN " " _cmd_str ${ARG_COMMAND})
            message(FATAL_ERROR "Command failed (exit ${_rc}): ${_cmd_str}")
        endif()
    endif()
endfunction()

function(flagon_write_if_changed path content)
    get_filename_component(_dir "${path}" DIRECTORY)
    file(MAKE_DIRECTORY "${_dir}")
    set(_existing "")
    if(EXISTS "${path}")
        file(READ "${path}" _existing)
    endif()
    if(NOT _existing STREQUAL content)
        file(WRITE "${path}" "${content}")
    endif()
endfunction()

function(flagon_require_clang23_wrappers)
    if(NOT EXISTS "${CLANG23_BIN}/clang23-macos-x86_64" OR NOT EXISTS "${CLANG23_BIN}/clangxx23-macos-x86_64")
        message(FATAL_ERROR "Clang 23 wrappers missing at ${CLANG23_BIN}; run 'cmake --preset default' first.")
    endif()
endfunction()

function(flagon_require_llvm_mingw)
    if(NOT EXISTS "${LLVM_MINGW_DIR}/.built" OR NOT EXISTS "${LLVM_MINGW_BIN}/x86_64-w64-mingw32-clang")
        message(FATAL_ERROR "Pure LLVM 23 PE toolchain missing at ${LLVM_MINGW_DIR}; run 'cmake --build build/cmake --target llvm-mingw'.")
    endif()
endfunction()

function(flagon_check_submodule_pin rel_path label)
    execute_process(
        COMMAND git -C "${REPO_ROOT}" ls-tree HEAD "${rel_path}"
        OUTPUT_VARIABLE _ls_out
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    string(REGEX MATCH "[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]+" _expected "${_ls_out}")
    if("${_expected}" STREQUAL "")
        message(FATAL_ERROR "${label} is not a submodule gitlink of this checkout (${rel_path}).")
    endif()
    if(NOT EXISTS "${REPO_ROOT}/${rel_path}/.git")
        message(FATAL_ERROR "${label} source is missing at ${rel_path}; run 'cmake --build build/cmake --target submodule'.")
    endif()
    execute_process(
        COMMAND git -C "${REPO_ROOT}/${rel_path}" rev-parse HEAD
        OUTPUT_VARIABLE _actual
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    if(NOT "${_actual}" STREQUAL "${_expected}")
        message(FATAL_ERROR "${label} is checked out at ${_actual}, but this tree pins ${_expected}.")
    endif()
    execute_process(
        COMMAND git -C "${REPO_ROOT}/${rel_path}" submodule status --recursive
        OUTPUT_VARIABLE _sub_status
        ERROR_QUIET
    )
    string(REGEX MATCH "(^|\n)\\+[^\n]+" _drifted "${_sub_status}")
    if(NOT "${_drifted}" STREQUAL "")
        message(FATAL_ERROR "${label} has nested submodules checked out off their pins:\n${_drifted}")
    endif()
endfunction()

function(flagon_download_verified filename sha256)
    file(MAKE_DIRECTORY "${DOWNLOADS_DIR}")
    set(_dst "${DOWNLOADS_DIR}/${filename}")
    if(EXISTS "${_dst}")
        file(SHA256 "${_dst}" _cur)
        if("${_cur}" STREQUAL "${sha256}")
            return()
        endif()
        file(REMOVE "${_dst}")
    endif()
    foreach(_url IN LISTS ARGN)
        foreach(_try RANGE 1 3)
            message(STATUS "Downloading ${filename} from ${_url} (try ${_try})")
            file(DOWNLOAD "${_url}" "${_dst}"
                EXPECTED_HASH "SHA256=${sha256}"
                STATUS _dl_status
                TLS_VERIFY ON
            )
            list(GET _dl_status 0 _dl_code)
            if(_dl_code EQUAL 0)
                return()
            endif()
            file(REMOVE "${_dst}")
        endforeach()
    endforeach()
    message(FATAL_ERROR "Failed to download ${filename} (sha256=${sha256})")
endfunction()

function(flagon_unpack_strip filename dest_dir)
    set(_src "${DOWNLOADS_DIR}/${filename}")
    file(REMOVE_RECURSE "${dest_dir}")
    set(_tmp "${dest_dir}.extract-tmp")
    file(REMOVE_RECURSE "${_tmp}")
    file(MAKE_DIRECTORY "${_tmp}")
    file(ARCHIVE_EXTRACT INPUT "${_src}" DESTINATION "${_tmp}")
    file(GLOB _entries LIST_DIRECTORIES TRUE "${_tmp}/*")
    list(LENGTH _entries _n)
    if(_n EQUAL 1 AND IS_DIRECTORY "${_entries}")
        file(RENAME "${_entries}" "${dest_dir}")
        file(REMOVE_RECURSE "${_tmp}")
    else()
        file(RENAME "${_tmp}" "${dest_dir}")
    endif()
endfunction()

function(flagon_write_mingw_cross_file out_path prefix cpu_family cpu)
    set(_content "[binaries]
c = '${LLVM_MINGW_BIN}/${prefix}-clang'
cpp = '${LLVM_MINGW_BIN}/${prefix}-clang++'
ar = '${LLVM_MINGW_BIN}/${prefix}-ar'
strip = '${LLVM_MINGW_BIN}/${prefix}-strip'
windres = '${LLVM_MINGW_BIN}/${prefix}-windres'

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'windows'
cpu_family = '${cpu_family}'
cpu = '${cpu}'
endian = 'little'
")
    flagon_write_if_changed("${out_path}" "${_content}")
endfunction()

# Stamp "Wine builtin DLL\0" at DOS stub offset 64 (zero Python).
function(flagon_mark_wine_builtin pe_file)
    file(READ "${pe_file}" _lfanew_hex OFFSET 60 LIMIT 4 HEX)
    string(SUBSTRING "${_lfanew_hex}" 0 2 _b0)
    string(SUBSTRING "${_lfanew_hex}" 2 2 _b1)
    string(SUBSTRING "${_lfanew_hex}" 4 2 _b2)
    string(SUBSTRING "${_lfanew_hex}" 6 2 _b3)
    math(EXPR _lfanew "0x${_b3}${_b2}${_b1}${_b0}")
    if(_lfanew LESS 81)
        message(FATAL_ERROR "${pe_file}: e_lfanew (${_lfanew}) < 81")
    endif()
    set(_sig_tmp "${BUILD_ROOT_DIR}/.wine-builtin-sig.bin")
    # "Wine builtin DLL\0" (17 bytes)
    flagon_run(
        COMMAND /bin/sh -c "printf 'Wine builtin DLL\\0' | /bin/dd of=\"$1\" bs=1 seek=64 conv=notrunc 2>/dev/null" _ "${pe_file}"
        ERROR_MSG "Failed to stamp Wine builtin signature on ${pe_file}"
    )
endfunction()

function(flagon_prewarm_rosetta_aot)
    if(NOT CMAKE_HOST_SYSTEM_PROCESSOR STREQUAL "arm64")
        return()
    endif()
    set(_existing "")
    foreach(_f IN LISTS ARGN)
        if(EXISTS "${_f}")
            list(APPEND _existing "${_f}")
        endif()
    endforeach()
    list(LENGTH _existing _count)
    if(_count EQUAL 0)
        return()
    endif()
    set(_tmp "${BUILD_ROOT_DIR}/.rosetta-warm")
    file(MAKE_DIRECTORY "${_tmp}")
    file(WRITE "${_tmp}/warm.c" "#include <dlfcn.h>\nint main(int argc, char **argv) {\n  for (int i = 1; i < argc; ++i) { void *h = dlopen(argv[i], RTLD_LAZY); if (h) dlclose(h); }\n  return 0;\n}\n")
    execute_process(
        COMMAND "${CLANG23_BIN}/clang23-macos-x86_64" -std=gnu23 -O2 "${_tmp}/warm.c" -o "${_tmp}/warm"
        RESULT_VARIABLE _cc_rc
        OUTPUT_QUIET ERROR_QUIET
    )
    if(_cc_rc EQUAL 0)
        message(STATUS "Pre-warming Rosetta AOT cache (${_count} module(s))")
        execute_process(
            COMMAND "${CMAKE_COMMAND}" -E env "DYLD_FALLBACK_LIBRARY_PATH=${INSTALL_DIR}/Wine/lib"
                    /usr/bin/arch -x86_64 "${_tmp}/warm" ${_existing}
            OUTPUT_QUIET ERROR_QUIET
        )
    endif()
    file(REMOVE_RECURSE "${_tmp}")
endfunction()

function(flagon_clear_cross_env)
    foreach(_v LD_LIBRARY_PATH LIBRARY_PATH DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH
               CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH OBJC_INCLUDE_PATH
               PKG_CONFIG_PATH LDFLAGS CPPFLAGS CFLAGS CXXFLAGS OBJCFLAGS)
        unset(ENV{${_v}})
    endforeach()
endfunction()

function(flagon_require_tools)
    foreach(_tool IN LISTS ARGN)
        unset(_found_tool CACHE)
        find_program(_found_tool NAMES "${_tool}" NO_CACHE)
        if(NOT _found_tool)
            message(FATAL_ERROR "${_tool} not found on PATH ($ENV{PATH})")
        endif()
    endforeach()
endfunction()

# Fail fast when the active DEVELOPER_DIR / CLT SDK cannot link with Clang 23.
function(flagon_link_probe)
    if(NOT FLAGON_IS_MACOS)
        return()
    endif()
    flagon_require_clang23_wrappers()
    set(_cc "${CLANG23_BIN}/clang23-macos-x86_64")
    set(_tmp "${BUILD_ROOT_DIR}/.link-probe")
    file(REMOVE_RECURSE "${_tmp}")
    file(MAKE_DIRECTORY "${_tmp}")
    file(WRITE "${_tmp}/probe.c" "int main(void){return 0;}\n")
    execute_process(
        COMMAND "${_cc}" -x c "${_tmp}/probe.c" -o "${_tmp}/probe"
        RESULT_VARIABLE _rc
        ERROR_VARIABLE _err
        OUTPUT_QUIET
    )
    file(REMOVE_RECURSE "${_tmp}")
    if(NOT _rc EQUAL 0)
        message(FATAL_ERROR
            "Homebrew Clang 23 (${_cc}) cannot link against the installed SDK ($ENV{DEVELOPER_DIR}).\n"
            "The compiler said:\n${_err}\n"
            "If this is tapi \"malformed file\"/\"unknown architecture\" on a TBD, update CommandLineTools/Xcode to match."
        )
    endif()
endfunction()

# Append Libs.private into Libs for static-only archives so consumers calling
# `pkg-config --libs` without `--static` (such as Wine's configure) receive
# the required system libraries and Apple frameworks.
function(flagon_fold_pc_private pc_file)
    if(NOT EXISTS "${pc_file}")
        return()
    endif()
    file(READ "${pc_file}" _content)
    if(NOT _content MATCHES "(^|\n)Libs\\.private:[ \t]*([^\r\n]+)")
        return()
    endif()
    string(STRIP "${CMAKE_MATCH_2}" _priv)
    if("${_priv}" STREQUAL "")
        return()
    endif()
    string(REPLACE "\\" "\\\\" _priv_esc "${_priv}")
    string(REGEX REPLACE "(^|\n)(Libs:[^\r\n]*)" "\\1\\2 ${_priv_esc}" _content "${_content}")
    string(REGEX REPLACE "(^|\n)Libs\\.private:[^\r\n]*" "\\1Libs.private:" _content "${_content}")
    file(WRITE "${pc_file}" "${_content}")
endfunction()

# Check whether a Mach-O binary references our bundled x86-deps build prefix.
function(flagon_has_bundled_ref macho_file out_var)
    if(NOT FLAGON_IS_MACOS OR NOT EXISTS "${macho_file}")
        set(${out_var} FALSE PARENT_SCOPE)
        return()
    endif()
    execute_process(
        COMMAND /usr/bin/otool -l "${macho_file}"
        OUTPUT_VARIABLE _otool_out
        ERROR_QUIET
    )
    string(FIND "${_otool_out}" "${X86_DEPS}/" _pos)
    if(NOT _pos EQUAL -1)
        set(${out_var} TRUE PARENT_SCOPE)
    else()
        set(${out_var} FALSE PARENT_SCOPE)
    endif()
endfunction()

# Relocate a Mach-O binary's LC_ID_DYLIB, LC_LOAD_DYLIB, and LC_RPATH entries
# pointing into vendor/x86-deps/ to @rpath/<leaf> (and strip build-tree rpaths).
function(flagon_relocate_to_rpath macho_file)
    if(NOT FLAGON_IS_MACOS OR NOT EXISTS "${macho_file}")
        return()
    endif()
    set(_prefix "${X86_DEPS}/")
    string(LENGTH "${_prefix}" _plen)

    # 1. LC_ID_DYLIB
    execute_process(
        COMMAND /usr/bin/otool -D "${macho_file}"
        OUTPUT_VARIABLE _id_out
        ERROR_QUIET
    )
    string(REPLACE ";" "__FLAGON_SEMI__" _id_safe "${_id_out}")
    string(REPLACE "\n" ";" _id_lines "${_id_safe}")
    list(LENGTH _id_lines _id_n)
    if(_id_n GREATER 1)
        list(GET _id_lines 1 _id_line)
        string(REPLACE "__FLAGON_SEMI__" ";" _id_line "${_id_line}")
        string(STRIP "${_id_line}" _id_line)
        string(LENGTH "${_id_line}" _ilen)
        if(_ilen GREATER_EQUAL _plen)
            string(SUBSTRING "${_id_line}" 0 ${_plen} _id_head)
            if("${_id_head}" STREQUAL "${_prefix}")
                get_filename_component(_leaf "${_id_line}" NAME)
                execute_process(
                    COMMAND /usr/bin/install_name_tool -id "@rpath/${_leaf}" "${macho_file}"
                    OUTPUT_QUIET ERROR_QUIET
                )
            endif()
        endif()
    endif()

    # 2. LC_LOAD_DYLIB
    execute_process(
        COMMAND /usr/bin/otool -L "${macho_file}"
        OUTPUT_VARIABLE _deps_out
        ERROR_QUIET
    )
    string(REPLACE ";" "__FLAGON_SEMI__" _deps_safe "${_deps_out}")
    string(REPLACE "\n" ";" _deps_lines "${_deps_safe}")
    list(LENGTH _deps_lines _deps_n)
    if(_deps_n GREATER 1)
        list(SUBLIST _deps_lines 1 -1 _deps_tail)
        foreach(_line IN LISTS _deps_tail)
            string(REPLACE "__FLAGON_SEMI__" ";" _line "${_line}")
            if(_line MATCHES "^\t(.*) \\(compatibility")
                set(_dep "${CMAKE_MATCH_1}")
                string(LENGTH "${_dep}" _dlen)
                if(_dlen GREATER_EQUAL _plen)
                    string(SUBSTRING "${_dep}" 0 ${_plen} _dep_head)
                    if("${_dep_head}" STREQUAL "${_prefix}")
                        get_filename_component(_leaf "${_dep}" NAME)
                        execute_process(
                            COMMAND /usr/bin/install_name_tool -change "${_dep}" "@rpath/${_leaf}" "${macho_file}"
                            OUTPUT_QUIET ERROR_QUIET
                        )
                    endif()
                endif()
            endif()
        endforeach()
    endif()

    # 3. LC_RPATH
    execute_process(
        COMMAND /usr/bin/otool -l "${macho_file}"
        OUTPUT_VARIABLE _lc_out
        ERROR_QUIET
    )
    string(REPLACE ";" "__FLAGON_SEMI__" _lc_safe "${_lc_out}")
    string(REPLACE "\n" ";" _lc_lines "${_lc_safe}")
    foreach(_line IN LISTS _lc_lines)
        string(REPLACE "__FLAGON_SEMI__" ";" _line "${_line}")
        if(_line MATCHES "^ *path (.*) \\(offset")
            set(_rp "${CMAKE_MATCH_1}")
            string(LENGTH "${_rp}" _rlen)
            if(_rlen GREATER_EQUAL _plen)
                string(SUBSTRING "${_rp}" 0 ${_plen} _rp_head)
                if("${_rp_head}" STREQUAL "${_prefix}")
                    execute_process(
                        COMMAND /usr/bin/install_name_tool -delete_rpath "${_rp}" "${macho_file}"
                        OUTPUT_QUIET ERROR_QUIET
                    )
                endif()
            endif()
        endif()
    endforeach()
endfunction()

# Construct clean PATH for x86_64 Wine configure + make.
function(flagon_wine_clean_path out_var)
    flagon_require_llvm_mingw()
    if(FLAGON_IS_MACOS)
        set(_clt_bin "")
        if(IS_DIRECTORY "/Library/Developer/CommandLineTools/usr/bin")
            set(_clt_bin "/Library/Developer/CommandLineTools/usr/bin:")
        endif()
        set(${out_var} "${LLVM_MINGW_BIN}:${BREW_PREFIX}/opt/bison/bin:${BREW_PREFIX}/bin:${_clt_bin}/usr/bin:/bin:/usr/sbin:/sbin" PARENT_SCOPE)
    else()
        set(${out_var} "${LLVM_MINGW_BIN}:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" PARENT_SCOPE)
    endif()
endfunction()

# Idempotently apply patch_dir/*.patch to a git worktree (e.g., vendor/mesa).
function(flagon_apply_patches src_dir patch_dir label)
    if(NOT IS_DIRECTORY "${patch_dir}")
        return()
    endif()
    set(_reset FALSE)
    if(ARGC GREATER 3 AND NOT "${ARGV3}" STREQUAL "")
        set(_reset TRUE)
    endif()

    execute_process(
        COMMAND git -C "${src_dir}" rev-parse --abbrev-ref HEAD
        OUTPUT_VARIABLE _branch
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET
    )
    if("${_branch}" STREQUAL "whisky/patches")
        execute_process(
            COMMAND git -C "${src_dir}" rev-list --count "whisky/base..HEAD"
            OUTPUT_VARIABLE _ncommits
            OUTPUT_STRIP_TRAILING_WHITESPACE
            ERROR_QUIET
        )
        if("${_ncommits}" STREQUAL "")
            set(_ncommits "?")
        endif()
        get_filename_component(_pbase "${patch_dir}" NAME)
        message(STATUS "${label}: branch-maintained (whisky/patches, ${_ncommits} commits); not applying ${_pbase}/")
        return()
    endif()

    if(_reset)
        flagon_run(COMMAND git -C "${src_dir}" checkout -- .)
        flagon_run(COMMAND git -C "${src_dir}" clean -fdq -e build/)
    endif()

    file(GLOB _patches LIST_DIRECTORIES FALSE "${patch_dir}/*.patch")
    list(SORT _patches)
    foreach(_patch IN LISTS _patches)
        get_filename_component(_pname "${_patch}" NAME)
        execute_process(
            COMMAND git -C "${src_dir}" apply --reverse --check "${_patch}"
            RESULT_VARIABLE _rev_rc
            OUTPUT_QUIET ERROR_QUIET
        )
        if(_rev_rc EQUAL 0)
            message(STATUS "${label} patch already applied: ${_pname}")
        else()
            execute_process(
                COMMAND git -C "${src_dir}" apply --check "${_patch}"
                RESULT_VARIABLE _chk_rc
                OUTPUT_QUIET ERROR_QUIET
            )
            if(_chk_rc EQUAL 0)
                message(STATUS "Applying ${label} patch: ${_pname}")
                flagon_run(COMMAND git -C "${src_dir}" apply "${_patch}")
            else()
                message(FATAL_ERROR "Cannot apply ${_pname} (conflict or partial apply)")
            endif()
        endif()
    endforeach()
endfunction()
