#!/bin/bash
#
# Shared helpers for Flagon test/diagnostic shell scripts.
# All build scripts have moved to cmake/scripts/*.cmake; this file keeps only
# the runtime/toolchain discovery helpers consumed by tests/.

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL_DIR="$HOME/Library/Application Support/dev.cyyever.Flagon/Libraries"
X86_DEPS="$PROJECT_DIR/vendor/x86-deps"

WHISKY_X86_64_ARCH_FLAGS="-march=x86-64-v3 -mprefer-vector-width=128"
WHISKY_I386_ARCH_FLAGS="-march=haswell -mprefer-vector-width=128 -mfpmath=sse"
WHISKY_MACOS_DEPLOYMENT_TARGET="27.0"
export MACOSX_DEPLOYMENT_TARGET="$WHISKY_MACOS_DEPLOYMENT_TARGET"

if [ -z "${DEVELOPER_DIR:-}" ]; then
    if [ -d /Library/Developer/CommandLineTools ]; then
        DEVELOPER_DIR=/Library/Developer/CommandLineTools
    else
        DEVELOPER_DIR="$(xcode-select -p 2>/dev/null)"
    fi
fi
export DEVELOPER_DIR

# bottle_shellenv <bottle-dir> — emit shell `export` lines (for `eval`) matching
# Flagon/Core/Wine/Wine.swift (constructWineEnvironment).
bottle_shellenv() {
    local bottle_dir="$1"
    if [ -z "$bottle_dir" ] || [ ! -d "$bottle_dir" ]; then
        echo "bottle_shellenv: bottle directory not found: '$bottle_dir'" >&2
        return 1
    fi
    local wine_dir="$INSTALL_DIR/Wine"
    printf 'export PATH=%q\n' "$wine_dir/bin:$PATH"
    printf 'export WINEPREFIX=%q\n' "$bottle_dir"
    printf 'export DYLD_FALLBACK_LIBRARY_PATH=%q\n' "$wine_dir/lib"
    printf 'export WINEMSYNC=${WINEMSYNC:-1}\n'
}

whisky_ncpu() {
    local jobs="${WHISKY_BUILD_JOBS:-1}"
    case "$jobs" in ''|*[!0-9]*|0) echo "ERROR: invalid build parallelism: $jobs" >&2; return 1 ;; esac
    printf '%s\n' "$jobs"
}

require_tools() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || {
            echo "ERROR: $t not found" >&2
            exit 1
        }
    done
}

whisky_clang23_macos_dir() {
    local arm_prefix llvm_bin sdk out_dir
    arm_prefix="$(brew --prefix)"
    llvm_bin="$arm_prefix/opt/llvm/bin"
    [ -x "$llvm_bin/clang" ] && [ -x "$llvm_bin/clang++" ] || {
        echo "ERROR: Homebrew LLVM 23 clang not found at $llvm_bin (brew install llvm)." >&2
        return 1
    }
    if [ -n "${SDKROOT:-}" ] && [ -d "$SDKROOT/usr/include" ]; then
        sdk="$SDKROOT"
    elif [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk/usr/include" ]; then
        sdk="$(cd "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk" && pwd -P)"
    else
        sdk="$(xcrun --show-sdk-path)"
    fi
    [ -d "$sdk/usr/include" ] || {
        echo "ERROR: macOS SDK headers not found under $sdk." >&2
        return 1
    }
    out_dir="$PROJECT_DIR/build/clang23-macos-bin"
    mkdir -p "$out_dir"

    write_mac_wrapper() {
        local name="$1" bin="$2" arch="$3"
        local dst="$out_dir/$name" tmp="$out_dir/.$name.tmp.$$"
        cat > "$tmp" <<EOF
#!/bin/sh
exec "$llvm_bin/$bin" -arch $arch -mmacosx-version-min=$WHISKY_MACOS_DEPLOYMENT_TARGET -isysroot "$sdk" -ftrivial-auto-var-init=zero -Qunused-arguments "\$@"
EOF
        chmod +x "$tmp"
        if [ -f "$dst" ] && cmp -s "$tmp" "$dst"; then
            rm -f "$tmp"
        else
            mv "$tmp" "$dst"
        fi
    }

    write_mac_wrapper "clang23-macos-x86_64"   "clang"   "x86_64"
    write_mac_wrapper "clangxx23-macos-x86_64" "clang++" "x86_64"
    write_mac_wrapper "clang23-macos-arm64"    "clang"   "arm64"
    write_mac_wrapper "clangxx23-macos-arm64"  "clang++" "arm64"

    printf '%s\n' "$out_dir"
}

whisky_llvm_mingw_dir() {
    local prefix="$PROJECT_DIR/vendor/llvm-mingw23"
    if [ ! -f "$prefix/.built" ] || [ ! -x "$prefix/bin/x86_64-w64-mingw32-clang" ] || [ ! -x "$prefix/bin/i686-w64-mingw32-clang" ]; then
        echo "ERROR: pure LLVM 23 Windows PE toolchain not built at $prefix." >&2
        echo "       Run 'cmake --build build/cmake --target llvm-mingw' first." >&2
        return 1
    fi
    printf '%s\n' "$prefix/bin"
}
