#!/bin/bash
set -e

source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$PROJECT_DIR/scripts/lib/mullion.sh"
check_mullion_source
mullion_llvm_prefix >/dev/null  # catch a missing/wrong-architecture LLVM before the long Wine build
whisky_link_probe   # fail fast if DEVELOPER_DIR cannot link the installed SDK
WINE_SRC="$PROJECT_DIR/vendor/proton-wine"
BUILD_DIR="$WINE_SRC/build"

echo "=== Building Proton (proton-wine) x86_64 from $WINE_SRC ==="

# ValveSoftware/wine bleeding-edge base: a47c73f52fd7b2efafc1c560710f3a5099ae51e0.
# Bootstrap vendor/proton-wine from https://codeload.github.com/ValveSoftware/wine/tar.gz/<base>.
# Commit the extracted source before applying patches. Reset mode discards local source edits and keeps build/.
apply_patches "$WINE_SRC" "$PROJECT_DIR/patches/proton-wine" Wine reset

# Keep only Wine locale resources matching Steam's supported languages (27 of 49 .po files).
# Steam and games bundle their own UI localizations; Wine's .po files only populate Wine's
# built-in Win32 dialog resources duplicated into both x86_64-windows and i386-windows DLLs.
STEAM_WINE_PO=(
    bg.po cs.po da.po de.po el.po en.po en_US.po es.po fi.po fr.po
    hu.po it.po ja.po ko.po nb_NO.po nl.po pl.po pt_BR.po pt_PT.po
    ro.po ru.po sv.po th.po tr.po uk.po zh_CN.po zh_TW.po
)
{
    echo 'SOURCES = \'
    for ((i = 0; i < ${#STEAM_WINE_PO[@]}; i++)); do
        if [ "$i" -lt $((${#STEAM_WINE_PO[@]} - 1)) ]; then
            printf '\t%s \\\n' "${STEAM_WINE_PO[$i]}"
        else
            printf '\t%s\n' "${STEAM_WINE_PO[$i]}"
        fi
    done
} > "$WINE_SRC/po/Makefile.in"

for t in autoreconf python3 perl; do
    command -v "$t" >/dev/null 2>&1 || {
        echo "ERROR: $t not found (brew install autoconf; python3/perl ship with macOS/brew)" >&2
        exit 1
    }
done

# Regenerate protocol, Vulkan and configure inputs from the patched sources.
echo "=== Regenerating Wine build inputs (generator bootstrap) ==="
rm -f "$WINE_SRC/configure"
( cd "$WINE_SRC" && \
    tools/make_requests && \
    python3 dlls/winevulkan/make_vulkan && \
    tools/make_specfiles && \
    autoreconf -f )

if [ ! -f "$X86_DEPS/.built" ]; then
    echo "ERROR: x86_64 libraries not found in $X86_DEPS. Run 'make x86-deps' first."
    exit 1
fi

# Keep the build tree for incremental builds. make clean-proton removes it.
mkdir -p "$BUILD_DIR"

# CLEAN_PATH is also needed for the make step below (env -i wipes PATH).
CLEAN_PATH="$(wine_clean_path)"

echo "=== Configuring Wine (x86_64) ==="
# Drop Wine's generic USB passthrough and camera-capture backends. Xbox and
# other SDL controllers stay enabled through winebus.sys; they do not use
# libusb/wineusb.sys.
PROTON_EXTRA_FLAGS=(--disable-tests --disable-winedbg --without-usb --without-v4l2 --without-gphoto)
wine_configure "$BUILD_DIR" "${PROTON_EXTRA_FLAGS[@]}"

NCPU=$(whisky_ncpu)
echo "=== Building C++26 runtime/media engine & x87-jit via CMake ==="
CMAKE_BUILD_DIR="$PROJECT_DIR/build/cmake"
if [ ! -f "$CMAKE_BUILD_DIR/build.ninja" ]; then
    cmake --preset default -S "$PROJECT_DIR"
fi
cmake --build "$CMAKE_BUILD_DIR" --target flagon-media flagon-wmqueue x87-jit -j "$NCPU"

# Wine's makedep does not track UNIX_LIBS or EXTRADLLFLAGS static archives as
# prerequisites; invalidate winedmo.so / wmvcore.dll whenever our C++26 .a
# libraries are newer so incremental Wine builds never silently ship stale code.
MEDIA_LIB="$PROJECT_DIR/runtime/media/build/libflagon_media.a"
FFMPEG_LIB="$PROJECT_DIR/vendor/ffmpeg-x86/lib/libavcodec.dylib"
WMQ_32="$PROJECT_DIR/runtime/media/build/libflagon_wmqueue-i386.a"
WMQ_64="$PROJECT_DIR/runtime/media/build/libflagon_wmqueue-x86_64.a"
if [ "$MEDIA_LIB" -nt "$BUILD_DIR/dlls/winedmo/winedmo.so" ] || [ "$FFMPEG_LIB" -nt "$BUILD_DIR/dlls/winedmo/winedmo.so" ]; then
    rm -f "$BUILD_DIR/dlls/winedmo/winedmo.so"
fi
[ "$WMQ_32" -nt "$BUILD_DIR/dlls/wmvcore/i386-windows/wmvcore.dll" ] && rm -f "$BUILD_DIR/dlls/wmvcore/i386-windows/wmvcore.dll"
[ "$WMQ_64" -nt "$BUILD_DIR/dlls/wmvcore/x86_64-windows/wmvcore.dll" ] && rm -f "$BUILD_DIR/dlls/wmvcore/x86_64-windows/wmvcore.dll"

echo "=== Building Wine (x86_64) with $NCPU cores ==="
arch -x86_64 env -i \
    HOME="$HOME" \
    TMPDIR="${TMPDIR:-/private/tmp}" \
    PATH="$CLEAN_PATH" \
    DEVELOPER_DIR="$DEVELOPER_DIR" \
    MACOSX_DEPLOYMENT_TARGET="$WHISKY_MACOS_DEPLOYMENT_TARGET" \
    WHISKY_CCACHE="${WHISKY_CCACHE:-1}" \
    make -j"$NCPU"

echo "=== Installing to $INSTALL_DIR ==="
mkdir -p "$INSTALL_DIR"
TMPINSTALL=$(mktemp -d)
WINE_STAGE=$(mktemp -d "$INSTALL_DIR/.Wine-stage.XXXXXX")
VERSION_STAGE="$INSTALL_DIR/.WhiskyWineVersion.plist.$$"
cleanup_install() {
    rm -rf "$TMPINSTALL" "$VERSION_STAGE"
    [ -z "$WINE_STAGE" ] || rm -rf "$WINE_STAGE"
}
trap cleanup_install EXIT
arch -x86_64 env \
    PATH="$CLEAN_PATH" \
    DEVELOPER_DIR="$DEVELOPER_DIR" \
    MACOSX_DEPLOYMENT_TARGET="$WHISKY_MACOS_DEPLOYMENT_TARGET" \
    WHISKY_CCACHE="${WHISKY_CCACHE:-1}" \
    make install DESTDIR="$TMPINSTALL"

WINE_INSTALL_BIN=$(find "$TMPINSTALL" -name "wine" -type f | head -1)
WINE_INSTALL_ROOT=$(dirname "$(dirname "$WINE_INSTALL_BIN")")

# Trim development files and strip PE debug sections.
find "$WINE_INSTALL_ROOT/lib/wine" -name '*.a' -delete
rm -rf "$WINE_INSTALL_ROOT/share/man"
echo "=== Stripping PE debug info ==="
MINGW_STRIP="$(whisky_llvm_mingw_dir)/llvm-strip"
find "$WINE_INSTALL_ROOT/lib/wine" \( -name '*.dll' -o -name '*.exe' \
    -o -name '*.sys' -o -name '*.cpl' -o -name '*.ocx' -o -name '*.acm' \
    -o -name '*.drv' -o -name '*.ax' -o -name '*.com' \) \
    -exec "$MINGW_STRIP" --strip-unneeded {} +

cp -R "$WINE_INSTALL_ROOT/bin" "$WINE_STAGE/"
cp -R "$WINE_INSTALL_ROOT/lib" "$WINE_STAGE/"
cp -R "$WINE_INSTALL_ROOT/share" "$WINE_STAGE/"

# Restore DXVK's D3D8/9 DLLs after Wine installs its builtins. Stamp each installed DLL
# so wineboot can mirror it into a bottle.
DXVK_SRC_DIR="$PROJECT_DIR/vendor/dxvk"
if [ -f "$DXVK_SRC_DIR/build.w64/src/d3d9/d3d9.dll" ]; then
    echo "=== Restoring DXVK builtins over wined3d (proton install clobbered them) ==="
    for dxvk_pair in "build.w64:x86_64-windows" "build.w32:i386-windows"; do
        dxvk_bdir="${dxvk_pair%%:*}"; dxvk_arch="${dxvk_pair##*:}"
        # Same list as DXVK_DLLS in build-dxvk.sh.
        for dxvk_dll in d3d9/d3d9.dll d3d8/d3d8.dll; do
            dxvk_src="$DXVK_SRC_DIR/$dxvk_bdir/src/$dxvk_dll"
            [ -f "$dxvk_src" ] || continue
            cp "$dxvk_src" "$WINE_STAGE/lib/wine/$dxvk_arch/${dxvk_dll##*/}"
            mark_wine_builtin "$WINE_STAGE/lib/wine/$dxvk_arch/${dxvk_dll##*/}"
        done
    done
    echo "DXVK restored: d3d9/d3d8 (x86_64 + i386)"
fi

# Restore the Mullion builtins after Wine installs its Direct3D DLLs.
# Meson already strips and signs these in vendor/mullion-install-x86_64.
MULLION_STAGE="$PROJECT_DIR/vendor/mullion-install-x86_64"
if [ -d "$MULLION_STAGE/x86_64-windows" ] && [ -d "$MULLION_STAGE/x86_64-unix" ]; then
    echo "=== Restoring Mullion builtins over Wine's Direct3D implementation ==="
    cp "$MULLION_STAGE/x86_64-windows/"*.dll "$WINE_STAGE/lib/wine/x86_64-windows/"
    cp "$MULLION_STAGE/x86_64-unix/winemetal.so" "$WINE_STAGE/lib/wine/x86_64-unix/winemetal.so"
fi

# Preserve versioned dylib symlinks when bundling runtime dependencies.
echo "=== Bundling runtime dylibs ==="
cp -R "$X86_DEPS/lib/"*.dylib "$WINE_STAGE/lib/"
# Minimal x86_64 FFmpeg for winedmo (built by build-ffmpeg-x86.sh)
cp -Rn "$PROJECT_DIR/vendor/ffmpeg-x86/lib/"*.dylib "$WINE_STAGE/lib/" 2>/dev/null || true

# Relocate bundled FFmpeg and x86-deps libraries against Wine/lib.
for f in "$WINE_STAGE/lib/"*.dylib; do
    [ -f "$f" ] || continue
    # Patch real files once. install_name_tool follows symlinks.
    [ -L "$f" ] && continue
    has_bundled_ref "$f" || continue
    install_name_tool -add_rpath '@loader_path' "$f" 2>/dev/null || true
    relocate_to_rpath "$f"
done

# Assert GStreamer / GLib / winegstreamer are completely absent from the staged runtime.
if find "$WINE_STAGE" \( -name 'winegstreamer*' -o -name 'libgst*' -o -name 'libglib*' -o -name 'libgio*' \) | grep -q .; then
    echo "ERROR: unexpected GStreamer/GLib artifacts found in $WINE_STAGE" >&2
    find "$WINE_STAGE" \( -name 'winegstreamer*' -o -name 'libgst*' -o -name 'libglib*' -o -name 'libgio*' \) >&2
    exit 1
fi

# Install the Khronos loader under both names that winevulkan can request so either resolves KosmicKrisp.
KK_DYLIB="$PROJECT_DIR/vendor/kosmickrisp/libvulkan_kosmickrisp.dylib"
if [ -f "$KK_DYLIB" ]; then
    echo "=== Asserting KosmicKrisp Vulkan loader swap ==="
    rm -f "$WINE_STAGE/lib/libMoltenVK.dylib.mvk-stock" \
          "$WINE_STAGE/lib/libMoltenVK.dylib.orig"
    # cp -L resolves the libvulkan.1 -> libvulkan.1.x.y symlink to a real file
    # (the bundling above may have left symlinks; replace with the loader).
    for name in libMoltenVK.dylib libvulkan.1.dylib; do
        rm -f "$WINE_STAGE/lib/$name"
        cp -L "$X86_DEPS/lib/libvulkan.1.dylib" "$WINE_STAGE/lib/$name"
        # After the relocation loop above, so these copies need their own pass.
        relocate_to_rpath "$WINE_STAGE/lib/$name"
    done

    # ICD manifest so the loader finds the KosmicKrisp driver.
    ICD_DIR="$HOME/.local/share/vulkan/icd.d"
    mkdir -p "$ICD_DIR"
    cp "$PROJECT_DIR/vendor/kosmickrisp/kosmickrisp_icd.x86_64.json" \
       "$ICD_DIR/kosmickrisp_icd.x86_64.json"
    echo "KosmicKrisp loader installed as libMoltenVK.dylib + libvulkan.1.dylib"
fi

# Wine's x86_64-unix .so modules dlopen bundled dylibs by leaf name (e.g.
# "libfreetype.6.dylib"); dyld won't find them in Wine/lib/ unless an rpath
# points there. Each .so already has @loader_path/ (its own dir); add ../..
# so the search reaches Wine/lib/.
echo "=== Patching rpaths on Wine unix modules ==="
for so in "$WINE_STAGE/lib/wine/x86_64-unix/"*.so; do
    install_name_tool -add_rpath '@loader_path/../..' "$so" 2>/dev/null || true
    relocate_to_rpath "$so"
done

# On macOS 26, Wine's auto-detect of the graphics driver via explorer's
# desktop GUID does not work reliably and new bottles end up with no
# display driver loaded (winecfg/etc. silently never show a window).
# Patch wine.inf so wineboot writes the driver explicitly into HKLM
# when initialising the prefix.
echo "=== Patching wine.inf to set Graphics driver = mac ==="
WINE_INF="$WINE_STAGE/share/wine/wine.inf"
if ! grep -q '^\[Drivers\]' "$WINE_INF"; then
    # Append the new section and reference it from [BaseInstall]'s AddReg list.
    cat >> "$WINE_INF" <<'INFEOF'

[Drivers]
HKLM,Software\Wine\Drivers,Graphics,,"mac"
INFEOF
    # Insert "Drivers,\" into the BaseInstall AddReg list, after the
    # "AddReg=\" line that opens it.
    awk '
        /^\[BaseInstall\]/ { in_base = 1 }
        /^\[/ && !/^\[BaseInstall\]/ { in_base = 0 }
        in_base && /^AddReg=\\$/ { print; print "    Drivers,\\"; next }
        { print }
    ' "$WINE_INF" > "$WINE_INF.new" && mv "$WINE_INF.new" "$WINE_INF"
fi

# Build wineserver as native arm64 using Homebrew Clang 23: it is an
# independent daemon that executes no x86 Windows code and communicates with
# Rosetta x86_64 wine64 clients over LP64 little-endian Unix sockets / shared
# memory (patch 0003 advertises AMD64).
echo "=== Building native arm64 wineserver (Clang 23) ==="
WS_OBJ="$WINE_SRC/build/server-arm64"
rm -rf "$WS_OBJ" && mkdir -p "$WS_OBJ"
WS_CC="$(whisky_clang23_macos_dir)/clang23-macos-arm64"
WS_CFLAGS="-std=gnu23 -O2 -flto=thin -ftrivial-auto-var-init=zero"
WS_LDFLAGS="-flto=thin"
WS_PREFIX=()
if whisky_ccache_on; then WS_PREFIX=(ccache); fi
for f in "$WINE_SRC"/server/*.c; do
    base=$(basename "$f" .c)
    "${WS_PREFIX[@]}" "$WS_CC" $WS_CFLAGS -c -o "$WS_OBJ/${base}.o" "$f" \
        -I"$WINE_SRC/build/server" -I"$WINE_SRC/server" \
        -I"$WINE_SRC/build/include" -I"$WINE_SRC/include" \
        -D__WINESRC__ -DWINE_UNIX_LIB \
        -DBINDIR='"/usr/local/bin"' -DDATADIR='"/usr/local/share"' \
        -fvisibility=hidden -fno-stack-protector -fno-strict-aliasing
done
"$WS_CC" $WS_LDFLAGS -o "$WINE_STAGE/bin/wineserver" "$WS_OBJ"/*.o
rm -rf "$WS_OBJ"

# Remove Wine SDK/build-time tools not used at runtime
rm -f "$WINE_STAGE/bin/"{widl,winebuild,winecpp,winedump,wineg++,winegcc,winemaker,wmc,wrc,function_grep.pl}

# Create wine64 symlink for Whisky compatibility
cd "$WINE_STAGE/bin"
[ ! -f wine64 ] && ln -s wine wine64

# Install standalone C++26 x87-to-SSE2 runtime accelerator DLL (i386, built by CMake above)
cp "$CMAKE_BUILD_DIR/runtime/x87-jit/whisky_x87jit.dll" "$WINE_STAGE/lib/wine/i386-windows/whisky_x87jit.dll"

# Create a minimal Game.app bundle around the Wine loader so macOS gamepolicyd
# automatically enables Game Mode when games launched via Steam/platforms enter
# fullscreen, while keeping Flagon.app as public.app-category.utilities and
# bin/wine64 as a non-game launcher for utilities/non-game apps.
echo "=== Creating Game.app bundle for macOS Game Mode ==="
GAME_APP="$WINE_STAGE/Game.app"
mkdir -p "$GAME_APP/Contents/MacOS"
cp "$WINE_STAGE/lib/wine/x86_64-unix/wine" "$GAME_APP/Contents/MacOS/wine"
cat > "$GAME_APP/Contents/Info.plist" <<'GAMEPLISTEOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>wine</string>
	<key>CFBundleIdentifier</key>
	<string>dev.cyyever.Flagon.wine-game</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Flagon Game</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.games</string>
	<key>LSSupportsGameMode</key>
	<true/>
	<key>LSUIElement</key>
	<string>1</string>
	<key>NSPrincipalClass</key>
	<string>WineApplication</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
GAMEPLISTEOF

"$PROJECT_DIR/scripts/sign-wine.sh" "$WINE_STAGE"

# Use VERSION for the plist. Shallow or tarball-based checkouts may lack the matching Wine tags.
WINE_VER=$(sed -n 's/^Wine version //p' "$WINE_SRC/VERSION" 2>/dev/null)
[ -n "$WINE_VER" ] ||
    WINE_VER=$("$WINE_STAGE/bin/wine64" --version 2>&1 | sed 's/^wine-//; s/-.*$//')
MAJOR=$(echo "$WINE_VER" | cut -d. -f1)
MINOR=$(echo "$WINE_VER" | cut -d. -f2)
PATCH=$(echo "$WINE_VER" | cut -d. -f3)
PATCH=${PATCH:-0}

# Record the same patch digest as the app so a bottle can identify its Wine build.
PATCH_DIGEST=$(cat "$PROJECT_DIR"/patches/proton-wine/*.patch 2>/dev/null | shasum -a 256 | cut -c1-16)

cat > "$VERSION_STAGE" << PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>version</key>
	<dict>
		<key>major</key>
		<integer>$MAJOR</integer>
		<key>minor</key>
		<integer>$MINOR</integer>
		<key>patch</key>
		<integer>$PATCH</integer>
		<key>preRelease</key>
		<string></string>
		<key>build</key>
		<string>0</string>
	</dict>
	<key>patchSeriesDigest</key>
	<string>$PATCH_DIGEST</string>
</dict>
</plist>
PLISTEOF

 # Replace only after the complete Wine tree and its metadata have been assembled.
rm -rf "$INSTALL_DIR/Wine"
mv "$WINE_STAGE" "$INSTALL_DIR/Wine"
WINE_STAGE=""
mv "$VERSION_STAGE" "$INSTALL_DIR/WhiskyWineVersion.plist"

prewarm_rosetta_aot \
    "$INSTALL_DIR/Wine/lib/wine/x86_64-unix/ntdll.so" \
    "$INSTALL_DIR/Wine/lib/wine/x86_64-unix/win32u.so" \
    "$INSTALL_DIR/Wine/lib/wine/x86_64-unix/winemac.so" \
    "$INSTALL_DIR/Wine/lib/wine/x86_64-unix/winevulkan.so" \
    "$INSTALL_DIR/Wine/lib/wine/x86_64-unix/winemetal.so" \
    "$KK_DYLIB"

echo "=== Done! ==="
echo "Wine version: $WINE_VER"
echo "Installed to: $INSTALL_DIR"
file "$INSTALL_DIR/Wine/bin/wine64"
file "$INSTALL_DIR/Wine/bin/wineserver"
