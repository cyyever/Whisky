#!/bin/bash
set -euo pipefail

# Minimal allowlist-pruned x86_64 FFmpeg for Wine's winedmo + runtime/media
# (Media Foundation, DirectShow, WMV, and VFW demux/decode/resample/scale).
# Uses --disable-everything + explicit allowlist for Windows/game media codecs,
# demuxers, parsers, and BSFs to cut libavcodec from ~14 MB to ~4-5 MB and
# shrink Rosetta 2 AOT cache / cold dlopen latency.

source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
whisky_ccache_guard   # honor WHISKY_CCACHE=0
whisky_link_probe   # fail fast if the active SDK cannot link
FFMPEG_SRC="$PROJECT_DIR/vendor/ffmpeg"
FFMPEG_PREFIX="$PROJECT_DIR/vendor/ffmpeg-x86"
FFMPEG_TAG=n9.0.2
CLANG23_MACOS_BIN="$(whisky_clang23_macos_dir)"
FFMPEG_CC="$CLANG23_MACOS_BIN/clang23-macos-x86_64 $WHISKY_X86_64_ARCH_FLAGS"
if whisky_ccache_on; then FFMPEG_CC="ccache $FFMPEG_CC"; fi

BUILD_DIR="$FFMPEG_SRC/build-x86_64"
if [ ! -d "$FFMPEG_SRC" ]; then
    echo "=== Cloning FFmpeg $FFMPEG_TAG ==="
    git clone --depth 1 --branch "$FFMPEG_TAG" \
        https://github.com/FFmpeg/FFmpeg.git "$FFMPEG_SRC"
elif [ "$(git -C "$FFMPEG_SRC" describe --tags --exact-match 2>/dev/null)" != "$FFMPEG_TAG" ]; then
    echo "=== Switching FFmpeg to $FFMPEG_TAG ==="
    git -C "$FFMPEG_SRC" fetch --depth 1 origin tag "$FFMPEG_TAG"
    git -C "$FFMPEG_SRC" checkout -q "$FFMPEG_TAG"
    rm -rf "$BUILD_DIR"
fi

# Clean build dir so disabled decoders/demuxers do not linger in stale archives.
rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

DECODERS=(
    # Video
    h264 hevc vp8 vp9 av1 theora
    mpeg1video mpeg2video mpeg4 msmpeg4v1 msmpeg4v2 msmpeg4v3
    wmv1 wmv2 wmv3 wmv3image vc1 vc1image
    indeo3 indeo4 indeo5 cinepak mjpeg bink smacker rawvideo png
    # Audio
    aac aac_latm mp1 mp2 mp3
    wmav1 wmav2 wmapro wmalossless wmavoice xma1 xma2
    vorbis opus flac ac3 eac3 binkaudio_dct binkaudio_rdft
    adpcm_ms adpcm_ima_wav
    pcm_u8 pcm_s8 pcm_s16le pcm_s16be pcm_s24le pcm_s24be
    pcm_s32le pcm_s32be pcm_s64le pcm_s64be
    pcm_f32le pcm_f32be pcm_f64le pcm_f64be
    pcm_alaw pcm_mulaw
)

DEMUXERS=(
    asf asf_o avi mov matroska ogg wav mp3 flac
    mpegps mpegts mpegvideo m4v h264 hevc aac ac3 eac3
    bink smacker ivf aiff webm_dash_manifest
)

PARSERS=(
    h264 hevc vp8 vp9 av1 mpegvideo mpeg4video vc1
    mpegaudio aac aac_latm vorbis opus flac ac3 mjpeg
)

BSFS=(
    h264_mp4toannexb hevc_mp4toannexb aac_adtstoasc
    vp9_superframe av1_frame_merge av1_frame_split
    extract_extradata null
)

join_csv() { local IFS=','; printf '%s' "$*"; }

echo "=== Configuring FFmpeg (x86_64, allowlist-pruned) ==="
../configure \
    --prefix="$FFMPEG_PREFIX" \
    --arch=x86_64 \
    --cc="$FFMPEG_CC" \
    --enable-shared \
    --disable-static \
    --disable-programs \
    --disable-doc \
    --disable-debug \
    --disable-avdevice \
    --disable-avfilter \
    --disable-network \
    --disable-everything \
    --enable-protocol=file,pipe \
    --enable-decoder="$(join_csv "${DECODERS[@]}")" \
    --enable-demuxer="$(join_csv "${DEMUXERS[@]}")" \
    --enable-parser="$(join_csv "${PARSERS[@]}")" \
    --enable-bsf="$(join_csv "${BSFS[@]}")"

echo "=== Building FFmpeg ==="
make -j"$(whisky_ncpu)"
rm -rf "$FFMPEG_PREFIX"
make install
rm -rf "$FFMPEG_PREFIX/share" "$BUILD_DIR"

echo "=== Done ==="
echo "Installed to: $FFMPEG_PREFIX"
ls -lh "$FFMPEG_PREFIX"/lib/lib*.dylib | grep -v ' -> '
