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

function(flagon_run)
    cmake_parse_arguments(ARG "" "WORKING_DIRECTORY;ERROR_MSG" "COMMAND" ${ARGN})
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
        message(STATUS "Downloading ${filename} from ${_url}")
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
