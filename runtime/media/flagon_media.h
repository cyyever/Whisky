/*
 * Flagon Media Engine — Pure C ABI for FFmpeg-backed video/audio transforms and decoders.
 *
 * This header has zero Wine or FFmpeg dependencies and can be included from
 * pure C or C++ callers.
 */

#ifndef FLAGON_MEDIA_H
#define FLAGON_MEDIA_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum flagon_status
{
    FLAGON_OK                   =  0,
    FLAGON_ERR_INVALID_ARG      = -1,
    FLAGON_ERR_NOT_SUPPORTED    = -2,
    FLAGON_ERR_NO_MEMORY        = -3,
    FLAGON_ERR_BUFFER_TOO_SMALL = -4,
    FLAGON_ERR_NEED_MORE_INPUT  = -5,
    FLAGON_ERR_BUSY             = -6,
    FLAGON_ERR_MEDIA_CHANGED    = -7,
    FLAGON_ERR_FAILED           = -8,
} flagon_status_t;

typedef enum flagon_pix_fmt
{
    FLAGON_PIX_FMT_NONE   = 0,
    FLAGON_PIX_FMT_NV12   = 1,
    FLAGON_PIX_FMT_I420   = 2,
    FLAGON_PIX_FMT_YV12   = 3,
    FLAGON_PIX_FMT_YUY2   = 4,
    FLAGON_PIX_FMT_UYVY   = 5,
    FLAGON_PIX_FMT_YVYU   = 6,
    FLAGON_PIX_FMT_AYUV   = 7,
    FLAGON_PIX_FMT_BGRA   = 8,  /* RGB32 / ARGB32 */
    FLAGON_PIX_FMT_RGBA   = 9,  /* ABGR32 */
    FLAGON_PIX_FMT_BGR24  = 10, /* RGB24 */
    FLAGON_PIX_FMT_RGB565 = 11,
    FLAGON_PIX_FMT_RGB555 = 12,
    FLAGON_PIX_FMT_GRAY8  = 13, /* RGB8 */
} flagon_pix_fmt_t;

typedef enum flagon_sample_fmt
{
    FLAGON_SAMPLE_FMT_NONE = 0,
    FLAGON_SAMPLE_FMT_U8   = 1,
    FLAGON_SAMPLE_FMT_S16  = 2,
    FLAGON_SAMPLE_FMT_S24  = 3, /* packed 24-bit little-endian PCM */
    FLAGON_SAMPLE_FMT_S32  = 4,
    FLAGON_SAMPLE_FMT_F32  = 5,
    FLAGON_SAMPLE_FMT_F64  = 6,
} flagon_sample_fmt_t;

typedef enum flagon_audio_codec
{
    FLAGON_AUDIO_CODEC_NONE        = 0,
    FLAGON_AUDIO_CODEC_AAC         = 1,
    FLAGON_AUDIO_CODEC_AAC_LATM    = 2,
    FLAGON_AUDIO_CODEC_VORBIS      = 3,
    FLAGON_AUDIO_CODEC_OPUS        = 4,
    FLAGON_AUDIO_CODEC_WMAV1       = 5,
    FLAGON_AUDIO_CODEC_WMAV2       = 6,
    FLAGON_AUDIO_CODEC_WMAPRO      = 7,
    FLAGON_AUDIO_CODEC_WMALOSSLESS = 8,
    FLAGON_AUDIO_CODEC_XMA2        = 9,
    FLAGON_AUDIO_CODEC_MP3         = 10,
    FLAGON_AUDIO_CODEC_MP2         = 11,
    FLAGON_AUDIO_CODEC_ADPCM_MS    = 12,
} flagon_audio_codec_t;

typedef enum flagon_video_codec
{
    FLAGON_VIDEO_CODEC_NONE       = 0,
    FLAGON_VIDEO_CODEC_H264       = 1,
    FLAGON_VIDEO_CODEC_WMV1       = 2,
    FLAGON_VIDEO_CODEC_WMV2       = 3,
    FLAGON_VIDEO_CODEC_WMV3       = 4,
    FLAGON_VIDEO_CODEC_WMV3IMAGE  = 5,
    FLAGON_VIDEO_CODEC_VC1IMAGE   = 6,
    FLAGON_VIDEO_CODEC_VC1        = 7,
    FLAGON_VIDEO_CODEC_VP9        = 8,
    FLAGON_VIDEO_CODEC_AV1        = 9,
    FLAGON_VIDEO_CODEC_THEORA     = 10,
    FLAGON_VIDEO_CODEC_MPEG1VIDEO = 11,
    FLAGON_VIDEO_CODEC_INDEO5     = 12,
    FLAGON_VIDEO_CODEC_MSMPEG4V3  = 13,
    FLAGON_VIDEO_CODEC_MSMPEG4V2  = 14,
    FLAGON_VIDEO_CODEC_MPEG4      = 15,
} flagon_video_codec_t;

struct flagon_video_format
{
    flagon_pix_fmt_t pix_fmt;
    uint32_t width;
    uint32_t height;
    int32_t stride;       /* signed: negative = bottom-up RGB, 0 = default top-down */
    uint32_t color_range; /* 0 = limited (16-235), 1 = full (0-255) */
    uint32_t color_space; /* 0 = auto (BT.601 SD / BT.709 HD), 1 = BT.601, 2 = BT.709 */
};

struct flagon_audio_format
{
    flagon_sample_fmt_t sample_fmt;
    uint32_t channels;
    uint32_t sample_rate;
    uint32_t channel_mask; /* 0 = default layout for channel count */
};

#define FLAGON_PKT_FLAG_HAS_PTS          1u
#define FLAGON_PKT_FLAG_DISCONTINUITY    2u

#define FLAGON_OUT_FLAG_HAS_PTS          1u
#define FLAGON_OUT_FLAG_KEYFRAME         2u

#define FLAGON_VIDEO_DEC_FLAG_LOW_LATENCY    1u
#define FLAGON_VIDEO_DEC_FLAG_ALIGN_16       2u
#define FLAGON_VIDEO_DEC_FLAG_EDGE_REPLICATE 4u

struct flagon_packet
{
    const void *data;
    uint32_t size;
    uint32_t flags;
    int64_t pts;      /* 100ns units */
    int64_t duration; /* 100ns units */
};

struct flagon_audio_out_info
{
    uint32_t size;      /* bytes written to dst */
    uint32_t remaining; /* bytes still queued in FIFO */
    int64_t pts;        /* 100ns units */
    int64_t duration;   /* 100ns units */
    uint32_t flags;
};

struct flagon_video_out_info
{
    uint32_t size;   /* bytes written to dst */
    uint32_t width;  /* decoded frame width (also set on FLAGON_ERR_MEDIA_CHANGED) */
    uint32_t height; /* decoded frame height (also set on FLAGON_ERR_MEDIA_CHANGED) */
    uint32_t flags;
    int64_t pts;      /* 100ns units */
    int64_t duration; /* 100ns units */
};

struct flagon_audio_decoder_config
{
    flagon_audio_codec_t codec;
    uint32_t channels;
    uint32_t sample_rate;
    uint32_t bits_per_sample;
    uint32_t block_align;
    uint32_t avg_bytes_per_sec;
    uint32_t channel_mask;
    struct flagon_audio_format output;
};

struct flagon_video_decoder_config
{
    flagon_video_codec_t codec;
    uint32_t codec_tag; /* FourCC / GUID Data1 (required by VC-1 / WMV / etc.) */
    uint32_t width;
    uint32_t height;
    uint32_t flags;
    struct flagon_video_format output;
};

/* ---------------- Video Converter ---------------- */

typedef struct flagon_video_converter flagon_video_converter_t;

flagon_status_t flagon_video_converter_create(const struct flagon_video_format *input,
                                              const struct flagon_video_format *output,
                                              flagon_video_converter_t **out);
void flagon_video_converter_destroy(flagon_video_converter_t *conv);
flagon_status_t flagon_video_converter_convert(flagon_video_converter_t *conv,
                                               const void *src, uint32_t src_size,
                                               void *dst, uint32_t dst_size);

/* ---------------- Audio Resampler ---------------- */

typedef struct flagon_audio_resampler flagon_audio_resampler_t;

flagon_status_t flagon_audio_resampler_create(const struct flagon_audio_format *input,
                                              const struct flagon_audio_format *output,
                                              flagon_audio_resampler_t **out);
void flagon_audio_resampler_destroy(flagon_audio_resampler_t *resampler);
flagon_status_t flagon_audio_resampler_push(flagon_audio_resampler_t *resampler,
                                            const void *src, uint32_t src_size);
flagon_status_t flagon_audio_resampler_pull(flagon_audio_resampler_t *resampler,
                                            void *dst, uint32_t dst_capacity,
                                            uint32_t *dst_size, uint32_t *remaining);
flagon_status_t flagon_audio_resampler_drain(flagon_audio_resampler_t *resampler);
flagon_status_t flagon_audio_resampler_flush(flagon_audio_resampler_t *resampler);

/* ---------------- Audio Decoder ---------------- */

typedef struct flagon_audio_decoder flagon_audio_decoder_t;

flagon_status_t flagon_audio_decoder_check(flagon_audio_codec_t codec);
flagon_status_t flagon_audio_decoder_create(const struct flagon_audio_decoder_config *cfg,
                                            const void *extradata, uint32_t extradata_size,
                                            flagon_audio_decoder_t **out);
void flagon_audio_decoder_destroy(flagon_audio_decoder_t *dec);
flagon_status_t flagon_audio_decoder_process_input(flagon_audio_decoder_t *dec,
                                                   const struct flagon_packet *pkt);
flagon_status_t flagon_audio_decoder_process_output(flagon_audio_decoder_t *dec,
                                                    void *dst, uint32_t dst_capacity,
                                                    struct flagon_audio_out_info *info);
flagon_status_t flagon_audio_decoder_drain(flagon_audio_decoder_t *dec);
flagon_status_t flagon_audio_decoder_flush(flagon_audio_decoder_t *dec);

/* ---------------- Video Decoder ---------------- */

typedef struct flagon_video_decoder flagon_video_decoder_t;

flagon_status_t flagon_video_decoder_check(flagon_video_codec_t codec);
flagon_status_t flagon_video_decoder_create(const struct flagon_video_decoder_config *cfg,
                                            const void *extradata, uint32_t extradata_size,
                                            flagon_video_decoder_t **out);
flagon_status_t flagon_video_decoder_set_output_format(flagon_video_decoder_t *dec,
                                                       const struct flagon_video_format *output);
void flagon_video_decoder_destroy(flagon_video_decoder_t *dec);
flagon_status_t flagon_video_decoder_process_input(flagon_video_decoder_t *dec,
                                                   const struct flagon_packet *pkt);
flagon_status_t flagon_video_decoder_process_output(flagon_video_decoder_t *dec,
                                                    void *dst, uint32_t dst_capacity,
                                                    int32_t dst_stride,
                                                    struct flagon_video_out_info *info);
flagon_status_t flagon_video_decoder_drain(flagon_video_decoder_t *dec);
flagon_status_t flagon_video_decoder_flush(flagon_video_decoder_t *dec);

#ifdef __cplusplus
}
#endif

#endif /* FLAGON_MEDIA_H */
