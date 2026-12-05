#!/bin/bash
set -euo pipefail

# Assemble Flagon.app bundle using standard macOS CLI tools only (zero Xcode dependency):
#   - /usr/bin/iconutil  (AppIcon.icns from PNG iconset)
#   - jq + /usr/bin/plutil (Localizable.xcstrings -> <lang>.lproj/Localizable.strings)
#   - /usr/libexec/PlistBuddy (FlagonBuildSHA, FlagonBuildDate, FlagonWinePatchDigest)
#   - /usr/bin/codesign  (ad-hoc signature with Flagon.entitlements)

if [ "$#" -ne 4 ]; then
    echo "Usage: $0 <repo-root> <binary-path> <configured-info-plist> <out-app-bundle>" >&2
    exit 1
fi

REPO_ROOT="$1"
BIN_PATH="$2"
INFO_PLIST_SRC="$3"
APP_BUNDLE="$4"

CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"
FLAGON_RES="$REPO_ROOT/Flagon/Resources"
APPICONSET="$FLAGON_RES/Assets.xcassets/AppIcon.appiconset"

mkdir -p "$MACOS_DIR" "$RES_DIR"

# 1. Executable + PkgInfo
cp -f "$BIN_PATH" "$MACOS_DIR/Flagon"
chmod +x "$MACOS_DIR/Flagon"
printf 'APPL????' > "$CONTENTS/PkgInfo"

# 2. Pack AppIcon.icns directly from PNGs (standard Apple ICNS v2 PNG chunks;
#    100% hermetic, zero iconutil/actool/Xcode dependency)
write_be32() {
    local v="$1"
    printf "\\$(printf '%03o' $(( (v >> 24) & 255 )))\\$(printf '%03o' $(( (v >> 16) & 255 )))\\$(printf '%03o' $(( (v >> 8) & 255 )))\\$(printf '%03o' $(( v & 255 )))"
}
ICNS_BODY="$(dirname "$APP_BUNDLE")/.flagon-icns-body.$$"
trap 'rm -f "$ICNS_BODY"' EXIT
: > "$ICNS_BODY"
for entry in \
    "icp4:16R64x1.png" \
    "ic11:16@2x.png" \
    "icp5:32R64x1.png" \
    "ic12:32@2x.png" \
    "ic07:128R128x1.png" \
    "ic13:128@2x.png" \
    "ic08:256R256x1.png" \
    "ic14:256@2x.png" \
    "ic09:512R512x1.png" \
    "ic10:512@2x.png"
do
    ostype="${entry%%:*}"
    png="$APPICONSET/${entry#*:}"
    sz="$(stat -f%z "$png")"
    printf '%s' "$ostype" >> "$ICNS_BODY"
    write_be32 $((sz + 8)) >> "$ICNS_BODY"
    cat "$png" >> "$ICNS_BODY"
done
body_sz="$(stat -f%z "$ICNS_BODY")"
{
    printf 'icns'
    write_be32 $((body_sz + 8))
    cat "$ICNS_BODY"
} > "$RES_DIR/AppIcon.icns"

# 3. Runtime font & Metal shader source (compiled at runtime via MTLDevice.makeLibrary(source:))
cp -f "$FLAGON_RES/Assets.xcassets/FlagonSeal.dataset/FlagonSeal.ttf" "$RES_DIR/FlagonSeal.ttf"
cp -f "$REPO_ROOT/Flagon/Views/Cards/WinePourShader.metal" "$RES_DIR/WinePourShader.metal"

# 4. Compile Localizable.xcstrings JSON -> binary plist <lang>.lproj/Localizable.strings
XCSTRINGS="$FLAGON_RES/Localizable.xcstrings"
LANGS="$(jq -r '[.strings[].localizations | keys[]] | unique[]' "$XCSTRINGS")"
for lang in $LANGS; do
    mkdir -p "$RES_DIR/${lang}.lproj"
    jq --arg lang "$lang" '
        .strings
        | to_entries
        | map(select(.value.localizations[$lang].stringUnit.value != null)
              | {key: .key, value: .value.localizations[$lang].stringUnit.value})
        | from_entries
    ' "$XCSTRINGS" | /usr/bin/plutil -convert binary1 -o "$RES_DIR/${lang}.lproj/Localizable.strings" -
done

# 5. Info.plist + build stamps (SHA, UTC date, Proton Wine patch digest)
PLIST="$CONTENTS/Info.plist"
cp -f "$INFO_PLIST_SRC" "$PLIST"
SHA="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
git -C "$REPO_ROOT" diff --quiet HEAD --ignore-submodules=dirty 2>/dev/null || SHA="${SHA}-dirty"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
DIGEST="$(cat "$REPO_ROOT"/patches/proton-wine/*.patch 2>/dev/null | shasum -a 256 | cut -c1-16)"

set_plist_str() {
    /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$PLIST" >/dev/null 2>&1 || \
        /usr/libexec/PlistBuddy -c "Set :$1 $2" "$PLIST"
}
set_plist_str FlagonBuildSHA "$SHA"
set_plist_str FlagonBuildDate "$STAMP"
set_plist_str FlagonWinePatchDigest "$DIGEST"

# 6. Ad-hoc sign with entitlements
/usr/bin/codesign --force --sign - \
    --entitlements "$FLAGON_RES/Flagon.entitlements" \
    "$APP_BUNDLE"
