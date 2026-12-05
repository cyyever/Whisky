# Build a 100% pure LLVM 23 Windows PE cross-toolchain into vendor/llvm-mingw23/
# (zero MinGW GCC / libstdc++ / libgcc dependencies):
#   - Host compiler & binutils: Homebrew LLVM 23
#   - Standalone lld 23: built from vendor/llvm23-source
#   - UCRT headers & Win32/CRT import libs: staged from Homebrew mingw-w64 (GCC runtimes stripped)
#   - compiler-rt builtins + static libunwind + libcxxabi + libc++ (Win32 threads, UCRT)
# Replaces scripts/build-llvm-mingw.sh.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")

if(FLAGON_IS_MACOS)
    set(ENV{PATH} "${BREW_PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin")
    set(_llvm_bin       "${BREW_PREFIX}/opt/llvm/bin")
    set(_llvm_cmake_dir "${BREW_PREFIX}/opt/llvm/lib/cmake/llvm")
    set(_mingw_root     "${BREW_PREFIX}/opt/mingw-w64")
else()
    find_program(_clang_exe NAMES clang23 clang REQUIRED)
    get_filename_component(_llvm_bin "${_clang_exe}" DIRECTORY)
    set(_llvm_cmake_dir "${BREW_PREFIX}/llvm23/lib/cmake/llvm")
    set(_mingw_root     "${BREW_PREFIX}/mingw-w64")
endif()

flagon_require_tools(cmake ninja)

if(NOT EXISTS "${_llvm_bin}/clang")
    message(FATAL_ERROR "LLVM clang not found at ${_llvm_bin}/clang (brew install llvm).")
endif()
if(NOT IS_DIRECTORY "${_llvm_cmake_dir}")
    message(FATAL_ERROR "LLVM CMake config not found at ${_llvm_cmake_dir} (brew install llvm).")
endif()
if(NOT IS_DIRECTORY "${_mingw_root}/toolchain-x86_64/x86_64-w64-mingw32" OR
   NOT IS_DIRECTORY "${_mingw_root}/toolchain-i686/i686-w64-mingw32")
    message(FATAL_ERROR "mingw-w64 UCRT headers/import libs not found under ${_mingw_root} (brew install mingw-w64).")
endif()

set(LLVM_VERSION "23.1.7")
set(LLVM_SHA256  "dad1251bcc0b96000c6dc68097b571b7de9794cb77c30c0adbd35d297de6923c")
set(_llvm_file   "llvm-project-${LLVM_VERSION}.src.tar.xz")
set(_llvm_url    "https://github.com/llvm/llvm-project/releases/download/llvmorg-${LLVM_VERSION}/${_llvm_file}")
set(_llvm_source "${VENDOR_DIR}/llvm23-source/llvm-project-${LLVM_VERSION}.src")

if(NOT EXISTS "${_llvm_source}/runtimes/CMakeLists.txt")
    flagon_download_verified("${_llvm_file}" "${LLVM_SHA256}" "${_llvm_url}")
    file(MAKE_DIRECTORY "${VENDOR_DIR}/llvm23-source")
    message(STATUS "Extracting ${_llvm_file}")
    file(ARCHIVE_EXTRACT INPUT "${DOWNLOADS_DIR}/${_llvm_file}" DESTINATION "${VENDOR_DIR}/llvm23-source")
endif()

set(_prefix     "${LLVM_MINGW_DIR}")
set(_build_root "${BUILD_ROOT_DIR}/llvm-mingw23-build")
set(_stamp      "${_prefix}/.built")

set(_osx_cmake_args "")
if(FLAGON_IS_MACOS)
    if(DEFINED ENV{SDKROOT} AND IS_DIRECTORY "$ENV{SDKROOT}/usr/include")
        set(_macos_sdk "$ENV{SDKROOT}")
    elseif(IS_DIRECTORY "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include")
        get_filename_component(_macos_sdk "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk" REALPATH)
    else()
        execute_process(
            COMMAND /usr/bin/xcrun --show-sdk-path
            OUTPUT_VARIABLE _macos_sdk
            OUTPUT_STRIP_TRAILING_WHITESPACE
        )
    endif()
    set(_osx_cmake_args
        "-DCMAKE_OSX_SYSROOT=${_macos_sdk}"
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=${MACOS_DEPLOYMENT_TARGET}"
    )
endif()

execute_process(
    COMMAND "${_llvm_bin}/clang" -print-resource-dir
    OUTPUT_VARIABLE _clang_res_dir
    OUTPUT_STRIP_TRAILING_WHITESPACE
    RESULT_VARIABLE _res_rc
)
if(NOT _res_rc EQUAL 0 OR "${_clang_res_dir}" STREQUAL "")
    message(FATAL_ERROR "Failed to query clang resource dir from ${_llvm_bin}/clang")
endif()
get_filename_component(_clang_major "${_clang_res_dir}" NAME)
set(_res_out "${_prefix}/lib/clang/${_clang_major}")

# Clean build root & prefix on rebuild so no stale GCC/old-version artifacts survive.
file(REMOVE_RECURSE "${_build_root}" "${_prefix}")
file(MAKE_DIRECTORY "${_build_root}" "${_prefix}/bin" "${_res_out}/lib")
file(CREATE_LINK "${_clang_res_dir}/include" "${_res_out}/include" SYMBOLIC)
if(IS_DIRECTORY "${_clang_res_dir}/share")
    file(CREATE_LINK "${_clang_res_dir}/share" "${_res_out}/share" SYMBOLIC)
endif()

set(ENV{CCACHE_DISABLE} "1")

# ---------------------------------------------------------------------------
# Stage 1: Standalone native lld 23 linked against Homebrew LLVM 23
# ---------------------------------------------------------------------------
message(STATUS "=== [1/4] Building standalone lld 23 ===")
flagon_run(
    COMMAND "${CMAKE_COMMAND}"
        -S "${_llvm_source}/lld"
        -B "${_build_root}/lld"
        -G Ninja
        -DCMAKE_BUILD_TYPE=Release
        "-DCMAKE_C_COMPILER=${_llvm_bin}/clang"
        "-DCMAKE_CXX_COMPILER=${_llvm_bin}/clang++"
        ${_osx_cmake_args}
        "-DLLVM_DIR=${_llvm_cmake_dir}"
        -DLLD_BUILT_STANDALONE=ON
        -DLLVM_INCLUDE_TESTS=OFF
)
flagon_run(COMMAND ninja -C "${_build_root}/lld" -j "${BUILD_JOBS}" lld)
file(COPY_FILE "${_build_root}/lld/bin/lld" "${_prefix}/bin/lld")
file(CHMOD "${_prefix}/bin/lld"
    PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE
                GROUP_READ GROUP_EXECUTE
                WORLD_READ WORLD_EXECUTE
)
foreach(_link_name ld.lld lld-link ld64.lld wasm-ld)
    file(CREATE_LINK "lld" "${_prefix}/bin/${_link_name}" SYMBOLIC)
endforeach()
flagon_run(COMMAND "${_prefix}/bin/ld.lld" --version)

# ---------------------------------------------------------------------------
# Stage 2: Clean UCRT mingw-w64 sysroots + LLVM binutils symlinks
# ---------------------------------------------------------------------------
message(STATUS "=== [2/4] Staging clean UCRT mingw-w64 sysroots (no GCC runtimes) ===")
foreach(_tool llvm-ar llvm-ranlib llvm-strip llvm-windres llvm-dlltool
              llvm-nm llvm-objcopy llvm-objdump llvm-readobj llvm-rc)
    if(NOT EXISTS "${_llvm_bin}/${_tool}")
        message(FATAL_ERROR "${_llvm_bin}/${_tool} not found.")
    endif()
    file(CREATE_LINK "${_llvm_bin}/${_tool}" "${_prefix}/bin/${_tool}" SYMBOLIC)
endforeach()

function(_stage_sysroot triple tc)
    set(_src "${_mingw_root}/${tc}/${triple}")
    set(_dst "${_prefix}/${triple}")
    file(MAKE_DIRECTORY "${_dst}/include" "${_dst}/lib")
    # Copy UCRT/Win32 headers cleanly (no GCC C++ headers).
    file(COPY "${_src}/include/" DESTINATION "${_dst}/include")
    # Copy CRT object files and Win32/UCRT import libraries, excluding all GCC runtimes.
    file(GLOB _lib_files "${_src}/lib/*.o" "${_src}/lib/*.a")
    foreach(_f IN LISTS _lib_files)
        get_filename_component(_base "${_f}" NAME)
        if(_base MATCHES "^(libgcc|libstdc\\+\\+|libsupc\\+\\+|libgomp|libatomic|libquadmath|libssp|libgfortran|libobjc|libmangle|libcc1)")
            continue()
        endif()
        if(IS_SYMLINK "${_f}")
            file(READ_SYMLINK "${_f}" _sym_tgt)
            file(CREATE_LINK "${_sym_tgt}" "${_dst}/lib/${_base}" SYMBOLIC)
        else()
            file(COPY_FILE "${_f}" "${_dst}/lib/${_base}")
        endif()
    endforeach()

    # Target-prefixed LLVM binutils & lld symlinks.
    file(CREATE_LINK "llvm-ar"      "${_prefix}/bin/${triple}-ar"      SYMBOLIC)
    file(CREATE_LINK "llvm-ranlib"  "${_prefix}/bin/${triple}-ranlib"  SYMBOLIC)
    file(CREATE_LINK "llvm-strip"   "${_prefix}/bin/${triple}-strip"   SYMBOLIC)
    file(CREATE_LINK "llvm-windres" "${_prefix}/bin/${triple}-windres" SYMBOLIC)
    file(CREATE_LINK "llvm-dlltool" "${_prefix}/bin/${triple}-dlltool" SYMBOLIC)
    file(CREATE_LINK "llvm-nm"      "${_prefix}/bin/${triple}-nm"      SYMBOLIC)
    file(CREATE_LINK "llvm-objcopy" "${_prefix}/bin/${triple}-objcopy" SYMBOLIC)
    file(CREATE_LINK "llvm-objdump" "${_prefix}/bin/${triple}-objdump" SYMBOLIC)
    file(CREATE_LINK "ld.lld"       "${_prefix}/bin/${triple}-ld"      SYMBOLIC)
endfunction()

_stage_sysroot("x86_64-w64-mingw32" "toolchain-x86_64")
_stage_sysroot("i686-w64-mingw32"   "toolchain-i686")

# Write target clang / clang++ wrappers (pure LLVM 23 runtime stack, honors WHISKY_CCACHE / CCACHE_DISABLE).
function(_write_pe_wrapper name bin triple mode)
    set(_dst "${_prefix}/bin/${name}")
    set(_extra_cxx "")
    if("${mode}" STREQUAL "cxx")
        set(_extra_cxx "--stdlib=libc++ -isystem \"${_prefix}/${triple}/include/c++/v1\"")
    endif()
    set(_script "#!/bin/sh
CCACHE_BIN=\"\"
if [ \"\${WHISKY_CCACHE:-1}\" != \"0\" ] && [ -z \"\${CCACHE_DISABLE:-}\" ]; then
    CCACHE_BIN=\"\$(command -v ccache 2>/dev/null || true)\"
fi
set -- \\
    --target=${triple} \\
    --sysroot=\"${_prefix}/${triple}\" \\
    -resource-dir=\"${_res_out}\" \\
    -B\"${_prefix}/bin\" \\
    -fuse-ld=lld \\
    --rtlib=compiler-rt \\
    --unwindlib=libunwind \\
    ${_extra_cxx} \\
    -Qunused-arguments \\
    \"\$@\"
if [ -n \"\$CCACHE_BIN\" ]; then
    exec \"\$CCACHE_BIN\" \"${_llvm_bin}/${bin}\" \"\$@\"
else
    exec \"${_llvm_bin}/${bin}\" \"\$@\"
fi
")
    file(WRITE "${_dst}" "${_script}")
    file(CHMOD "${_dst}"
        PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE
                    GROUP_READ GROUP_EXECUTE
                    WORLD_READ WORLD_EXECUTE
    )
endfunction()

foreach(_triple x86_64-w64-mingw32 i686-w64-mingw32)
    _write_pe_wrapper("${_triple}-clang"   "clang"   "${_triple}" "c")
    _write_pe_wrapper("${_triple}-clang++" "clang++" "${_triple}" "cxx")
    # Match upstream llvm-mingw layout: winegcc -b <triple> invokes <triple>-gcc.
    file(CREATE_LINK "${_triple}-clang"   "${_prefix}/bin/${_triple}-gcc" SYMBOLIC)
    file(CREATE_LINK "${_triple}-clang"   "${_prefix}/bin/${_triple}-cc"  SYMBOLIC)
    file(CREATE_LINK "${_triple}-clang++" "${_prefix}/bin/${_triple}-g++" SYMBOLIC)
endforeach()

# ---------------------------------------------------------------------------
# Stage 3: compiler-rt builtins for x86_64-w64-mingw32 and i686-w64-mingw32
# ---------------------------------------------------------------------------
function(_build_compiler_rt triple arch_flags rt_arch)
    message(STATUS "=== [3/4] Building compiler-rt builtins (${triple}) ===")
    flagon_run(
        COMMAND "${CMAKE_COMMAND}"
            -S "${_llvm_source}/compiler-rt/lib/builtins"
            -B "${_build_root}/compiler-rt-${triple}"
            -G Ninja
            -DCMAKE_BUILD_TYPE=Release
            -DCMAKE_SYSTEM_NAME=Windows
            "-DCMAKE_C_COMPILER=${_prefix}/bin/${triple}-clang"
            "-DCMAKE_ASM_COMPILER=${_prefix}/bin/${triple}-clang"
            "-DCMAKE_AR=${_prefix}/bin/llvm-ar"
            "-DCMAKE_RANLIB=${_prefix}/bin/llvm-ranlib"
            "-DCMAKE_C_COMPILER_TARGET=${triple}"
            "-DCMAKE_ASM_COMPILER_TARGET=${triple}"
            -DCMAKE_C_COMPILER_WORKS=1
            -DCMAKE_ASM_COMPILER_WORKS=1
            "-DCMAKE_C_FLAGS=${arch_flags}"
            "-DCMAKE_INSTALL_PREFIX=${_res_out}"
            -DCOMPILER_RT_DEFAULT_TARGET_ONLY=TRUE
            -DCOMPILER_RT_USE_BUILTINS_LIBRARY=TRUE
            -DCOMPILER_RT_BUILD_BUILTINS=TRUE
            -DCOMPILER_RT_EXCLUDE_ATOMIC_BUILTIN=FALSE
            "-DLLVM_CONFIG_PATH=${_llvm_bin}/llvm-config"
    )
    flagon_run(COMMAND ninja -C "${_build_root}/compiler-rt-${triple}" -j "${BUILD_JOBS}" install)

    set(_installed "")
    if(EXISTS "${_res_out}/lib/windows/libclang_rt.builtins-${rt_arch}.a")
        set(_installed "${_res_out}/lib/windows/libclang_rt.builtins-${rt_arch}.a")
    elseif(EXISTS "${_res_out}/lib/windows/clang_rt.builtins-${rt_arch}.lib")
        set(_installed "${_res_out}/lib/windows/clang_rt.builtins-${rt_arch}.lib")
    else()
        message(FATAL_ERROR "Expected compiler-rt archive missing under ${_res_out}/lib/windows/")
    endif()

    execute_process(
        COMMAND "${_prefix}/bin/${triple}-clang" -print-libgcc-file-name
        OUTPUT_VARIABLE _expected
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    get_filename_component(_exp_dir "${_expected}" DIRECTORY)
    file(MAKE_DIRECTORY "${_exp_dir}")
    if(NOT "${_installed}" STREQUAL "${_expected}")
        file(COPY_FILE "${_installed}" "${_expected}")
    endif()
    if(NOT EXISTS "${_res_out}/lib/windows/libclang_rt.builtins-${rt_arch}.a")
        get_filename_component(_inst_name "${_installed}" NAME)
        file(CREATE_LINK "${_inst_name}" "${_res_out}/lib/windows/libclang_rt.builtins-${rt_arch}.a" SYMBOLIC)
    endif()
endfunction()

_build_compiler_rt("x86_64-w64-mingw32" "${X86_64_ARCH_FLAGS}" "x86_64")
_build_compiler_rt("i686-w64-mingw32"   "${I386_ARCH_FLAGS}"   "i386")

foreach(_triple x86_64-w64-mingw32 i686-w64-mingw32)
    execute_process(
        COMMAND "${_prefix}/bin/${_triple}-clang" -print-libgcc-file-name
        OUTPUT_VARIABLE _rt_lib
        OUTPUT_STRIP_TRAILING_WHITESPACE
    )
    if(NOT EXISTS "${_rt_lib}")
        message(FATAL_ERROR "${_triple}-clang cannot find compiler-rt builtins (resolved to: ${_rt_lib})")
    endif()
    message(STATUS "Verified compiler-rt (${_triple}): ${_rt_lib}")
endforeach()

# ---------------------------------------------------------------------------
# Stage 4: Static libunwind + libcxxabi + libc++ (Win32 threads, UCRT)
# ---------------------------------------------------------------------------
function(_build_runtimes triple arch_flags)
    message(STATUS "=== [4/4] Building static libunwind + libcxxabi + libc++ (${triple}) ===")
    flagon_run(
        COMMAND "${CMAKE_COMMAND}"
            -S "${_llvm_source}/runtimes"
            -B "${_build_root}/runtimes-${triple}"
            -G Ninja
            -DCMAKE_BUILD_TYPE=Release
            -DCMAKE_SYSTEM_NAME=Windows
            "-DCMAKE_C_COMPILER=${_prefix}/bin/${triple}-clang"
            "-DCMAKE_CXX_COMPILER=${_prefix}/bin/${triple}-clang++"
            "-DCMAKE_ASM_COMPILER=${_prefix}/bin/${triple}-clang"
            "-DCMAKE_AR=${_prefix}/bin/llvm-ar"
            "-DCMAKE_RANLIB=${_prefix}/bin/llvm-ranlib"
            "-DCMAKE_C_COMPILER_TARGET=${triple}"
            "-DCMAKE_CXX_COMPILER_TARGET=${triple}"
            "-DCMAKE_ASM_COMPILER_TARGET=${triple}"
            -DCMAKE_C_COMPILER_WORKS=1
            -DCMAKE_CXX_COMPILER_WORKS=1
            -DCMAKE_ASM_COMPILER_WORKS=1
            "-DCMAKE_C_FLAGS=${arch_flags}"
            "-DCMAKE_CXX_FLAGS=${arch_flags} -D_LIBUNWIND_IS_NATIVE_ONLY"
            "-DCMAKE_INSTALL_PREFIX=${_prefix}/${triple}"
            "-DLLVM_ENABLE_RUNTIMES=libunwind;libcxxabi;libcxx"
            -DLIBUNWIND_USE_COMPILER_RT=ON
            -DLIBUNWIND_ENABLE_SHARED=OFF
            -DLIBUNWIND_ENABLE_STATIC=ON
            -DLIBUNWIND_ENABLE_CROSS_UNWINDING=OFF
            -DLIBUNWIND_INCLUDE_TESTS=OFF
            -DLIBCXXABI_USE_COMPILER_RT=ON
            -DLIBCXXABI_USE_LLVM_UNWINDER=ON
            -DLIBCXXABI_ENABLE_SHARED=OFF
            -DLIBCXXABI_ENABLE_STATIC=ON
            -DLIBCXXABI_ENABLE_STATIC_UNWINDER=ON
            -DLIBCXXABI_HAS_WIN32_THREAD_API=ON
            -DLIBCXXABI_INCLUDE_TESTS=OFF
            -DLIBCXX_USE_COMPILER_RT=ON
            -DLIBCXX_ENABLE_SHARED=OFF
            -DLIBCXX_ENABLE_STATIC=ON
            -DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=ON
            -DLIBCXX_ENABLE_ABI_LINKER_SCRIPT=OFF
            -DLIBCXX_CXX_ABI=libcxxabi
            -DLIBCXX_HAS_WIN32_THREAD_API=ON
            -DLIBCXX_INCLUDE_BENCHMARKS=OFF
            -DLIBCXX_INCLUDE_TESTS=OFF
    )
    flagon_run(COMMAND ninja -C "${_build_root}/runtimes-${triple}" -j "${BUILD_JOBS}" install)
endfunction()

_build_runtimes("x86_64-w64-mingw32" "${X86_64_ARCH_FLAGS}")
_build_runtimes("i686-w64-mingw32"   "${I386_ARCH_FLAGS}")

# Smoke-test C++26 + exceptions + std::thread + std::format + AVX2 linking for both targets.
message(STATUS "=== Smoke-testing pure LLVM 23 PE C++26 toolchain (Win64 + Win32) ===")
set(_smoke_dir "${_build_root}/smoke")
file(MAKE_DIRECTORY "${_smoke_dir}")
file(WRITE "${_smoke_dir}/test.cpp" "#include <immintrin.h>
#include <format>
#include <iostream>
#include <stdexcept>
#include <string>
#include <thread>

__attribute__((noinline)) static int avx2_sum() {
    alignas(32) int a[8] = {1, 2, 3, 4, 5, 6, 7, 8};
    __m256i v = _mm256_load_si256(reinterpret_cast<const __m256i*>(a));
    v = _mm256_add_epi32(v, v);
    alignas(32) int out[8];
    _mm256_store_si256(reinterpret_cast<__m256i*>(out), v);
    int s = 0;
    for (int x : out) s += x;
    return s;
}

int main() {
    int sum = 0;
    std::thread t([&] {
        try {
            throw std::runtime_error(\"ok\");
        } catch (const std::exception&) {
            sum = avx2_sum();
        }
    });
    t.join();
    std::string msg = std::format(\"llvm23-pe sum={}\", sum);
    std::cout << msg << \"\\n\";
    return sum == 72 ? 0 : 1;
}
")

function(_smoke_test triple arch_flags)
    set(_out "${_smoke_dir}/test-${triple}.exe")
    separate_arguments(_flags_list UNIX_COMMAND "${arch_flags}")
    flagon_run(
        COMMAND "${_prefix}/bin/${triple}-clang++" -std=c++26 -O2 ${_flags_list}
                "${_smoke_dir}/test.cpp" -o "${_out}"
    )
    execute_process(COMMAND file "${_out}")
    execute_process(
        COMMAND "${_prefix}/bin/llvm-objdump" -p "${_out}"
        OUTPUT_VARIABLE _dump_out
        ERROR_QUIET
    )
    string(REGEX MATCHALL "DLL Name:[^\r\n]*" _imports "${_dump_out}")
    foreach(_imp IN LISTS _imports)
        message(STATUS "  [${triple}] ${_imp}")
        string(TOLOWER "${_imp}" _imp_lc)
        if(_imp_lc MATCHES "libstdc\\+\\+|libgcc|libwinpthread")
            message(FATAL_ERROR "${_out} unexpectedly depends on GCC/winpthread runtime DLL: ${_imp}")
        endif()
    endforeach()
endfunction()

_smoke_test("x86_64-w64-mingw32" "${X86_64_ARCH_FLAGS}")
_smoke_test("i686-w64-mingw32"   "${I386_ARCH_FLAGS}")

file(REMOVE_RECURSE "${_build_root}")
file(TOUCH "${_stamp}")
message(STATUS "=== Pure LLVM 23 Windows PE toolchain ready at ${_prefix} ===")
