/*
 * Flagon Media Engine — Audio and video decoders (libavcodec + libswresample/libswscale)
 * in C++26 with RAII.
 */

#include "ffmpeg_raii.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <new>
#include <utility>

using namespace flagon::media;

namespace {

AVCodecID to_av_audio_codec(flagon_audio_codec_t codec) noexcept {
    switch (codec) {
    case FLAGON_AUDIO_CODEC_AAC:         return AV_CODEC_ID_AAC;
    case FLAGON_AUDIO_CODEC_AAC_LATM:    return AV_CODEC_ID_AAC_LATM;
    case FLAGON_AUDIO_CODEC_VORBIS:      return AV_CODEC_ID_VORBIS;
    case FLAGON_AUDIO_CODEC_OPUS:        return AV_CODEC_ID_OPUS;
    case FLAGON_AUDIO_CODEC_WMAV1:       return AV_CODEC_ID_WMAV1;
    case FLAGON_AUDIO_CODEC_WMAV2:       return AV_CODEC_ID_WMAV2;
    case FLAGON_AUDIO_CODEC_WMAPRO:      return AV_CODEC_ID_WMAPRO;
    case FLAGON_AUDIO_CODEC_WMALOSSLESS: return AV_CODEC_ID_WMALOSSLESS;
    case FLAGON_AUDIO_CODEC_XMA2:        return AV_CODEC_ID_XMA2;
    case FLAGON_AUDIO_CODEC_MP3:         return AV_CODEC_ID_MP3;
    case FLAGON_AUDIO_CODEC_MP2:         return AV_CODEC_ID_MP2;
    case FLAGON_AUDIO_CODEC_ADPCM_MS:    return AV_CODEC_ID_ADPCM_MS;
    default:                             return AV_CODEC_ID_NONE;
    }
}

AVCodecID to_av_video_codec(flagon_video_codec_t codec) noexcept {
    switch (codec) {
    case FLAGON_VIDEO_CODEC_H264:       return AV_CODEC_ID_H264;
    case FLAGON_VIDEO_CODEC_WMV1:       return AV_CODEC_ID_WMV1;
    case FLAGON_VIDEO_CODEC_WMV2:       return AV_CODEC_ID_WMV2;
    case FLAGON_VIDEO_CODEC_WMV3:       return AV_CODEC_ID_WMV3;
    case FLAGON_VIDEO_CODEC_WMV3IMAGE:  return AV_CODEC_ID_WMV3IMAGE;
    case FLAGON_VIDEO_CODEC_VC1IMAGE:   return AV_CODEC_ID_VC1IMAGE;
    case FLAGON_VIDEO_CODEC_VC1:        return AV_CODEC_ID_VC1;
    case FLAGON_VIDEO_CODEC_VP9:        return AV_CODEC_ID_VP9;
    case FLAGON_VIDEO_CODEC_AV1:        return AV_CODEC_ID_AV1;
    case FLAGON_VIDEO_CODEC_THEORA:     return AV_CODEC_ID_THEORA;
    case FLAGON_VIDEO_CODEC_MPEG1VIDEO: return AV_CODEC_ID_MPEG1VIDEO;
    case FLAGON_VIDEO_CODEC_INDEO5:     return AV_CODEC_ID_INDEO5;
    case FLAGON_VIDEO_CODEC_MSMPEG4V3:  return AV_CODEC_ID_MSMPEG4V3;
    case FLAGON_VIDEO_CODEC_MSMPEG4V2:  return AV_CODEC_ID_MSMPEG4V2;
    case FLAGON_VIDEO_CODEC_MPEG4:      return AV_CODEC_ID_MPEG4;
    default:                            return AV_CODEC_ID_NONE;
    }
}

bool set_avctx_extradata(AVCodecContext *avctx, const void *extradata, uint32_t size) noexcept {
    if (!extradata || size == 0) return true;
    auto *buf = static_cast<uint8_t *>(av_mallocz(static_cast<size_t>(size) + AV_INPUT_BUFFER_PADDING_SIZE));
    if (!buf) return false;
    std::memcpy(buf, extradata, size);
    avctx->extradata = buf;
    avctx->extradata_size = static_cast<int>(size);
    return true;
}

void replicate_plane_edges(uint8_t *plane, int stride, uint32_t bpp,
                           uint32_t valid_w, uint32_t valid_h,
                           uint32_t total_w, uint32_t total_h) noexcept {
    if (!valid_w || !valid_h) return;

    if (total_w > valid_w) {
        for (uint32_t y = 0; y < valid_h; ++y) {
            uint8_t *row = plane + static_cast<ptrdiff_t>(y) * stride;
            const uint8_t *edge = row + static_cast<size_t>(valid_w - 1) * bpp;
            for (uint32_t x = valid_w; x < total_w; ++x)
                std::memcpy(row + static_cast<size_t>(x) * bpp, edge, bpp);
        }
    }

    if (total_h > valid_h) {
        const uint8_t *last_row = plane + static_cast<ptrdiff_t>(valid_h - 1) * stride;
        const size_t copy_bytes = static_cast<size_t>(total_w) * bpp;
        for (uint32_t y = valid_h; y < total_h; ++y)
            std::memcpy(plane + static_cast<ptrdiff_t>(y) * stride, last_row, copy_bytes);
    }
}

void replicate_video_edges(AVPixelFormat fmt, uint8_t *planes[4], int linesizes[4],
                           uint32_t valid_w, uint32_t valid_h,
                           uint32_t total_w, uint32_t total_h) noexcept {
    if (total_w <= valid_w && total_h <= valid_h) return;

    switch (fmt) {
    case AV_PIX_FMT_NV12:
        replicate_plane_edges(planes[0], linesizes[0], 1, valid_w, valid_h, total_w, total_h);
        replicate_plane_edges(planes[1], linesizes[1], 2,
                              (valid_w + 1) / 2, (valid_h + 1) / 2,
                              (total_w + 1) / 2, (total_h + 1) / 2);
        break;
    case AV_PIX_FMT_YUV420P:
        replicate_plane_edges(planes[0], linesizes[0], 1, valid_w, valid_h, total_w, total_h);
        replicate_plane_edges(planes[1], linesizes[1], 1,
                              (valid_w + 1) / 2, (valid_h + 1) / 2,
                              (total_w + 1) / 2, (total_h + 1) / 2);
        replicate_plane_edges(planes[2], linesizes[2], 1,
                              (valid_w + 1) / 2, (valid_h + 1) / 2,
                              (total_w + 1) / 2, (total_h + 1) / 2);
        break;
    case AV_PIX_FMT_YUYV422:
    case AV_PIX_FMT_UYVY422:
    case AV_PIX_FMT_YVYU422:
        replicate_plane_edges(planes[0], linesizes[0], 4,
                              (valid_w + 1) / 2, valid_h, (total_w + 1) / 2, total_h);
        break;
    case AV_PIX_FMT_RGB565LE:
    case AV_PIX_FMT_RGB555LE:
        replicate_plane_edges(planes[0], linesizes[0], 2, valid_w, valid_h, total_w, total_h);
        break;
    case AV_PIX_FMT_BGR24:
        replicate_plane_edges(planes[0], linesizes[0], 3, valid_w, valid_h, total_w, total_h);
        break;
    case AV_PIX_FMT_BGRA:
    case AV_PIX_FMT_RGBA:
    case AV_PIX_FMT_VUYA:
        replicate_plane_edges(planes[0], linesizes[0], 4, valid_w, valid_h, total_w, total_h);
        break;
    case AV_PIX_FMT_GRAY8:
        replicate_plane_edges(planes[0], linesizes[0], 1, valid_w, valid_h, total_w, total_h);
        break;
    default:
        break;
    }
}

AVPixelFormat normalize_sws_src_format(AVPixelFormat fmt, int &src_range) noexcept {
    switch (fmt) {
    case AV_PIX_FMT_YUVJ420P: src_range = 1; return AV_PIX_FMT_YUV420P;
    case AV_PIX_FMT_YUVJ422P: src_range = 1; return AV_PIX_FMT_YUV422P;
    case AV_PIX_FMT_YUVJ444P: src_range = 1; return AV_PIX_FMT_YUV444P;
    case AV_PIX_FMT_YUVJ440P: src_range = 1; return AV_PIX_FMT_YUV440P;
    default: return fmt;
    }
}

int sws_cs_from_frame(const AVFrame *f) noexcept {
    switch (f->colorspace) {
    case AVCOL_SPC_BT709: return SWS_CS_ITU709;
    case AVCOL_SPC_BT470BG:
    case AVCOL_SPC_SMPTE170M: return SWS_CS_ITU601;
    case AVCOL_SPC_SMPTE240M: return SWS_CS_SMPTE240M;
    case AVCOL_SPC_BT2020_NCL:
    case AVCOL_SPC_BT2020_CL: return SWS_CS_BT2020;
    default:
        return f->height >= 720 ? SWS_CS_ITU709 : SWS_CS_ITU601;
    }
}

} /* namespace */

/* ---------------- Audio Decoder ---------------- */

struct flagon_audio_decoder {
    UniqueAVCodecContext avctx;
    UniqueAVPacket pkt;
    UniqueAVFrame frame;

    UniqueSwrContext swr;
    AVSampleFormat swr_in_fmt = AV_SAMPLE_FMT_NONE;
    int swr_in_rate = 0;
    ScopedChannelLayout swr_in_layout;

    AVSampleFormat out_swr_fmt = AV_SAMPLE_FMT_NONE;
    ScopedChannelLayout out_layout;
    uint32_t out_channels = 0;
    uint32_t out_rate = 0;
    uint32_t out_block_align = 0;
    bool out_is_24bit = false;

    ByteFifo fifo{32768};

    bool has_pts = false;
    int64_t next_pts = 0;
    bool draining = false;

    flagon_status_t ensure_swr(const AVFrame *f) noexcept {
        ScopedChannelLayout in_layout;
        const auto in_fmt = static_cast<AVSampleFormat>(f->format);
        const int in_rate = f->sample_rate ? f->sample_rate : static_cast<int>(out_rate);

        if (f->ch_layout.nb_channels > 0 && f->ch_layout.order != AV_CHANNEL_ORDER_UNSPEC) {
            if (!in_layout.copy_from(f->ch_layout))
                return FLAGON_ERR_NO_MEMORY;
        } else {
            const int ch = f->ch_layout.nb_channels > 0
                               ? f->ch_layout.nb_channels
                               : (avctx->ch_layout.nb_channels > 0
                                      ? avctx->ch_layout.nb_channels
                                      : static_cast<int>(out_channels));
            in_layout.init_from_mask_or_default(static_cast<uint32_t>(ch), 0);
        }

        if (swr &&
            swr_in_fmt == in_fmt &&
            swr_in_rate == in_rate &&
            swr_in_layout.equals(in_layout)) {
            return FLAGON_OK;
        }

        swr.reset();
        swr_in_layout.reset();

        SwrContext *raw_swr = nullptr;
        const int ret = swr_alloc_set_opts2(
            &raw_swr,
            out_layout.ptr(), out_swr_fmt, static_cast<int>(out_rate),
            in_layout.ptr(), in_fmt, in_rate,
            0, nullptr);
        swr.reset(raw_swr);
        if (ret < 0 || !swr || swr_init(swr.get()) < 0) {
            swr.reset();
            return FLAGON_ERR_FAILED;
        }

        swr_in_fmt = in_fmt;
        swr_in_rate = in_rate;
        swr_in_layout = std::move(in_layout);
        return FLAGON_OK;
    }

    flagon_status_t append_swr_output(const uint8_t *const *in_data, int in_frames) noexcept {
        if (!swr) return FLAGON_OK;

        const int in_rate = swr_in_rate ? swr_in_rate : static_cast<int>(out_rate);
        const int64_t delay = swr_get_delay(swr.get(), in_rate);
        int max_out_frames =
            static_cast<int>(av_rescale_rnd(delay + in_frames,
                                            static_cast<int>(out_rate), in_rate, AV_ROUND_UP)) + 64;
        if (max_out_frames < 64)
            max_out_frames = 64;

        const size_t swr_out_sample_bytes =
            static_cast<size_t>(av_get_bytes_per_sample(out_swr_fmt)) * out_channels;
        std::unique_ptr<uint8_t[]> tmp_out(
            new (std::nothrow) uint8_t[static_cast<size_t>(max_out_frames) * swr_out_sample_bytes]);
        if (!tmp_out)
            return FLAGON_ERR_NO_MEMORY;

        uint8_t *out_ptr[1] = {tmp_out.get()};
        const int out_frames = swr_convert(swr.get(), out_ptr, max_out_frames, in_data, in_frames);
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
                if (!fifo.append(tmp_out.get(), static_cast<size_t>(out_frames) * swr_out_sample_bytes))
                    return FLAGON_ERR_NO_MEMORY;
            }
        }

        return FLAGON_OK;
    }

    flagon_status_t drain_frames() noexcept {
        for (;;) {
            const int ret = avcodec_receive_frame(avctx.get(), frame.get());
            if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF)
                break;
            if (ret < 0)
                break;

            if (fifo.empty() && frame->pts != AV_NOPTS_VALUE) {
                has_pts = true;
                next_pts = frame->pts;
            }

            flagon_status_t st = ensure_swr(frame.get());
            if (st == FLAGON_OK) {
                st = append_swr_output(
                    const_cast<const uint8_t *const *>(frame->extended_data),
                    frame->nb_samples);
            }
            av_frame_unref(frame.get());
            if (st != FLAGON_OK)
                return st;
        }
        return FLAGON_OK;
    }
};

extern "C" flagon_status_t flagon_audio_decoder_check(flagon_audio_codec_t codec)
{
    const AVCodecID codec_id = to_av_audio_codec(codec);
    if (codec_id == AV_CODEC_ID_NONE)
        return FLAGON_ERR_NOT_SUPPORTED;
    if (!avcodec_find_decoder(codec_id))
        return FLAGON_ERR_NOT_SUPPORTED;
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_audio_decoder_create(
    const struct flagon_audio_decoder_config *cfg,
    const void *extradata, uint32_t extradata_size,
    flagon_audio_decoder_t **out)
{
    if (!cfg || !out)
        return FLAGON_ERR_INVALID_ARG;
    *out = nullptr;

    const AVCodecID codec_id = to_av_audio_codec(cfg->codec);
    if (codec_id == AV_CODEC_ID_NONE)
        return FLAGON_ERR_NOT_SUPPORTED;

    const AVCodec *codec = avcodec_find_decoder(codec_id);
    if (!codec)
        return FLAGON_ERR_NOT_SUPPORTED;

    const SampleFormatInfo out_info = to_av_sample_fmt(cfg->output.sample_fmt);
    if (out_info.swr_fmt == AV_SAMPLE_FMT_NONE || !cfg->output.channels || !cfg->output.sample_rate)
        return FLAGON_ERR_INVALID_ARG;

    std::unique_ptr<flagon_audio_decoder> dec(new (std::nothrow) flagon_audio_decoder());
    if (!dec)
        return FLAGON_ERR_NO_MEMORY;

    dec->out_swr_fmt = out_info.swr_fmt;
    dec->out_is_24bit = out_info.is_24bit;
    dec->out_channels = cfg->output.channels;
    dec->out_rate = cfg->output.sample_rate;
    dec->out_block_align = cfg->output.channels * out_info.bytes_per_sample;
    dec->out_layout.init_from_mask_or_default(cfg->output.channels, cfg->output.channel_mask);

    dec->avctx.reset(avcodec_alloc_context3(codec));
    dec->pkt.reset(av_packet_alloc());
    dec->frame.reset(av_frame_alloc());
    if (!dec->avctx || !dec->pkt || !dec->frame)
        return FLAGON_ERR_NO_MEMORY;

    dec->avctx->sample_rate = static_cast<int>(cfg->sample_rate);
    if (cfg->channels) {
        ScopedChannelLayout in_layout;
        in_layout.init_from_mask_or_default(cfg->channels, cfg->channel_mask);
        if (av_channel_layout_copy(&dec->avctx->ch_layout, in_layout.ptr()) < 0)
            return FLAGON_ERR_NO_MEMORY;
    }
    dec->avctx->bits_per_coded_sample = static_cast<int>(cfg->bits_per_sample);
    dec->avctx->block_align = static_cast<int>(cfg->block_align);
    dec->avctx->bit_rate = static_cast<int64_t>(cfg->avg_bytes_per_sec) * 8;
    dec->avctx->pkt_timebase = AVRational{1, 10000000};

    if (!set_avctx_extradata(dec->avctx.get(), extradata, extradata_size))
        return FLAGON_ERR_NO_MEMORY;

    if (avcodec_open2(dec->avctx.get(), codec, nullptr) < 0)
        return FLAGON_ERR_FAILED;

    *out = dec.release();
    return FLAGON_OK;
}

extern "C" void flagon_audio_decoder_destroy(flagon_audio_decoder_t *dec)
{
    delete dec;
}

extern "C" flagon_status_t flagon_audio_decoder_process_input(
    flagon_audio_decoder_t *dec,
    const struct flagon_packet *pkt)
{
    if (!dec || !pkt)
        return FLAGON_ERR_INVALID_ARG;
    if (pkt->size == 0)
        return FLAGON_OK;
    if (!pkt->data)
        return FLAGON_ERR_INVALID_ARG;

    if (dec->draining) {
        avcodec_flush_buffers(dec->avctx.get());
        dec->draining = false;
    }

    av_packet_unref(dec->pkt.get());
    if (av_new_packet(dec->pkt.get(), static_cast<int>(pkt->size)) < 0)
        return FLAGON_ERR_NO_MEMORY;

    std::memcpy(dec->pkt->data, pkt->data, pkt->size);
    if (pkt->flags & FLAGON_PKT_FLAG_HAS_PTS) {
        dec->pkt->pts = pkt->pts;
        dec->pkt->dts = pkt->pts;
    } else {
        dec->pkt->pts = AV_NOPTS_VALUE;
        dec->pkt->dts = AV_NOPTS_VALUE;
    }
    dec->pkt->duration = pkt->duration;

    int ret = avcodec_send_packet(dec->avctx.get(), dec->pkt.get());
    if (ret == AVERROR(EAGAIN)) {
        const flagon_status_t st = dec->drain_frames();
        if (st != FLAGON_OK) {
            av_packet_unref(dec->pkt.get());
            return st;
        }
        ret = avcodec_send_packet(dec->avctx.get(), dec->pkt.get());
    }
    av_packet_unref(dec->pkt.get());

    if (ret < 0) {
        if (ret == AVERROR_INVALIDDATA)
            return FLAGON_OK;
        return FLAGON_ERR_FAILED;
    }

    return dec->drain_frames();
}

extern "C" flagon_status_t flagon_audio_decoder_process_output(
    flagon_audio_decoder_t *dec,
    void *dst, uint32_t dst_capacity,
    struct flagon_audio_out_info *info)
{
    if (info)
        std::memset(info, 0, sizeof(*info));
    if (!dec || !dst || !info)
        return FLAGON_ERR_INVALID_ARG;

    const flagon_status_t st = dec->drain_frames();
    if (st != FLAGON_OK)
        return st;

    if (dec->fifo.empty())
        return FLAGON_ERR_NEED_MORE_INPUT;

    const size_t max_bytes = (dst_capacity / dec->out_block_align) * dec->out_block_align;
    size_t to_copy = std::min<size_t>(dec->fifo.size(), max_bytes);
    to_copy = (to_copy / dec->out_block_align) * dec->out_block_align;
    if (to_copy == 0)
        return FLAGON_ERR_BUFFER_TOO_SMALL;

    dec->fifo.consume(static_cast<uint8_t *>(dst), to_copy);

    const uint64_t out_frames = to_copy / dec->out_block_align;
    const int64_t duration =
        av_rescale(static_cast<int64_t>(out_frames), 10000000, static_cast<int64_t>(dec->out_rate));

    info->size = static_cast<uint32_t>(to_copy);
    info->remaining = static_cast<uint32_t>(dec->fifo.size());
    info->duration = duration;
    if (dec->has_pts) {
        info->flags |= FLAGON_OUT_FLAG_HAS_PTS;
        info->pts = dec->next_pts;
        dec->next_pts += duration;
    }

    if (dec->fifo.empty())
        dec->has_pts = false;

    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_audio_decoder_drain(flagon_audio_decoder_t *dec)
{
    if (!dec)
        return FLAGON_ERR_INVALID_ARG;

    if (!dec->draining) {
        avcodec_send_packet(dec->avctx.get(), nullptr);
        dec->draining = true;
    }

    const flagon_status_t st = dec->drain_frames();
    if (st != FLAGON_OK)
        return st;

    return dec->append_swr_output(nullptr, 0);
}

extern "C" flagon_status_t flagon_audio_decoder_flush(flagon_audio_decoder_t *dec)
{
    if (!dec)
        return FLAGON_ERR_INVALID_ARG;

    avcodec_flush_buffers(dec->avctx.get());
    dec->swr.reset();
    dec->swr_in_layout.reset();
    dec->fifo.clear();
    dec->has_pts = false;
    dec->next_pts = 0;
    dec->draining = false;
    return FLAGON_OK;
}

/* ---------------- Video Decoder ---------------- */

struct flagon_video_decoder {
    UniqueAVCodecContext avctx;
    UniqueAVPacket pkt;
    UniqueAVFrame frame;
    bool has_pending_frame = false;

    UniqueSwsContext sws;
    AVPixelFormat sws_src_fmt = AV_PIX_FMT_NONE;
    int sws_src_w = 0;
    int sws_src_h = 0;
    AVPixelFormat sws_dst_fmt = AV_PIX_FMT_NONE;
    int sws_dst_w = 0;
    int sws_dst_h = 0;
    int sws_src_range = 0;
    int sws_src_cs = 0;
    int sws_dst_range = 0;
    int sws_dst_cs = 0;

    flagon_video_format output{};
    AVPixelFormat out_pix_fmt = AV_PIX_FMT_NONE;
    bool out_is_yv12 = false;
    uint32_t flags = 0;

    uint32_t stream_width = 0;
    uint32_t stream_height = 0;
    bool draining = false;

    flagon_status_t ensure_sws(const AVFrame *f, int dst_w, int dst_h) noexcept {
        int src_range = (f->color_range == AVCOL_RANGE_JPEG) ? 1 : 0;
        const AVPixelFormat src_fmt =
            normalize_sws_src_format(static_cast<AVPixelFormat>(f->format), src_range);
        const int src_cs = sws_cs_from_frame(f);
        const int dst_range = output.color_range ? 1 : 0;
        const int dst_cs = sws_colorspace_from_hint(output.color_space, static_cast<uint32_t>(dst_h));

        if (sws &&
            sws_src_fmt == src_fmt &&
            sws_src_w == f->width &&
            sws_src_h == f->height &&
            sws_dst_fmt == out_pix_fmt &&
            sws_dst_w == dst_w &&
            sws_dst_h == dst_h &&
            sws_src_range == src_range &&
            sws_src_cs == src_cs &&
            sws_dst_range == dst_range &&
            sws_dst_cs == dst_cs) {
            return FLAGON_OK;
        }

        sws.reset(sws_getContext(f->width, f->height, src_fmt,
                                 dst_w, dst_h, out_pix_fmt,
                                 SWS_BILINEAR, nullptr, nullptr, nullptr));
        if (!sws)
            return FLAGON_ERR_FAILED;

        const int *inv_table = sws_getCoefficients(src_cs);
        const int *table = sws_getCoefficients(dst_cs);
        sws_setColorspaceDetails(sws.get(), inv_table, src_range, table, dst_range,
                                 0, 1 << 16, 1 << 16);

        sws_src_fmt = src_fmt;
        sws_src_w = f->width;
        sws_src_h = f->height;
        sws_dst_fmt = out_pix_fmt;
        sws_dst_w = dst_w;
        sws_dst_h = dst_h;
        sws_src_range = src_range;
        sws_src_cs = src_cs;
        sws_dst_range = dst_range;
        sws_dst_cs = dst_cs;
        return FLAGON_OK;
    }
};

extern "C" flagon_status_t flagon_video_decoder_check(flagon_video_codec_t codec)
{
    const AVCodecID codec_id = to_av_video_codec(codec);
    if (codec_id == AV_CODEC_ID_NONE)
        return FLAGON_ERR_NOT_SUPPORTED;
    if (!avcodec_find_decoder(codec_id))
        return FLAGON_ERR_NOT_SUPPORTED;
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_video_decoder_create(
    const struct flagon_video_decoder_config *cfg,
    const void *extradata, uint32_t extradata_size,
    flagon_video_decoder_t **out)
{
    if (!cfg || !out)
        return FLAGON_ERR_INVALID_ARG;
    *out = nullptr;

    const AVCodecID codec_id = to_av_video_codec(cfg->codec);
    if (codec_id == AV_CODEC_ID_NONE)
        return FLAGON_ERR_NOT_SUPPORTED;

    const AVCodec *codec = avcodec_find_decoder(codec_id);
    if (!codec)
        return FLAGON_ERR_NOT_SUPPORTED;

    bool out_is_yv12 = false;
    const AVPixelFormat out_pix_fmt = to_av_pix_fmt(cfg->output.pix_fmt, out_is_yv12);
    if (out_pix_fmt == AV_PIX_FMT_NONE)
        return FLAGON_ERR_INVALID_ARG;

    std::unique_ptr<flagon_video_decoder> dec(new (std::nothrow) flagon_video_decoder());
    if (!dec)
        return FLAGON_ERR_NO_MEMORY;

    dec->output = cfg->output;
    dec->out_pix_fmt = out_pix_fmt;
    dec->out_is_yv12 = out_is_yv12;
    dec->flags = cfg->flags;
    dec->stream_width = cfg->output.width ? cfg->output.width : cfg->width;
    dec->stream_height = cfg->output.height ? cfg->output.height : cfg->height;

    dec->avctx.reset(avcodec_alloc_context3(codec));
    dec->pkt.reset(av_packet_alloc());
    dec->frame.reset(av_frame_alloc());
    if (!dec->avctx || !dec->pkt || !dec->frame)
        return FLAGON_ERR_NO_MEMORY;

    dec->avctx->width = static_cast<int>(cfg->width);
    dec->avctx->height = static_cast<int>(cfg->height);
    dec->avctx->codec_tag = cfg->codec_tag;
    dec->avctx->pkt_timebase = AVRational{1, 10000000};
    dec->avctx->thread_count = (cfg->flags & FLAGON_VIDEO_DEC_FLAG_LOW_LATENCY) ? 1 : 0;

    if (!set_avctx_extradata(dec->avctx.get(), extradata, extradata_size))
        return FLAGON_ERR_NO_MEMORY;

    if (avcodec_open2(dec->avctx.get(), codec, nullptr) < 0)
        return FLAGON_ERR_FAILED;

    *out = dec.release();
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_video_decoder_set_output_format(
    flagon_video_decoder_t *dec,
    const struct flagon_video_format *output)
{
    if (!dec || !output)
        return FLAGON_ERR_INVALID_ARG;

    bool out_is_yv12 = false;
    const AVPixelFormat out_pix_fmt = to_av_pix_fmt(output->pix_fmt, out_is_yv12);
    if (out_pix_fmt == AV_PIX_FMT_NONE)
        return FLAGON_ERR_INVALID_ARG;

    dec->output = *output;
    dec->out_pix_fmt = out_pix_fmt;
    dec->out_is_yv12 = out_is_yv12;
    if (output->width && output->height) {
        dec->stream_width = output->width;
        dec->stream_height = output->height;
    }
    return FLAGON_OK;
}

extern "C" void flagon_video_decoder_destroy(flagon_video_decoder_t *dec)
{
    delete dec;
}

extern "C" flagon_status_t flagon_video_decoder_process_input(
    flagon_video_decoder_t *dec,
    const struct flagon_packet *pkt)
{
    if (!dec || !pkt)
        return FLAGON_ERR_INVALID_ARG;
    if (pkt->size == 0)
        return FLAGON_OK;
    if (!pkt->data)
        return FLAGON_ERR_INVALID_ARG;

    if (dec->draining) {
        avcodec_flush_buffers(dec->avctx.get());
        av_frame_unref(dec->frame.get());
        dec->has_pending_frame = false;
        dec->draining = false;
    }

    av_packet_unref(dec->pkt.get());
    if (av_new_packet(dec->pkt.get(), static_cast<int>(pkt->size)) < 0)
        return FLAGON_ERR_NO_MEMORY;

    std::memcpy(dec->pkt->data, pkt->data, pkt->size);
    if (pkt->flags & FLAGON_PKT_FLAG_HAS_PTS) {
        dec->pkt->pts = pkt->pts;
        dec->pkt->dts = pkt->pts;
    } else {
        dec->pkt->pts = AV_NOPTS_VALUE;
        dec->pkt->dts = AV_NOPTS_VALUE;
    }
    dec->pkt->duration = pkt->duration;

    int ret = avcodec_send_packet(dec->avctx.get(), dec->pkt.get());
    if (ret == AVERROR(EAGAIN) && !dec->has_pending_frame) {
        const int recv_ret = avcodec_receive_frame(dec->avctx.get(), dec->frame.get());
        if (recv_ret == 0) {
            dec->has_pending_frame = true;
            ret = avcodec_send_packet(dec->avctx.get(), dec->pkt.get());
        }
    }
    av_packet_unref(dec->pkt.get());

    if (ret == AVERROR(EAGAIN))
        return FLAGON_ERR_BUSY;
    if (ret < 0) {
        if (ret == AVERROR_INVALIDDATA)
            return FLAGON_OK;
        return FLAGON_ERR_FAILED;
    }

    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_video_decoder_process_output(
    flagon_video_decoder_t *dec,
    void *dst, uint32_t dst_capacity,
    int32_t dst_stride,
    struct flagon_video_out_info *info)
{
    if (info)
        std::memset(info, 0, sizeof(*info));
    if (!dec || !dst || !info)
        return FLAGON_ERR_INVALID_ARG;

    if (!dec->has_pending_frame) {
        const int ret = avcodec_receive_frame(dec->avctx.get(), dec->frame.get());
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF)
            return FLAGON_ERR_NEED_MORE_INPUT;
        if (ret < 0)
            return FLAGON_ERR_FAILED;
        dec->has_pending_frame = true;
    }

    AVFrame *f = dec->frame.get();
    if (f->width <= 0 || f->height <= 0) {
        av_frame_unref(f);
        dec->has_pending_frame = false;
        return FLAGON_ERR_NEED_MORE_INPUT;
    }

    const uint32_t expected_w =
        (dec->flags & FLAGON_VIDEO_DEC_FLAG_ALIGN_16)
            ? ((static_cast<uint32_t>(f->width) + 15u) & ~15u)
            : static_cast<uint32_t>(f->width);
    const uint32_t expected_h =
        (dec->flags & FLAGON_VIDEO_DEC_FLAG_ALIGN_16)
            ? ((static_cast<uint32_t>(f->height) + 15u) & ~15u)
            : static_cast<uint32_t>(f->height);

    if (dec->stream_width != expected_w || dec->stream_height != expected_h) {
        dec->stream_width = expected_w;
        dec->stream_height = expected_h;
        info->width = static_cast<uint32_t>(f->width);
        info->height = static_cast<uint32_t>(f->height);
        /* Keep has_pending_frame = true so caller receives this frame after SetOutputType. */
        return FLAGON_ERR_MEDIA_CHANGED;
    }

    const uint32_t out_w = dec->output.width ? dec->output.width : expected_w;
    const uint32_t out_h = dec->output.height ? dec->output.height : expected_h;

    int scale_w = 0, scale_h = 0;
    if ((dec->flags & FLAGON_VIDEO_DEC_FLAG_ALIGN_16) &&
        out_w >= static_cast<uint32_t>(f->width) &&
        out_h >= static_cast<uint32_t>(f->height) &&
        out_w == expected_w && out_h == expected_h) {
        scale_w = f->width;
        scale_h = f->height;
    } else {
        scale_w = static_cast<int>(out_w);
        scale_h = static_cast<int>(out_h);
    }

    const int32_t stride =
        dst_stride ? dst_stride
                   : (dec->output.stride ? dec->output.stride
                                         : default_stride_for_format(dec->out_pix_fmt, out_w));

    uint8_t *dst_planes[4];
    int dst_linesizes[4];
    uint32_t dst_size = 0;
    if (!setup_video_planes(dec->out_pix_fmt, dec->out_is_yv12, out_w, out_h, stride,
                            static_cast<uint8_t *>(dst), dst_capacity,
                            dst_planes, dst_linesizes, &dst_size))
        return FLAGON_ERR_BUFFER_TOO_SMALL;

    const flagon_status_t st = dec->ensure_sws(f, scale_w, scale_h);
    if (st != FLAGON_OK)
        return st;

    const int ret = sws_scale(dec->sws.get(),
                              const_cast<const uint8_t *const *>(f->data), f->linesize,
                              0, f->height, dst_planes, dst_linesizes);
    if (ret <= 0)
        return FLAGON_ERR_FAILED;

    if ((dec->flags & FLAGON_VIDEO_DEC_FLAG_EDGE_REPLICATE) &&
        (static_cast<uint32_t>(scale_w) < out_w || static_cast<uint32_t>(scale_h) < out_h)) {
        replicate_video_edges(dec->out_pix_fmt, dst_planes, dst_linesizes,
                              static_cast<uint32_t>(scale_w), static_cast<uint32_t>(scale_h),
                              out_w, out_h);
    }

    info->size = dst_size;
    info->width = static_cast<uint32_t>(f->width);
    info->height = static_cast<uint32_t>(f->height);
    if (f->pts != AV_NOPTS_VALUE) {
        info->flags |= FLAGON_OUT_FLAG_HAS_PTS;
        info->pts = f->pts;
    }
    info->duration = f->duration > 0 ? f->duration : 0;
    if (f->flags & AV_FRAME_FLAG_KEY)
        info->flags |= FLAGON_OUT_FLAG_KEYFRAME;

    av_frame_unref(f);
    dec->has_pending_frame = false;
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_video_decoder_drain(flagon_video_decoder_t *dec)
{
    if (!dec)
        return FLAGON_ERR_INVALID_ARG;
    if (!dec->draining) {
        avcodec_send_packet(dec->avctx.get(), nullptr);
        dec->draining = true;
    }
    return FLAGON_OK;
}

extern "C" flagon_status_t flagon_video_decoder_flush(flagon_video_decoder_t *dec)
{
    if (!dec)
        return FLAGON_ERR_INVALID_ARG;
    avcodec_flush_buffers(dec->avctx.get());
    av_frame_unref(dec->frame.get());
    dec->has_pending_frame = false;
    dec->draining = false;
    return FLAGON_OK;
}
