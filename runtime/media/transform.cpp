/*
 * Flagon Media Engine — Video color/scale converter (libswscale) and
 * audio resampler (libswresample) in C++26 with RAII.
 */

#include "ffmpeg_raii.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <new>

using namespace flagon::media;

/* ---------------- Video Converter ---------------- */

struct flagon_video_converter {
    UniqueSwsContext sws;
    AVPixelFormat src_fmt = AV_PIX_FMT_NONE;
    AVPixelFormat dst_fmt = AV_PIX_FMT_NONE;
    uint32_t src_width = 0;
    uint32_t src_height = 0;
    uint32_t dst_width = 0;
    uint32_t dst_height = 0;
    int32_t src_stride = 0;
    int32_t dst_stride = 0;
    bool src_yv12 = false;
    bool dst_yv12 = false;
};

extern "C" flagon_status_t flagon_video_converter_create(
    const struct flagon_video_format *input,
    const struct flagon_video_format *output,
    flagon_video_converter_t **out)
{
    if (!input || !output || !out)
        return FLAGON_ERR_INVALID_ARG;
    *out = nullptr;

    if (!input->width || !input->height || !output->width || !output->height)
        return FLAGON_ERR_INVALID_ARG;

    bool src_yv12 = false, dst_yv12 = false;
    const AVPixelFormat src_fmt = to_av_pix_fmt(input->pix_fmt, src_yv12);
    const AVPixelFormat dst_fmt = to_av_pix_fmt(output->pix_fmt, dst_yv12);
    if (src_fmt == AV_PIX_FMT_NONE || dst_fmt == AV_PIX_FMT_NONE)
        return FLAGON_ERR_NOT_SUPPORTED;

    std::unique_ptr<flagon_video_converter> conv(new (std::nothrow) flagon_video_converter());
    if (!conv)
        return FLAGON_ERR_NO_MEMORY;

    conv->src_fmt = src_fmt;
    conv->dst_fmt = dst_fmt;
    conv->src_width = input->width;
    conv->src_height = input->height;
    conv->dst_width = output->width;
    conv->dst_height = output->height;
    conv->src_stride = input->stride ? input->stride : default_stride_for_format(src_fmt, conv->src_width);
    conv->dst_stride = output->stride ? output->stride : default_stride_for_format(dst_fmt, conv->dst_width);
    conv->src_yv12 = src_yv12;
    conv->dst_yv12 = dst_yv12;

    conv->sws.reset(sws_getContext(
        static_cast<int>(conv->src_width), static_cast<int>(conv->src_height), conv->src_fmt,
        static_cast<int>(conv->dst_width), static_cast<int>(conv->dst_height), conv->dst_fmt,
        SWS_BILINEAR, nullptr, nullptr, nullptr));
    if (!conv->sws)
        return FLAGON_ERR_FAILED;

    const int *inv_table = sws_getCoefficients(sws_colorspace_from_hint(input->color_space, conv->src_height));
    const int *table = sws_getCoefficients(sws_colorspace_from_hint(output->color_space, conv->dst_height));
    sws_setColorspaceDetails(conv->sws.get(),
                             inv_table, input->color_range ? 1 : 0,
                             table, output->color_range ? 1 : 0,
                             0, 1 << 16, 1 << 16);

    *out = conv.release();
    return FLAGON_OK;
}

extern "C" void flagon_video_converter_destroy(flagon_video_converter_t *conv)
{
    delete conv;
}

extern "C" flagon_status_t flagon_video_converter_convert(
    flagon_video_converter_t *conv,
    const void *src, uint32_t src_size,
    void *dst, uint32_t dst_size)
{
    if (!conv || !src || !dst)
        return FLAGON_ERR_INVALID_ARG;

    uint8_t *src_planes[4];
    uint8_t *dst_planes[4];
    int src_linesizes[4];
    int dst_linesizes[4];

    if (!setup_video_planes(conv->src_fmt, conv->src_yv12, conv->src_width, conv->src_height,
                            conv->src_stride,
                            const_cast<uint8_t *>(static_cast<const uint8_t *>(src)),
                            src_size, src_planes, src_linesizes))
        return FLAGON_ERR_BUFFER_TOO_SMALL;

    if (!setup_video_planes(conv->dst_fmt, conv->dst_yv12, conv->dst_width, conv->dst_height,
                            conv->dst_stride, static_cast<uint8_t *>(dst),
                            dst_size, dst_planes, dst_linesizes))
        return FLAGON_ERR_BUFFER_TOO_SMALL;

    const int ret = sws_scale(conv->sws.get(),
                              const_cast<const uint8_t *const *>(src_planes), src_linesizes,
                              0, static_cast<int>(conv->src_height),
                              dst_planes, dst_linesizes);
    if (ret <= 0)
        return FLAGON_ERR_FAILED;

    return FLAGON_OK;
}

/* ---------------- Audio Resampler ---------------- */

struct flagon_audio_resampler {
    UniqueSwrContext swr;
    AVSampleFormat in_swr_fmt = AV_SAMPLE_FMT_NONE;
    AVSampleFormat out_swr_fmt = AV_SAMPLE_FMT_NONE;
    uint32_t in_channels = 0;
    uint32_t out_channels = 0;
    uint32_t in_rate = 0;
    uint32_t out_rate = 0;
    uint32_t in_block_align = 0;
    uint32_t out_block_align = 0;
    bool in_is_24bit = false;
    bool out_is_24bit = false;
    ByteFifo fifo{16384};

    flagon_status_t convert_frames(const uint8_t *src, int in_frames) noexcept {
        std::unique_ptr<int32_t[]> tmp_in;
        const uint8_t *in_ptr[1] = {nullptr};

        if (in_frames > 0 && in_is_24bit) {
            const size_t total_samples = static_cast<size_t>(in_frames) * in_channels;
            tmp_in.reset(new (std::nothrow) int32_t[total_samples]);
            if (!tmp_in)
                return FLAGON_ERR_NO_MEMORY;
            unpack_s24_to_s32(src, tmp_in.get(), total_samples);
            in_ptr[0] = reinterpret_cast<const uint8_t *>(tmp_in.get());
        } else {
            in_ptr[0] = src;
        }

        const int64_t delay = swr_get_delay(swr.get(), in_rate);
        int max_out_frames =
            static_cast<int>(av_rescale_rnd(delay + in_frames, out_rate, in_rate, AV_ROUND_UP)) + 64;
        if (max_out_frames < 64)
            max_out_frames = 64;

        const size_t swr_out_sample_bytes =
            static_cast<size_t>(av_get_bytes_per_sample(out_swr_fmt)) * out_channels;
        std::unique_ptr<uint8_t[]> tmp_out(
            new (std::nothrow) uint8_t[static_cast<size_t>(max_out_frames) * swr_out_sample_bytes]);
        if (!tmp_out)
            return FLAGON_ERR_NO_MEMORY;

        uint8_t *out_ptr[1] = {tmp_out.get()};
        const int out_frames = swr_convert(swr.get(), out_ptr, max_out_frames,
                                           in_frames > 0 ? in_ptr : nullptr, in_frames);
        if (out_frames < 0)
            return FLAGON_ERR_FAILED;

        if (out_frames > 0) {
            if (out_is_24bit) {
                const size_t total_samples = static_cast<size_t>(out_frames) * out_channels;
                const size_t packed_bytes = total_samples * 3;
                std::unique_ptr<uint8_t[]> packed(new (std::nothrow) uint8_t[packed_bytes]);
                if (!packed)
                    return FLAGON_ERR_NO_MEMORY;
                pack_s32_to_s24(reinterpret_cast<const int32_t *>(tmp_out.get()),
                                packed.get(), total_samples);
                if (!fifo.append(packed.get(), packed_bytes))
                    return FLAGON_ERR_NO_MEMORY;
            } else {
                if (!fifo.append(tmp_out.get(), static_cast<size_t>(out_frames) * out_block_align))
                    return FLAGON_ERR_NO_MEMORY;
            }
        }

        return FLAGON_OK;
    }
};

extern "C" flagon_status_t flagon_audio_resampler_create(
    const struct flagon_audio_format *input,
    const struct flagon_audio_format *output,
    flagon_audio_resampler_t **out)
{
    if (!input || !output || !out)
        return FLAGON_ERR_INVALID_ARG;
    *out = nullptr;

    if (!input->channels || !input->sample_rate || !output->channels || !output->sample_rate)
        return FLAGON_ERR_INVALID_ARG;

    const SampleFormatInfo in_info = to_av_sample_fmt(input->sample_fmt);
    const SampleFormatInfo out_info = to_av_sample_fmt(output->sample_fmt);
    if (in_info.swr_fmt == AV_SAMPLE_FMT_NONE || out_info.swr_fmt == AV_SAMPLE_FMT_NONE)
        return FLAGON_ERR_NOT_SUPPORTED;

    std::unique_ptr<flagon_audio_resampler> r(new (std::nothrow) flagon_audio_resampler());
    if (!r)
        return FLAGON_ERR_NO_MEMORY;

    r->in_swr_fmt = in_info.swr_fmt;
    r->out_swr_fmt = out_info.swr_fmt;
    r->in_channels = input->channels;
    r->out_channels = output->channels;
    r->in_rate = input->sample_rate;
    r->out_rate = output->sample_rate;
    r->in_block_align = r->in_channels * in_info.bytes_per_sample;
    r->out_block_align = r->out_channels * out_info.bytes_per_sample;
    r->in_is_24bit = in_info.is_24bit;
    r->out_is_24bit = out_info.is_24bit;

    ScopedChannelLayout in_layout, out_layout;
    in_layout.init_from_mask_or_default(r->in_channels, input->channel_mask);
    out_layout.init_from_mask_or_default(r->out_channels, output->channel_mask);

    SwrContext *raw_swr = nullptr;
    const int ret = swr_alloc_set_opts2(
        &raw_swr,
        out_layout.ptr(), r->out_swr_fmt, static_cast<int>(r->out_rate),
        in_layout.ptr(), r->in_swr_fmt, static_cast<int>(r->in_rate),
        0, nullptr);
    r->swr.reset(raw_swr);

    if (ret < 0 || !r->swr || swr_init(r->swr.get()) < 0)
        return FLAGON_ERR_FAILED;

    *out = r.release();
    return FLAGON_OK;
}

extern "C" void flagon_audio_resampler_destroy(flagon_audio_resampler_t *resampler)
{
    delete resampler;
}

extern "C" flagon_status_t flagon_audio_resampler_push(
    flagon_audio_resampler_t *resampler,
    const void *src, uint32_t src_size)
{
    if (!resampler)
        return FLAGON_ERR_INVALID_ARG;
    if (src_size == 0)
        return FLAGON_OK;
    if (!src)
        return FLAGON_ERR_INVALID_ARG;

    const int in_frames = static_cast<int>(src_size / resampler->in_block_align);
    if (in_frames == 0)
        return FLAGON_OK;

    return resampler->convert_frames(static_cast<const uint8_t *>(src), in_frames);
}

extern "C" flagon_status_t flagon_audio_resampler_pull(
    flagon_audio_resampler_t *resampler,
    void *dst, uint32_t dst_capacity,
    uint32_t *dst_size, uint32_t *remaining)
{
    if (!resampler || !dst || !dst_size || !remaining)
        return FLAGON_ERR_INVALID_ARG;

    *dst_size = 0;
    *remaining = static_cast<uint32_t>(resampler->fifo.size());

    if (resampler->fifo.empty())
        return FLAGON_ERR_NEED_MORE_INPUT;

    size_t copy_bytes = std::min<size_t>(dst_capacity, resampler->fifo.size());
    copy_bytes -= copy_bytes % resampler->out_block_align;
    if (copy_bytes == 0)
        return FLAGON_ERR_BUFFER_TOO_SMALL;

    resampler->fifo.consume(static_cast<uint8_t *>(dst), copy_bytes);

    *dst_size = static_cast<uint32_t>(copy_bytes);
    *remaining = static_cast<uint32_t>(resampler->fifo.size());
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_audio_resampler_drain(flagon_audio_resampler_t *resampler)
{
    if (!resampler)
        return FLAGON_ERR_INVALID_ARG;
    return resampler->convert_frames(nullptr, 0);
}

extern "C" flagon_status_t flagon_audio_resampler_flush(flagon_audio_resampler_t *resampler)
{
    if (!resampler)
        return FLAGON_ERR_INVALID_ARG;

    resampler->fifo.clear();
    swr_close(resampler->swr.get());
    if (swr_init(resampler->swr.get()) < 0)
        return FLAGON_ERR_FAILED;
    return FLAGON_OK;
}
