#!/bin/bash
#
# Shared helpers for the Whisky build scripts. Source it near the top of a
# script with:
#
#     source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
#
# Sourcing has no side effects beyond defining variables and functions: it sets
# PROJECT_DIR / INSTALL_DIR / X86_DEPS and defines the helpers below
# (apply_patches, require_tools, whisky_ncpu, and the ccache helpers). No
# subprocesses (brew, git) run until a function is called.

# Repo root, derived from this file's own location (scripts/lib/common.sh).
# Reliable regardless of the caller's cwd or how it was invoked.
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Where the build payloads land (Wine, DXVK, ProxyChains, version plist).
INSTALL_DIR="$HOME/Library/Application Support/dev.cyyever.Flagon/Libraries"

# The x86_64 libraries linked into x86_64 Wine (freetype, gnutls, SDL2, the
# Vulkan loader), cross-built by build-x86-deps.sh. Build tools come from the
# ARM64 brew; there is no x86_64 Homebrew.
X86_DEPS="$PROJECT_DIR/vendor/x86-deps"

# Unified Rosetta 2 (macOS 27+ Apple Silicon) ISA baseline shared across Wine,
# DXVK, Mullion, KosmicKrisp, GStreamer, FFmpeg, LLVM, and x86_64 deps:
#   - x86-64-v3 (SSE4.2 + POPCNT + CX16 + AVX/AVX2 + FMA + BMI1/BMI2 + F16C)
#     runs natively under Rosetta 2 on macOS 27 (even without ROSETTA_ADVERTISE_AVX).
#   - -mprefer-vector-width=128 keeps auto-vectorization 1:1 with Apple Silicon's
#     128-bit NEON while retaining v3's 3-operand VEX, FMA, BMI1/2, and F16C wins.
#   - On 32-bit PE, -mfpmath=sse eliminates Rosetta software-emulated x87 scalar FP.
WHISKY_X86_64_ARCH_FLAGS="-march=x86-64-v3 -mprefer-vector-width=128"
WHISKY_I386_ARCH_FLAGS="-march=haswell -mprefer-vector-width=128 -mfpmath=sse"
WHISKY_MACOS_DEPLOYMENT_TARGET="27.0"
export MACOSX_DEPLOYMENT_TARGET="$WHISKY_MACOS_DEPLOYMENT_TARGET"

# Branch maintenance (scripts/proton-branch.sh): when a vendored tree is checked
# out on WHISKY_PATCH_BRANCH, the patch series is committed one commit per patch
# file on top of WHISKY_PATCH_BASE, and apply_patches() steps aside.
WHISKY_PATCH_BRANCH="whisky/patches"
WHISKY_PATCH_BASE="whisky/base"

# Every compile here runs under Rosetta, and the cc driver shells out to xcrun,
# which dlopens libxcrun from the *active* developer dir. A Command Line Tools
# install ships an arm64-only one, so x86_64 xcrun dies there with "missing
# compatible architecture" and configure fails at "C compiler cannot create
# executables". Xcode.app's copy is fat, so prefer it -- through the environment,
# since `xcode-select -s` needs sudo and would change the machine globally.
#
# Always resolved to a concrete path, never left unset: the builds run configure
# and make inside `env -i` clean rooms that pass an explicit allowlist, and a
# conditionally-absent variable cannot be expanded into one safely.
if [ -z "${DEVELOPER_DIR:-}" ]; then
    DEVELOPER_DIR="$(xcode-select -p 2>/dev/null)"
    if ! lipo -archs "$DEVELOPER_DIR/usr/lib/libxcrun.dylib" 2>/dev/null | grep -q x86_64 &&
       [ -d /Applications/Xcode.app/Contents/Developer ]
    then
        DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi
export DEVELOPER_DIR

# Stamp the "Wine builtin DLL" signature into a PE so wineboot treats it as a real
# builtin. wineboot only mirrors a lib/wine PE into a bottle's system32 — making it
# findable by LoadLibrary — if the 17 bytes right after the 64-byte DOS header are
# that signature (dlls/setupapi/fakedll.c read_file/install_lib_dir). winebuild
# stamps Wine's own builtins; DXVK is built by mingw and lacks it, so
# on a fresh bottle LoadLibraryA("d3d9.dll") would fail with STATUS_DLL_NOT_FOUND
# *before* patch 0006's load order (which forces builtin) ever runs. We overwrite
# only the DOS stub at offset 64 — never executed by the PE loader; e_lfanew (128)
# is well clear, so the NT header is untouched.
mark_wine_builtin() {  # <pe-file>
    python3 - "$1" <<'PY'
import sys
sig = b"Wine builtin DLL\x00"   # 17 bytes; must equal builtin_signature in fakedll.c
with open(sys.argv[1], "r+b") as f:
    f.seek(0x3c); lfanew = int.from_bytes(f.read(4), "little")
    assert lfanew >= 64 + len(sig), f"{sys.argv[1]}: e_lfanew {lfanew} < {64+len(sig)}"
    f.seek(64); f.write(sig)
PY
}

# check_submodule_pin <path-relative-to-repo-root> [label]
#
# The superproject's gitlink is the single source of truth for which revision of
# a vendored tree we build. A worktree that has drifted from it -- an interrupted
# bump, a manual checkout, a `--remote` update that was never committed -- builds
# binaries that silently do not match what the repository describes, which is
# indistinguishable from a bug in our own patches. (That is exactly how a Wine
# built from one patch series ended up running against an app expecting another.)
#
# Read the expected revision from the gitlink rather than a constant duplicated
# in a script: a constant has to be hand-edited every time the pin moves, and
# when someone forgets, the check contradicts the repository it is guarding.
check_submodule_pin() {
    local path="$1" label="${2:-$1}" expected actual drifted
    expected=$(git -C "$PROJECT_DIR" ls-tree HEAD "$path" 2>/dev/null | awk '$2 == "commit" {print $3}')
    if [ -z "$expected" ]; then
        echo "ERROR: $label is not a submodule gitlink of this checkout ($path)." >&2
        return 1
    fi
    if [ ! -e "$PROJECT_DIR/$path/.git" ]; then
        echo "ERROR: $label source is missing at vendor/$label." >&2
        echo "       Run 'git submodule update --init --recursive $path'." >&2
        return 1
    fi
    actual=$(git -C "$PROJECT_DIR/$path" rev-parse HEAD)
    if [ "$actual" != "$expected" ]; then
        echo "ERROR: $label is checked out at $actual, but this tree pins $expected." >&2
        echo "       Run 'git submodule update --init --recursive $path' to match the pin," >&2
        echo "       or commit the moved gitlink if the bump is intended." >&2
        return 1
    fi

    # The gitlink only pins the vendored tree's own HEAD. Its nested submodules
    # carry pins of their own, and those drift the same way -- DXVK's dxbc-spirv
    # shader compiler was found several commits ahead of what DXVK pins. Flag
    # only '+' (checked out off its pin); '-' means uninitialised, which is
    # normal for the nested trees no build of ours needs.
    drifted=$(git -C "$PROJECT_DIR/$path" submodule status --recursive 2>/dev/null | awk '/^\+/ {print "       " $2 " " $1}')
    if [ -n "$drifted" ]; then
        echo "ERROR: $label has nested submodules checked out off their pins:" >&2
        echo "$drifted" >&2
        echo "       Run 'git submodule update --init --recursive $path' to match them." >&2
        return 1
    fi
}

# apply_patches <src_dir> <patch_dir> <label> [reset]
#
# Idempotently apply patch_dir/*.patch to the git worktree at src_dir: skip
# already-applied patches (reverse-check), apply pending ones, and hard-fail on
# a conflict or partial apply. A no-op if patch_dir does not exist, or if
# src_dir is checked out on WHISKY_PATCH_BRANCH (see below). Pass a non-empty
# 4th argument to `git checkout -- .` first, giving a deterministic clean base
# (discards uncommitted working-tree edits in src_dir).
apply_patches() {
    local src_dir="$1" patch_dir="$2" label="$3" reset="${4:-}"
    [ -d "$patch_dir" ] || return 0

    # A branch-maintained tree already has the whole series applied, as commits,
    # so there is nothing to do -- and the loop below could not do it anyway. Its
    # "is this applied?" test reverse-checks one patch against the working tree,
    # which cannot hold whenever a later patch edits a file an earlier one CREATES
    # (for example, a follow-up patch touching msync_*.c created by 0002). That
    # test only ever held because `reset` guaranteed an unpatched base, and reset
    # is itself a no-op here -- the patched state is committed, not a working-tree
    # edit.
    if [ "$(git -C "$src_dir" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "$WHISKY_PATCH_BRANCH" ]; then
        local n dirty
        n="$(git -C "$src_dir" rev-list --count "$WHISKY_PATCH_BASE..HEAD" 2>/dev/null || echo '?')"
        echo "=== $label: branch-maintained ($WHISKY_PATCH_BRANCH, $n commits); not applying $(basename "$patch_dir")/ ==="
        dirty="$(git -C "$src_dir" status --porcelain | wc -l | tr -d ' ')"
        [ "$dirty" = 0 ] || echo "    NOTE: $dirty uncommitted file(s) -- building them, but they" \
                                 "reach $(basename "$patch_dir")/ only via commit + proton-branch.sh export"
        return 0
    fi

    if [ -n "$reset" ]; then
        git -C "$src_dir" checkout -- .
        # checkout -- . only reverts tracked files; untracked files created by add-file
        # patches (e.g. msync_*.c/.h, server/msync.c) linger and make a re-apply hit
        # "already exists" and hard-fail. `git clean -fdq` removes untracked NON-ignored
        # files (patch leftovers + generated inputs + stray dirs) for a deterministic base.
        # No -x: ignored products survive. Explicitly preserve build/ as well:
        # tarball-based source repos may not have an ignore rule for it.
        git -C "$src_dir" clean -fdq -e build/
    fi
    local patch
    for patch in "$patch_dir"/*.patch; do
        [ -e "$patch" ] || continue
        if git -C "$src_dir" apply --reverse --check "$patch" >/dev/null 2>&1; then
            echo "=== $label patch already applied: $(basename "$patch") ==="
        elif git -C "$src_dir" apply --check "$patch" >/dev/null 2>&1; then
            echo "=== Applying $label patch: $(basename "$patch") ==="
            git -C "$src_dir" apply "$patch"
        else
            echo "ERROR: cannot apply $(basename "$patch") (conflict or partial apply)"
            exit 1
        fi
    done
}

# bottle_shellenv <bottle-dir> — emit shell `export` lines (for `eval`) that
# reproduce the runtime environment the Whisky app sets for a Wine launch.
# Replaces the deleted `WhiskyCmd shellenv <bottle>` CLI. Values are kept in sync
# with Whisky/Core/Wine/Wine.swift (constructWineEnvironment) and
# BottleSettings.swift (environmentVariables):
#   * PATH gains Wine/bin so wine64/wineserver are directly on PATH;
#   * WINEPREFIX points at the bottle;
#   * DYLD_FALLBACK_LIBRARY_PATH points at Wine/lib (dylib resolution);
#   * WINEMSYNC defaults to 1 (matching patch 0002's inproc_sync backend).
#     An existing WINEMSYNC override takes precedence for diagnostic runs.
# Deliberately does NOT emit WINEDLLOVERRIDES (the app no longer sets it — patch
# 0006's builtin load order handles D3D/Vulkan).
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

# whisky_ncpu — bounded parallelism for make/ninja/cmake/xcodebuild so heavy
# C++26 / LLVM / Wine builds stay responsive and never saturate all cores or
# memory: defaults to the performance-core count (4 on an 8-core M-series Mac,
# else half of hw.ncpu, minimum 2). Override explicitly via WHISKY_BUILD_JOBS.
whisky_ncpu() {
    local jobs="${WHISKY_BUILD_JOBS:-}" total
    if [ -z "$jobs" ]; then
        jobs=$(sysctl -n hw.perflevel0.physicalcpu 2>/dev/null || true)
        if [ -z "$jobs" ] || [ "$jobs" -le 0 ] 2>/dev/null; then
            total=$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
            jobs=$(( total / 2 > 1 ? total / 2 : 2 ))
        fi
    fi
    case "$jobs" in ''|*[!0-9]*|0) echo "ERROR: invalid build parallelism: $jobs" >&2; return 1 ;; esac
    printf '%s\n' "$jobs"
}

# require_tools <tool>... — exit with an error if any named tool is missing from
# PATH. The install hint names the brew formulae for the shared build tools
# (meson/ninja/mingw-w64); every build script needs some subset of these.
require_tools() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || {
            echo "ERROR: $t not found (brew install meson ninja mingw-w64)" >&2
            exit 1
        }
    done
}

# ccache policy. Enabled by DEFAULT — the x86_64 Wine build runs gcc/clang
# under Rosetta (slow), so caching turns an incremental rebuild from tens of
# minutes into seconds. Disable per-build with `WHISKY_CCACHE=0` for the two
# scenarios where a fresh, cache-independent compile matters:
#   * distribution / reproducible release builds (guarantee no cache poisoning);
#   * ruling out a suspected stale-object bug in a hard-to-trace Wine regression.
# NOT a system-wide switch — scoped to one build invocation.
#
# whisky_ccache_on: true when ccache should wrap the compiler. gcc-wrapper builds
# (build-proton-x86.sh, which uses `env -i` so the CCACHE_DISABLE env can't reach
# the compiler) branch on this to pick `ccache gcc` vs plain `gcc`.
whisky_ccache_on() {
    [ "${WHISKY_CCACHE:-1}" != "0" ] && command -v ccache >/dev/null 2>&1
}

# whisky_ccache_guard: for meson/other builds that auto-detect ccache from PATH.
# Honors WHISKY_CCACHE=0 by exporting CCACHE_DISABLE (ccache then passes straight
# through to the real compiler). Call once, after sourcing, before meson runs.
whisky_ccache_guard() {
    if [ "${WHISKY_CCACHE:-1}" = "0" ]; then
        export CCACHE_DISABLE=1
        echo "=== ccache disabled (WHISKY_CCACHE=0) ==="
    fi
}

# whisky_link_probe: fail fast when the active DEVELOPER_DIR cannot link against
# the installed SDK. These can drift apart silently: the DEVELOPER_DIR fallback
# above picks Xcode.app for its fat libxcrun, and an SDK refresh that lands
# without a matching Xcode update leaves Xcode's older ld/tapi unable to parse
# the new TBDs (tapi "malformed file" / "unknown architecture" on arm64e.x1).
# Until configure runs, nothing else notices; meson then reports only "Compiler
# ... cannot compile programs" -- and through a `| tail` pipeline even that
# loses the exit code. One tiny compile+link says it up front. Only for scripts
# that link with Apple tools; mingw-only builds (dxvk, vkd3d-proton) must not
# call this -- they build fine on a machine in this state. Call after the
# PATH exports, so the probe sees the same cc the build will.
whisky_link_probe() {
    local src bin err cc
    cc="$(whisky_clang23_macos_dir)/clang23-macos-x86_64"
    src="$(mktemp)"
    bin="$(mktemp)"
    err="$(mktemp)"
    printf 'int main(void){return 0;}\n' >"$src"
    if ! "$cc" -x c "$src" -o "$bin" 2>"$err"; then
        echo "ERROR: Homebrew Clang 23 ($cc) cannot link against the installed SDK ($DEVELOPER_DIR)." >&2
        echo "The compiler said:" >&2
        sed 's/^/    /' "$err" >&2
        echo "If this is tapi \"malformed file\"/\"unknown architecture\" on a TBD, the SDK was" >&2
        echo "refreshed past the toolchain: update Xcode.app (and/or the CommandLineTools) to match." >&2
        rm -f "$src" "$bin" "$err"
        return 1
    fi
    rm -f "$src" "$bin" "$err"
}

# whisky_clang23_macos_dir — generate Homebrew Clang 23 wrappers for macOS
# targets (x86_64 and arm64) in build/clang23-macos-bin/.
#   - Uses Homebrew LLVM 23 (/opt/homebrew/opt/llvm/bin/clang{,++}) for all C,
#     C++, Objective-C, and Objective-C++ macOS builds.
#   - Always passes -isysroot <active MacOSX.sdk> and -mmacosx-version-min=27.0
#     so SDK headers (including <machine/endian.h> and Metal/Cocoa frameworks)
#     resolve identically to Xcode.
#   - C++ wrappers use Homebrew LLVM 23's own libc++ headers (full C++26
#     support, including std::views::enumerate) while linking against macOS's
#     ABI-compatible /usr/lib/libc++.1.dylib (zero Homebrew runtime dependency).
whisky_clang23_macos_dir() {
    local arm_prefix llvm_bin sdk out_dir
    arm_prefix="$(brew --prefix)"
    llvm_bin="$arm_prefix/opt/llvm/bin"
    [ -x "$llvm_bin/clang" ] && [ -x "$llvm_bin/clang++" ] || {
        echo "ERROR: Homebrew LLVM 23 clang not found at $llvm_bin (brew install llvm)." >&2
        return 1
    }
    sdk="$(xcrun --show-sdk-path)"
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

# whisky_llvm_mingw_dir — return the bin directory of our pure LLVM 23 Windows
# PE cross-toolchain (Clang 23 + LLD 23 + compiler-rt + libunwind + libc++,
# UCRT, Win32 threads) built by scripts/build-llvm-mingw.sh into
# vendor/llvm-mingw23/.
whisky_llvm_mingw_dir() {
    local prefix="$PROJECT_DIR/vendor/llvm-mingw23"
    if [ ! -f "$prefix/.built" ] || [ ! -x "$prefix/bin/x86_64-w64-mingw32-clang" ] || [ ! -x "$prefix/bin/i686-w64-mingw32-clang" ]; then
        echo "ERROR: pure LLVM 23 Windows PE toolchain not built at $prefix." >&2
        echo "       Run 'make llvm-mingw' (or scripts/build-llvm-mingw.sh) first." >&2
        return 1
    fi
    printf '%s\n' "$prefix/bin"
}

# --- x86_64 Wine configure/toolchain (shared by the two Wine builds) ----------
# build-proton-x86.sh (the shipping Proton build) and build-msync-tests.sh (the
# msync test-PE build) reconfigure the SAME vendor/proton-wine/build tree with an
# identical env/toolchain clean room and an identical configure flag list — the
# ONLY difference is that proton passes --disable-tests and the test build does
# not. These helpers own that shared block so the two can never drift; each is
# pure (echoes a value, no side effects) except wine_configure, which cds + runs
# configure. Callers still keep their own ARM_BREW_PREFIX/CLEAN_PATH where they
# need them for OTHER steps (the make PATH, strip).

# wine_clean_path — echo the PATH for the x86_64 Wine configure+make. Our pure
# LLVM 23 PE toolchain leads so --with-mingw=llvm-mingw resolves our Clang 23 +
# LLD 23 + LLVM binutils wrappers ahead of any Homebrew GCC mingw-w64 binaries.
# bison is keg-only (macOS ships an old one) so its keg bin follows; build tools
# otherwise come from the ARM64 brew, then the system dirs.
wine_clean_path() {
    local arm_prefix llvm_mingw_bin
    arm_prefix="$(brew --prefix)"
    llvm_mingw_bin="$(whisky_llvm_mingw_dir)"
    echo "$llvm_mingw_bin:$arm_prefix/opt/bison/bin:$arm_prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin"
}

# wine_cc_cmd / wine_cxx_cmd — echo the C/C++ compiler command for the x86_64
# Wine Unix build (Homebrew Clang 23 targeting x86_64 macOS 27), wrapped in
# ccache when whisky_ccache_on (the default).
wine_cc_cmd() {
    local cc
    cc="$(whisky_clang23_macos_dir)/clang23-macos-x86_64"
    if whisky_ccache_on; then echo "ccache $cc -std=gnu23"; else echo "$cc -std=gnu23"; fi
}
wine_cxx_cmd() {
    local cxx
    cxx="$(whisky_clang23_macos_dir)/clangxx23-macos-x86_64"
    if whisky_ccache_on; then echo "ccache $cxx -std=gnu++26"; else echo "$cxx -std=gnu++26"; fi
}

# wine_configure <build_dir> [extra_configure_flags...] — cd into build_dir and
# run Wine's ../configure for the x86_64/Rosetta build inside an `env -i` clean
# room. The env/toolchain block and the flag list are IDENTICAL for both callers;
# the extra flags are the only divergence (proton passes --disable-tests, the
# msync test build passes none).
# NOTE: cds into build_dir; the cwd persists to the caller's subsequent `make`.
wine_configure() {
    local build_dir="$1"; shift
    local arm_prefix clean_path cc_cmd cxx_cmd
    arm_prefix="$(brew --prefix)"
    clean_path="$(wine_clean_path)"
    cc_cmd="$(wine_cc_cmd)"
    cxx_cmd="$(wine_cxx_cmd)"
    local unix_cflags i386_pe_cflags x86_64_pe_cflags flags_sig flags_stamp
    # Rosetta 2 (macOS 27+) supports x86-64-v3 (SSE4.2, POPCNT, CX16, AVX/AVX2,
    # FMA, BMI1/2, F16C). Keep -mprefer-vector-width=128 to match ARM64 NEON
    # width and -fno-omit-frame-pointer on the unix side so sample(1) stacks
    # stay readable at -O2. On the 32-bit PE side, -mfpmath=sse eliminates x87
    # scalar float codegen (which Rosetta 2 emulates in software, ~30-50x slower
    # than ARM64 FP); Clang handles 32-byte dynamic stack realignment natively.
    unix_cflags="-O2 -fno-omit-frame-pointer -ftrivial-auto-var-init=zero $WHISKY_X86_64_ARCH_FLAGS -I$X86_DEPS/include -I$X86_DEPS/include/freetype2"
    i386_pe_cflags="-g -O2 -ftrivial-auto-var-init=zero $WHISKY_I386_ARCH_FLAGS"
    x86_64_pe_cflags="-g -O2 -ftrivial-auto-var-init=zero $WHISKY_X86_64_ARCH_FLAGS"
    if [ "${WHISKY_WINE_UBSAN_TRAP:-0}" = "1" ]; then
        unix_cflags="$unix_cflags -fsanitize=undefined -fsanitize-trap=undefined"
        i386_pe_cflags="$i386_pe_cflags -fsanitize=undefined -fsanitize-trap=undefined"
        x86_64_pe_cflags="$x86_64_pe_cflags -fsanitize=undefined -fsanitize-trap=undefined"
    fi
    flags_sig="tc=clang23+llvm-mingw23|unix=${unix_cflags}|i386=${i386_pe_cflags}|x86_64=${x86_64_pe_cflags}"
    flags_stamp="$build_dir/.whisky-cflags"
    if [ -f "$build_dir/Makefile" ] && [ "$(cat "$flags_stamp" 2>/dev/null || true)" != "$flags_sig" ]; then
        echo "=== Wine toolchain/flags changed; wiping stale build tree ($build_dir) ==="
        rm -rf "$build_dir"
        mkdir -p "$build_dir"
    fi
    if whisky_ccache_on; then
        echo "=== Using ccache (WHISKY_CCACHE=0 to disable) ==="
    fi
    cd "$build_dir" || return 1
    arch -x86_64 env -i \
        HOME="$HOME" \
        TMPDIR="${TMPDIR:-/private/tmp}" \
        PATH="$clean_path" \
        DEVELOPER_DIR="$DEVELOPER_DIR" \
        MACOSX_DEPLOYMENT_TARGET="$WHISKY_MACOS_DEPLOYMENT_TARGET" \
        WHISKY_CCACHE="${WHISKY_CCACHE:-1}" \
        CC="$cc_cmd" \
        CXX="$cxx_cmd" \
        PKG_CONFIG="$arm_prefix/bin/pkg-config" \
        PKG_CONFIG_PATH="$X86_DEPS/lib/pkgconfig:$X86_DEPS/share/pkgconfig:$PROJECT_DIR/vendor/ffmpeg-x86/lib/pkgconfig:$PROJECT_DIR/vendor/gstreamer-x86/lib/pkgconfig" \
        PKG_CONFIG_LIBDIR="$X86_DEPS/lib/pkgconfig:$X86_DEPS/share/pkgconfig:$PROJECT_DIR/vendor/ffmpeg-x86/lib/pkgconfig:$PROJECT_DIR/vendor/gstreamer-x86/lib/pkgconfig" \
        SDL2_CFLAGS="-I$X86_DEPS/include/SDL2 -D_THREAD_SAFE" \
        SDL2_LIBS="-L$X86_DEPS/lib -lSDL2" \
        LDFLAGS="-L$X86_DEPS/lib" \
        CFLAGS="$unix_cflags" \
        CXXFLAGS="$unix_cflags" \
        i386_CFLAGS="$i386_pe_cflags" \
        x86_64_CFLAGS="$x86_64_pe_cflags" \
        CPPFLAGS="-I$X86_DEPS/include -I$X86_DEPS/include/freetype2" \
        ../configure \
            --enable-archs=i386,x86_64 \
            --with-mingw=llvm-mingw \
            --with-vulkan \
            `# wmvcore's IWMSyncReader lives in dlls/winegstreamer on wg_parser;` \
            `# without it a game playing a WMV dies on the delay-load. Asked for` \
            `# explicitly, not left to autodetect: configure hard-errors when it` \
            `# is requested and missing, which is the failure we want -- the` \
            `# alternative is a Wine that silently cannot play video.` \
            `# Built by scripts/build-gstreamer-x86.sh into vendor/gstreamer-x86.` \
            --with-gstreamer \
            "$@" \
            --disable-win16 \
            --disable-winebth.sys \
            --disable-clock \
            --disable-eject \
            --disable-msinfo32 \
            --disable-oleview \
            --disable-progman \
            --disable-tabtip \
            --disable-uninstaller \
            --disable-view \
            --disable-whoami \
            --disable-winefile \
            --disable-winemine \
            --disable-winver \
            --disable-write \
            --disable-wusa \
            --disable-light.msstyles \
            --disable-wordpad \
            --disable-notepad \
            --disable-winhlp32 \
            --disable-hh \
            --disable-iexplore \
            --disable-taskmgr \
            --disable-twain_32 \
            --disable-twaindsm \
            --disable-wiaservc \
            --disable-printui \
            --disable-spoolsv \
            --disable-odbc32 \
            --disable-odbcbcp \
            --disable-odbccp32 \
            --disable-odbccu32 \
            --without-x \
            --without-wayland \
            --without-opencl \
            --without-alsa \
            --without-oss \
            --without-pulse \
            --without-dbus \
            --without-inotify \
            --without-udev \
            --without-capi \
            --without-sane \
            --without-netapi \
            --without-fontconfig \
            --without-cups \
            --without-krb5 \
            --without-gssapi \
            --without-pcap \
            --without-pcsclite
    printf '%s\n' "$flags_sig" > "$flags_stamp"
}

# The build-tree prefixes whose libraries get copied into Wine/lib. Scope for
# relocate_to_rpath below, and it must stay this narrow: rewriting a reference
# into anything else under PROJECT_DIR to @rpath/<leaf> points it at a library
# nothing bundles. Only relocate dependencies we actually copy; an external
# Homebrew library rewritten to @rpath would otherwise become unresolvable.
# One per line, and every reader consumes it with `while IFS= read -r`: joined
# with spaces and word-split by $(...) it breaks on a checkout path containing a
# space -- "/Users/me/My Code/Whisky/vendor/..." becomes the tokens
# "/Users/me/My" and "Code/Whisky/vendor/...", and the first one prefix-matches
# everything under the home directory, including the brew keg this scope exists
# to exclude. That is the breakage above, reintroduced by a quoting bug.
bundled_prefixes() {
    printf '%s\n' "$PROJECT_DIR/vendor/gstreamer-x86/" "$PROJECT_DIR/vendor/ffmpeg-x86/" "$X86_DEPS/"
}

# Point one Mach-O at the copies bundled in Wine/lib instead of the build tree:
#
#   - LC_LOAD_DYLIB absolute paths under a bundled prefix -> @rpath/<leaf>.
#     An rpath only helps a leafname reference; a library linked by absolute
#     path ignores it and resolves only on the machine that built it. FFmpeg
#     bakes its --prefix into LC_ID_DYLIB, so libgstlibav carries
#     vendor/ffmpeg-x86 paths -- hence both prefixes, not just GStreamer's.
#   - LC_RPATH entries into the build tree, deleted. A dependency can be a
#     clean @rpath/libfoo.dylib and still resolve to vendor/, because the
#     linker recorded its -L paths as LC_RPATH: winegstreamer.so carried
#     vendor/gstreamer-x86/lib ahead of @loader_path/../.., so the bundled copy
#     was never reached and the process ended up with two libgstreamers and two
#     GType systems. `otool -L` shows none of this -- it lists LC_LOAD_DYLIB
#     only. Use `otool -l | grep LC_RPATH`.
#
# Both parses use sed, not `awk '{print $2}'`: otool splits on whitespace, so a
# path containing a space yields a fragment, install_name_tool silently no-ops
# under `|| true`, and the install keeps its build-tree paths with no error.
#
# Prefix matching is a `case` glob, not grep: it anchors at the start (a grep
# would also match a prefix appearing mid-path) and needs no regex escaping for
# a checkout path containing [, \ or |.
# Does this Mach-O still point into a bundled build-tree prefix, by any of the
# three tables? The gate for the loops below -- a file with no such reference
# needs no rewriting, and adding an rpath to it is pure noise.
has_bundled_ref() {
    local f="$1" p
    while IFS= read -r p; do
        otool -l "$f" 2>/dev/null | grep -qF "$p" && return 0
    done < <(bundled_prefixes)
    return 1
}

relocate_to_rpath() {
    local f="$1" dep rp p id
    local prefixes=()
    while IFS= read -r p; do prefixes+=("$p"); done < <(bundled_prefixes)
    # LC_ID_DYLIB first: it is the library's own recorded path, `-change` does
    # not touch it, and leaving it in the build tree makes dyld load THAT copy
    # for anything resolving by it -- two libgstreamers in one process, two
    # plugin registries, and "no such element factory decodebin" for a plugin
    # that registered in the other one. FFmpeg bakes its --prefix in here, so
    # the libav* copies need it as much as GStreamer's own.
    id=$(otool -D "$f" 2>/dev/null | tail -n +2)
    for p in "${prefixes[@]}"; do
        case "$id" in "$p"*)
            install_name_tool -id "@rpath/$(basename "$id")" "$f" 2>/dev/null || true ;;
        esac
    done
    otool -L "$f" 2>/dev/null | tail -n +2 \
        | sed -n 's|^	\(.*\) (compatibility.*|\1|p' | while read -r dep; do
        for p in "${prefixes[@]}"; do
            case "$dep" in "$p"*)
                install_name_tool -change "$dep" "@rpath/$(basename "$dep")" "$f" 2>/dev/null || true ;;
            esac
        done
    done
    otool -l "$f" 2>/dev/null \
        | sed -n 's|^ *path \(.*\) (offset.*|\1|p' | while read -r rp; do
        for p in "${prefixes[@]}"; do
            case "$rp" in "$p"*)
                install_name_tool -delete_rpath "$rp" "$f" 2>/dev/null || true ;;
            esac
        done
    done
}

# Pre-warm Rosetta 2's AOT cache (/var/db/oah) for x86_64 Mach-O modules at
# their final installed paths. Rosetta keys its cache on vnode identity
# (inode + mtime), so every fresh `cp` invalidates it; without warming here,
# the first Wine child process to dlopen a large module (such as Mullion's
# winemetal.so during Steam's GpuTopology query) blocks in oahd and exceeds
# Steam's child-process query timeout.
prewarm_rosetta_aot() {
    [ "$(uname -m)" = "arm64" ] || return 0
    [ "$#" -gt 0 ] || return 0
    local existing=() f tmpdir helper
    for f in "$@"; do
        [ -f "$f" ] && existing+=("$f")
    done
    [ "${#existing[@]}" -gt 0 ] || return 0
    tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/whisky-rosetta-warm.XXXXXX")"
    helper="$tmpdir/warm"
    cat > "$tmpdir/warm.c" <<'EOF'
#include <dlfcn.h>
int main(int argc, char **argv) {
    for (int i = 1; i < argc; ++i) {
        void *h = dlopen(argv[i], RTLD_LAZY);
        if (h) dlclose(h);
    }
    return 0;
}
EOF
    if "$(whisky_clang23_macos_dir)/clang23-macos-x86_64" -std=gnu23 -O2 "$tmpdir/warm.c" -o "$helper" 2>/dev/null; then
        echo "=== Pre-warming Rosetta AOT cache (${#existing[@]} module(s)) ==="
        DYLD_FALLBACK_LIBRARY_PATH="$INSTALL_DIR/Wine/lib" \
            arch -x86_64 "$helper" "${existing[@]}" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmpdir"
}
