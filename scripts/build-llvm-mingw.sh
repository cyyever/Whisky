#!/bin/bash
set -euo pipefail

# Build a 100% pure LLVM 23 Windows PE cross-toolchain into vendor/llvm-mingw23/
# (zero MinGW GCC / libstdc++ / libgcc dependencies, zero extra network downloads):
#   - Host compiler & binutils: Homebrew LLVM 23 (/opt/homebrew/opt/llvm/bin)
#   - Standalone lld 23: built from vendor/llvm23-source (or downloaded once by build-llvm-x86.sh)
#   - UCRT headers & Win32/CRT import libs: staged cleanly from Homebrew mingw-w64
#     (stripping all GCC runtime libs: libgcc*, libstdc++*, libsupc++*, etc.)
#   - compiler-rt builtins + static libunwind + libcxxabi + libc++ (Win32 threads, UCRT):
#     cross-compiled from vendor/llvm23-source for both x86_64-w64-mingw32 and i686-w64-mingw32.
#
# Why pure LLVM 23 instead of MinGW GCC:
#   - Eliminates MinGW GCC Bug 54412 (Windows SEH 32-byte stack alignment crashes
#     under AVX/AVX2), enabling unified x86-64-v3 / haswell codegen across Wine PE,
#     DXVK, and Mullion.
#   - Avoids Clang + GCC libstdc++.a COFF section/RTTI incompatibilities.
#   - Uses native lld + ccache for significantly faster PE builds and full C++26 libc++.

source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

ARM_BREW_PREFIX="$(brew --prefix)"
export PATH="$ARM_BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin"
require_tools cmake ninja curl tar shasum

LLVM_BIN="$ARM_BREW_PREFIX/opt/llvm/bin"
LLVM_CMAKE_DIR="$ARM_BREW_PREFIX/opt/llvm/lib/cmake/llvm"
MINGW_ROOT="$ARM_BREW_PREFIX/opt/mingw-w64"

[ -x "$LLVM_BIN/clang" ] || {
    echo "ERROR: Homebrew LLVM clang not found at $LLVM_BIN/clang (brew install llvm)." >&2
    exit 1
}
[ -d "$LLVM_CMAKE_DIR" ] || {
    echo "ERROR: Homebrew LLVM CMake config not found at $LLVM_CMAKE_DIR (brew install llvm)." >&2
    exit 1
}
[ -d "$MINGW_ROOT/toolchain-x86_64/x86_64-w64-mingw32" ] && [ -d "$MINGW_ROOT/toolchain-i686/i686-w64-mingw32" ] || {
    echo "ERROR: Homebrew mingw-w64 UCRT headers/import libs not found under $MINGW_ROOT (brew install mingw-w64)." >&2
    exit 1
}

LLVM_VERSION=23.1.5
LLVM_ARCHIVE="$PROJECT_DIR/build/downloads/llvm-project-$LLVM_VERSION.src.tar.xz"
LLVM_SOURCE="$PROJECT_DIR/vendor/llvm23-source/llvm-project-$LLVM_VERSION.src"
LLVM_URL="https://github.com/llvm/llvm-project/releases/download/llvmorg-$LLVM_VERSION/llvm-project-$LLVM_VERSION.src.tar.xz"
LLVM_SHA256=fb50b1eac93ddeb3aa8dab4cfe324dff74f4a9c2bdee6160c9e36188f8d06a6e

if [ ! -f "$LLVM_SOURCE/runtimes/CMakeLists.txt" ]; then
    if [ ! -f "$LLVM_ARCHIVE" ]; then
        echo "=== Downloading LLVM $LLVM_VERSION source ==="
        curl -fL --retry 3 "$LLVM_URL" -o "$LLVM_ARCHIVE"
    fi
    echo "$LLVM_SHA256  $LLVM_ARCHIVE" | shasum -a 256 -c -
    mkdir -p "$PROJECT_DIR/vendor/llvm23-source"
    tar -xf "$LLVM_ARCHIVE" -C "$PROJECT_DIR/vendor/llvm23-source"
fi

PREFIX="$PROJECT_DIR/vendor/llvm-mingw23"
BUILD_ROOT="$PROJECT_DIR/build/llvm-mingw23-build"
STAMP="$PREFIX/.built"
MACOS_SDK="$(xcrun --show-sdk-path)"
CLANG_RES_DIR="$("$LLVM_BIN/clang" -print-resource-dir)"
CLANG_MAJOR="$(basename "$CLANG_RES_DIR")"
RES_OUT="$PREFIX/lib/clang/$CLANG_MAJOR"
NCPU="$(whisky_ncpu)"

# Clean build root & prefix on rebuild so no stale GCC/old-version artifacts survive.
rm -rf "$BUILD_ROOT" "$PREFIX"
mkdir -p "$BUILD_ROOT" "$PREFIX/bin" "$RES_OUT/lib"
ln -sfn "$CLANG_RES_DIR/include" "$RES_OUT/include"
if [ -d "$CLANG_RES_DIR/share" ]; then
    ln -sfn "$CLANG_RES_DIR/share" "$RES_OUT/share"
fi

# ---------------------------------------------------------------------------
# Stage 1: Standalone native lld 23 linked against Homebrew LLVM 23
# ---------------------------------------------------------------------------
echo "=== [1/4] Building standalone lld 23 ==="
CCACHE_DISABLE=1 cmake \
    -S "$LLVM_SOURCE/lld" \
    -B "$BUILD_ROOT/lld" \
    -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$LLVM_BIN/clang" \
    -DCMAKE_CXX_COMPILER="$LLVM_BIN/clang++" \
    -DCMAKE_OSX_SYSROOT="$MACOS_SDK" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$WHISKY_MACOS_DEPLOYMENT_TARGET" \
    -DLLVM_DIR="$LLVM_CMAKE_DIR" \
    -DLLD_BUILT_STANDALONE=ON \
    -DLLVM_INCLUDE_TESTS=OFF
CCACHE_DISABLE=1 ninja -C "$BUILD_ROOT/lld" -j "$NCPU" lld
cp "$BUILD_ROOT/lld/bin/lld" "$PREFIX/bin/lld"
chmod +x "$PREFIX/bin/lld"
for link_name in ld.lld lld-link ld64.lld wasm-ld; do
    ln -sfn lld "$PREFIX/bin/$link_name"
done
"$PREFIX/bin/ld.lld" --version

# ---------------------------------------------------------------------------
# Stage 2: Clean UCRT mingw-w64 sysroots + LLVM binutils symlinks
# ---------------------------------------------------------------------------
echo "=== [2/4] Staging clean UCRT mingw-w64 sysroots (no GCC runtimes) ==="
for tool in llvm-ar llvm-ranlib llvm-strip llvm-windres llvm-dlltool llvm-nm llvm-objcopy llvm-objdump llvm-readobj llvm-rc; do
    [ -x "$LLVM_BIN/$tool" ] || {
        echo "ERROR: $LLVM_BIN/$tool not found." >&2
        exit 1
    }
    ln -sfn "$LLVM_BIN/$tool" "$PREFIX/bin/$tool"
done

stage_sysroot() {
    local triple="$1" tc="$2"
    local src="$MINGW_ROOT/$tc/$triple"
    local dst="$PREFIX/$triple"
    mkdir -p "$dst/include" "$dst/lib"
    # Copy UCRT/Win32 headers cleanly (no GCC C++ headers).
    cp -R "$src/include/." "$dst/include/"
    # Copy CRT object files and Win32/UCRT import libraries, excluding all GCC runtimes.
    for f in "$src/lib/"*.o "$src/lib/"*.a; do
        [ -e "$f" ] || continue
        local base
        base="$(basename "$f")"
        case "$base" in
            libgcc*|libstdc++*|libsupc++*|libgomp*|libatomic*|libquadmath*|libssp*|libgfortran*|libobjc*|libmangle*|libcc1*)
                continue
                ;;
        esac
        cp -P "$f" "$dst/lib/$base"
    done

    # Target-prefixed LLVM binutils & lld symlinks.
    ln -sfn llvm-ar      "$PREFIX/bin/$triple-ar"
    ln -sfn llvm-ranlib  "$PREFIX/bin/$triple-ranlib"
    ln -sfn llvm-strip   "$PREFIX/bin/$triple-strip"
    ln -sfn llvm-windres "$PREFIX/bin/$triple-windres"
    ln -sfn llvm-dlltool "$PREFIX/bin/$triple-dlltool"
    ln -sfn llvm-nm      "$PREFIX/bin/$triple-nm"
    ln -sfn llvm-objcopy "$PREFIX/bin/$triple-objcopy"
    ln -sfn llvm-objdump "$PREFIX/bin/$triple-objdump"
    ln -sfn ld.lld       "$PREFIX/bin/$triple-ld"
}

stage_sysroot "x86_64-w64-mingw32" "toolchain-x86_64"
stage_sysroot "i686-w64-mingw32"   "toolchain-i686"

# Write target clang / clang++ wrappers.
# - Pure LLVM 23 runtime stack: compiler-rt + libunwind + libc++ (Win32 threads, UCRT) + lld.
# - Honors WHISKY_CCACHE=0 and CCACHE_DISABLE=1; wraps with ccache by default when available.
write_pe_wrapper() {
    local name="$1" bin="$2" triple="$3" mode="$4"
    local dst="$PREFIX/bin/$name"
    local extra_cxx=""
    if [ "$mode" = "cxx" ]; then
        extra_cxx='--stdlib=libc++ -isystem "'"$PREFIX/$triple/include/c++/v1"'"'
    fi
    cat > "$dst" <<EOF
#!/bin/sh
CCACHE_BIN=""
if [ "\${WHISKY_CCACHE:-1}" != "0" ] && [ -z "\${CCACHE_DISABLE:-}" ]; then
    CCACHE_BIN="\$(command -v ccache 2>/dev/null || true)"
fi
set -- \\
    --target=$triple \\
    --sysroot="$PREFIX/$triple" \\
    -resource-dir="$RES_OUT" \\
    -B"$PREFIX/bin" \\
    -fuse-ld=lld \\
    --rtlib=compiler-rt \\
    --unwindlib=libunwind \\
    $extra_cxx \\
    -Qunused-arguments \\
    "\$@"
if [ -n "\$CCACHE_BIN" ]; then
    exec "\$CCACHE_BIN" "$LLVM_BIN/$bin" "\$@"
else
    exec "$LLVM_BIN/$bin" "\$@"
fi
EOF
    chmod +x "$dst"
}

for triple in x86_64-w64-mingw32 i686-w64-mingw32; do
    write_pe_wrapper "$triple-clang"   "clang"   "$triple" "c"
    write_pe_wrapper "$triple-clang++" "clang++" "$triple" "cxx"
    # Match upstream llvm-mingw layout: winegcc -b <triple> invokes <triple>-gcc
    # when linking PE builtins even under --with-mingw=llvm-mingw.
    ln -sfn "$triple-clang"   "$PREFIX/bin/$triple-gcc"
    ln -sfn "$triple-clang"   "$PREFIX/bin/$triple-cc"
    ln -sfn "$triple-clang++" "$PREFIX/bin/$triple-g++"
done

# ---------------------------------------------------------------------------
# Stage 3: compiler-rt builtins for x86_64-w64-mingw32 and i686-w64-mingw32
# ---------------------------------------------------------------------------
build_compiler_rt() {
    local triple="$1" arch_flags="$2" rt_arch="$3"
    echo "=== [3/4] Building compiler-rt builtins ($triple) ==="
    CCACHE_DISABLE=1 cmake \
        -S "$LLVM_SOURCE/compiler-rt/lib/builtins" \
        -B "$BUILD_ROOT/compiler-rt-$triple" \
        -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=Windows \
        -DCMAKE_C_COMPILER="$PREFIX/bin/$triple-clang" \
        -DCMAKE_ASM_COMPILER="$PREFIX/bin/$triple-clang" \
        -DCMAKE_AR="$PREFIX/bin/llvm-ar" \
        -DCMAKE_RANLIB="$PREFIX/bin/llvm-ranlib" \
        -DCMAKE_C_COMPILER_TARGET="$triple" \
        -DCMAKE_ASM_COMPILER_TARGET="$triple" \
        -DCMAKE_C_COMPILER_WORKS=1 \
        -DCMAKE_ASM_COMPILER_WORKS=1 \
        -DCMAKE_C_FLAGS="$arch_flags" \
        -DCMAKE_INSTALL_PREFIX="$RES_OUT" \
        -DCOMPILER_RT_DEFAULT_TARGET_ONLY=TRUE \
        -DCOMPILER_RT_USE_BUILTINS_LIBRARY=TRUE \
        -DCOMPILER_RT_BUILD_BUILTINS=TRUE \
        -DCOMPILER_RT_EXCLUDE_ATOMIC_BUILTIN=FALSE \
        -DLLVM_CONFIG_PATH="$LLVM_BIN/llvm-config"
    CCACHE_DISABLE=1 ninja -C "$BUILD_ROOT/compiler-rt-$triple" -j "$NCPU" install

    # compiler-rt installs libclang_rt.builtins-<arch>.a (MinGW) or
    # clang_rt.builtins-<arch>.lib (Windows) under lib/windows/, while Clang 23's
    # per-target runtime layout looks for the path reported by
    # -print-libgcc-file-name (e.g. lib/x86_64-w64-windows-gnu/libclang_rt.builtins.a).
    local installed=""
    if [ -f "$RES_OUT/lib/windows/libclang_rt.builtins-$rt_arch.a" ]; then
        installed="$RES_OUT/lib/windows/libclang_rt.builtins-$rt_arch.a"
    elif [ -f "$RES_OUT/lib/windows/clang_rt.builtins-$rt_arch.lib" ]; then
        installed="$RES_OUT/lib/windows/clang_rt.builtins-$rt_arch.lib"
    else
        echo "ERROR: expected compiler-rt archive missing under $RES_OUT/lib/windows/" >&2
        ls -la "$RES_OUT/lib/windows/" >&2 || true
        exit 1
    fi
    local expected
    expected="$(CCACHE_DISABLE=1 "$PREFIX/bin/$triple-clang" -print-libgcc-file-name)"
    mkdir -p "$(dirname "$expected")"
    if [ "$installed" != "$expected" ]; then
        cp "$installed" "$expected"
    fi
    if [ ! -e "$RES_OUT/lib/windows/libclang_rt.builtins-$rt_arch.a" ]; then
        ln -sfn "$(basename "$installed")" "$RES_OUT/lib/windows/libclang_rt.builtins-$rt_arch.a"
    fi
}

build_compiler_rt "x86_64-w64-mingw32" "$WHISKY_X86_64_ARCH_FLAGS" "x86_64"
build_compiler_rt "i686-w64-mingw32"   "$WHISKY_I386_ARCH_FLAGS"   "i386"

# Verify Clang locates our freshly built builtins library for both targets.
for triple in x86_64-w64-mingw32 i686-w64-mingw32; do
    rt_lib="$(CCACHE_DISABLE=1 "$PREFIX/bin/$triple-clang" -print-libgcc-file-name)"
    [ -f "$rt_lib" ] || {
        echo "ERROR: $triple-clang cannot find compiler-rt builtins (resolved to: $rt_lib)" >&2
        find "$RES_OUT/lib" -maxdepth 3 >&2
        exit 1
    }
    echo "Verified compiler-rt ($triple): $rt_lib"
done

# ---------------------------------------------------------------------------
# Stage 4: Static libunwind + libcxxabi + libc++ (Win32 threads, UCRT)
# ---------------------------------------------------------------------------
build_runtimes() {
    local triple="$1" arch_flags="$2"
    echo "=== [4/4] Building static libunwind + libcxxabi + libc++ ($triple) ==="
    CCACHE_DISABLE=1 cmake \
        -S "$LLVM_SOURCE/runtimes" \
        -B "$BUILD_ROOT/runtimes-$triple" \
        -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=Windows \
        -DCMAKE_C_COMPILER="$PREFIX/bin/$triple-clang" \
        -DCMAKE_CXX_COMPILER="$PREFIX/bin/$triple-clang++" \
        -DCMAKE_ASM_COMPILER="$PREFIX/bin/$triple-clang" \
        -DCMAKE_AR="$PREFIX/bin/llvm-ar" \
        -DCMAKE_RANLIB="$PREFIX/bin/llvm-ranlib" \
        -DCMAKE_C_COMPILER_TARGET="$triple" \
        -DCMAKE_CXX_COMPILER_TARGET="$triple" \
        -DCMAKE_ASM_COMPILER_TARGET="$triple" \
        -DCMAKE_C_COMPILER_WORKS=1 \
        -DCMAKE_CXX_COMPILER_WORKS=1 \
        -DCMAKE_ASM_COMPILER_WORKS=1 \
        -DCMAKE_C_FLAGS="$arch_flags" \
        -DCMAKE_CXX_FLAGS="$arch_flags -D_LIBUNWIND_IS_NATIVE_ONLY" \
        -DCMAKE_INSTALL_PREFIX="$PREFIX/$triple" \
        -DLLVM_ENABLE_RUNTIMES="libunwind;libcxxabi;libcxx" \
        -DLIBUNWIND_USE_COMPILER_RT=ON \
        -DLIBUNWIND_ENABLE_SHARED=OFF \
        -DLIBUNWIND_ENABLE_STATIC=ON \
        -DLIBUNWIND_ENABLE_CROSS_UNWINDING=OFF \
        -DLIBUNWIND_INCLUDE_TESTS=OFF \
        -DLIBCXXABI_USE_COMPILER_RT=ON \
        -DLIBCXXABI_USE_LLVM_UNWINDER=ON \
        -DLIBCXXABI_ENABLE_SHARED=OFF \
        -DLIBCXXABI_ENABLE_STATIC=ON \
        -DLIBCXXABI_ENABLE_STATIC_UNWINDER=ON \
        -DLIBCXXABI_HAS_WIN32_THREAD_API=ON \
        -DLIBCXXABI_INCLUDE_TESTS=OFF \
        -DLIBCXX_USE_COMPILER_RT=ON \
        -DLIBCXX_ENABLE_SHARED=OFF \
        -DLIBCXX_ENABLE_STATIC=ON \
        -DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=ON \
        -DLIBCXX_ENABLE_ABI_LINKER_SCRIPT=OFF \
        -DLIBCXX_CXX_ABI=libcxxabi \
        -DLIBCXX_HAS_WIN32_THREAD_API=ON \
        -DLIBCXX_INCLUDE_BENCHMARKS=OFF \
        -DLIBCXX_INCLUDE_TESTS=OFF
    CCACHE_DISABLE=1 ninja -C "$BUILD_ROOT/runtimes-$triple" -j "$NCPU" install
}

build_runtimes "x86_64-w64-mingw32" "$WHISKY_X86_64_ARCH_FLAGS"
build_runtimes "i686-w64-mingw32"   "$WHISKY_I386_ARCH_FLAGS"

# Smoke-test C++26 + exceptions + std::thread + std::format + AVX2 linking for both targets.
echo "=== Smoke-testing pure LLVM 23 PE C++26 toolchain (Win64 + Win32) ==="
SMOKE_DIR="$BUILD_ROOT/smoke"
mkdir -p "$SMOKE_DIR"
cat > "$SMOKE_DIR/test.cpp" <<'CPPEOF'
#include <immintrin.h>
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
            throw std::runtime_error("ok");
        } catch (const std::exception&) {
            sum = avx2_sum();
        }
    });
    t.join();
    std::string msg = std::format("llvm23-pe sum={}", sum);
    std::cout << msg << "\n";
    return sum == 72 ? 0 : 1;
}
CPPEOF

for pair in "x86_64-w64-mingw32:$WHISKY_X86_64_ARCH_FLAGS" "i686-w64-mingw32:$WHISKY_I386_ARCH_FLAGS"; do
    triple="${pair%%:*}"
    flags="${pair#*:}"
    out="$SMOKE_DIR/test-$triple.exe"
    # shellcheck disable=SC2086
    CCACHE_DISABLE=1 "$PREFIX/bin/$triple-clang++" -std=c++26 -O2 $flags "$SMOKE_DIR/test.cpp" -o "$out"
    file "$out"
    # Ensure zero GCC/libstdc++/libgcc runtime DLL imports!
    imports="$("$PREFIX/bin/llvm-objdump" -p "$out" | grep 'DLL Name:' || true)"
    echo "$imports"
    if printf '%s\n' "$imports" | grep -iE 'libstdc\+\+|libgcc|libwinpthread'; then
        echo "ERROR: $out unexpectedly depends on GCC/winpthread runtime DLL!" >&2
        exit 1
    fi
done

rm -rf "$BUILD_ROOT"
touch "$STAMP"
echo "=== Pure LLVM 23 Windows PE toolchain ready at $PREFIX ==="
