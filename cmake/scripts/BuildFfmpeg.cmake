# Minimal allowlist-pruned x86_64 FFmpeg for Wine's winedmo + runtime/media.
# Replaces scripts/build-ffmpeg-x86.sh.

include("${CMAKE_CURRENT_LIST_DIR}/Common.cmake")
if(FLAGON_IS_MACOS)
    flagon_require_clang23_wrappers()
    set(_cc_base "${CLANG23_BIN}/clang23-macos-x86_64 ${X86_64_ARCH_FLAGS}")
    set(_make_bin "/Library/Developer/CommandLineTools/usr/bin/make")
    # Rosetta 2 never executes AVX-512, XOP, or FMA4; strip dead x86 SIMD asm.
    set(_simd_flags --disable-avx512 --disable-avx512icl --disable-xop --disable-fma4)
else()
    find_program(_cc_prog NAMES clang23 clang cc REQUIRED)
    find_program(_make_bin NAMES gmake make REQUIRED)
    set(_cc_base "${_cc_prog} ${X86_64_ARCH_FLAGS}")
    set(_simd_flags "")
endif()

set(_src   "${VENDOR_DIR}/ffmpeg")
set(_tag   "n9.1")
set(_build "${_src}/build-x86_64")

if(NOT IS_DIRECTORY "${_src}")
    message(STATUS "Cloning FFmpeg ${_tag}")
    flagon_run(COMMAND git clone --depth 1 --branch "${_tag}" https://github.com/FFmpeg/FFmpeg.git "${_src}")
else()
    execute_process(
        COMMAND git -C "${_src}" describe --tags --exact-match
        OUTPUT_VARIABLE _cur_tag
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET
    )
    if(NOT "${_cur_tag}" STREQUAL "${_tag}")
        message(STATUS "Switching FFmpeg to ${_tag}")
        flagon_run(COMMAND git -C "${_src}" fetch --depth 1 origin tag "${_tag}")
        flagon_run(COMMAND git -C "${_src}" checkout -q "${_tag}")
    endif()
endif()

file(REMOVE_RECURSE "${_build}")
file(MAKE_DIRECTORY "${_build}")

set(_cc "${_cc_base}")
if(USE_CCACHE)
    set(_cc "ccache ${_cc}")
endif()

set(_decoders
    h264 hevc vp8 vp9 av1 theora
    mpeg1video mpeg2video mpeg4 msmpeg4v1 msmpeg4v2 msmpeg4v3
    wmv1 wmv2 wmv3 wmv3image vc1 vc1image
    indeo3 indeo4 indeo5 cinepak mjpeg bink smacker rawvideo png
    aac aac_latm mp1 mp2 mp3
    wmav1 wmav2 wmapro wmalossless wmavoice xma1 xma2
    vorbis opus flac ac3 eac3 binkaudio_dct binkaudio_rdft
    adpcm_ms adpcm_ima_wav
    pcm_u8 pcm_s8 pcm_s16le pcm_s16be pcm_s24le pcm_s24be
    pcm_s32le pcm_s32be pcm_s64le pcm_s64be
    pcm_f32le pcm_f32be pcm_f64le pcm_f64be
    pcm_alaw pcm_mulaw
)
set(_demuxers
    asf asf_o avi mov matroska ogg wav mp3 flac
    mpegps mpegts mpegvideo m4v h264 hevc aac ac3 eac3
    bink smacker ivf aiff webm_dash_manifest
)
set(_parsers
    h264 hevc vp8 vp9 av1 mpegvideo mpeg4video vc1
    mpegaudio aac aac_latm vorbis opus flac ac3 mjpeg
)
set(_bsfs
    h264_mp4toannexb hevc_mp4toannexb aac_adtstoasc
    vp9_superframe av1_frame_merge av1_frame_split
    extract_extradata null
)

string(JOIN "," _dec_csv ${_decoders})
string(JOIN "," _dmx_csv ${_demuxers})
string(JOIN "," _prs_csv ${_parsers})
string(JOIN "," _bsf_csv ${_bsfs})

message(STATUS "Configuring FFmpeg ${_tag} (x86_64, static, ${BUILD_TYPE}, allowlist-pruned)")
flagon_run(
    COMMAND ../configure
        "--prefix=${FFMPEG_DIR}"
        --arch=x86_64
        "--cc=${_cc}"
        --extra-cflags=-fvisibility=hidden
        --enable-static
        --disable-shared
        --enable-pic
        --disable-programs
        --disable-doc
        ${FFMPEG_DEBUG_FLAGS}
        ${_simd_flags}
        --disable-avdevice
        --disable-avfilter
        --disable-network
        --disable-autodetect
        --enable-zlib
        --disable-everything
        --enable-protocol=file,pipe
        "--enable-decoder=${_dec_csv}"
        "--enable-demuxer=${_dmx_csv}"
        "--enable-parser=${_prs_csv}"
        "--enable-bsf=${_bsf_csv}"
    WORKING_DIRECTORY "${_build}"
)

message(STATUS "Building FFmpeg with ${BUILD_JOBS} job(s)")
flagon_run(COMMAND "${_make_bin}" "-j${BUILD_JOBS}" WORKING_DIRECTORY "${_build}")
file(REMOVE_RECURSE "${FFMPEG_DIR}")
flagon_run(COMMAND "${_make_bin}" install WORKING_DIRECTORY "${_build}")
file(REMOVE_RECURSE "${FFMPEG_DIR}/share" "${_build}")
message(STATUS "Installed pruned FFmpeg to ${FFMPEG_DIR}")
