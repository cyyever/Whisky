/*
 * C++26 RAII wrappers for FFmpeg resources and shared media helpers.
 * Built with -std=c++26 -fno-exceptions -fno-rtti.
 */

#ifndef FLAGON_MEDIA_FFMPEG_RAII_HPP
#define FLAGON_MEDIA_FFMPEG_RAII_HPP

#include "flagon_media.h"

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <new>
#include <utility>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/imgutils.h>
#include <libavutil/mathematics.h>
#include <libavutil/mem.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}

namespace flagon::media {

/* ---------------- Stateless FFmpeg RAII Deleters ---------------- */

struct AVCodecContextDeleter {
    void operator()(AVCodecContext *p) const noexcept {
        if (p) avcodec_free_context(&p);
    }
};

struct AVFrameDeleter {
    void operator()(AVFrame *p) const noexcept {
        if (p) av_frame_free(&p);
    }
};

struct AVPacketDeleter {
    void operator()(AVPacket *p) const noexcept {
        if (p) av_packet_free(&p);
    }
};

struct SwsContextDeleter {
    void operator()(SwsContext *p) const noexcept {
        if (p) sws_freeContext(p);
    }
};

struct SwrContextDeleter {
    void operator()(SwrContext *p) const noexcept {
        if (p) swr_free(&p);
    }
};

struct AVAudioFifoDeleter {
    void operator()(AVAudioFifo *p) const noexcept {
        if (p) av_audio_fifo_free(p);
    }
};

struct AVMallocDeleter {
    void operator()(void *p) const noexcept {
        if (p) av_free(p);
    }
};

using UniqueAVCodecContext = std::unique_ptr<AVCodecContext, AVCodecContextDeleter>;
using UniqueAVFrame        = std::unique_ptr<AVFrame, AVFrameDeleter>;
using UniqueAVPacket       = std::unique_ptr<AVPacket, AVPacketDeleter>;
using UniqueSwsContext     = std::unique_ptr<SwsContext, SwsContextDeleter>;
using UniqueSwrContext     = std::unique_ptr<SwrContext, SwrContextDeleter>;
using UniqueAVAudioFifo    = std::unique_ptr<AVAudioFifo, AVAudioFifoDeleter>;
using UniqueAVMem          = std::unique_ptr<void, AVMallocDeleter>;

/* ---------------- Scoped AVChannelLayout ---------------- */

class ScopedChannelLayout {
public:
    ScopedChannelLayout() noexcept = default;
    ~ScopedChannelLayout() noexcept { reset(); }

    ScopedChannelLayout(const ScopedChannelLayout &) = delete;
    ScopedChannelLayout &operator=(const ScopedChannelLayout &) = delete;

    ScopedChannelLayout(ScopedChannelLayout &&other) noexcept : layout_(other.layout_) {
        other.layout_ = {};
    }

    ScopedChannelLayout &operator=(ScopedChannelLayout &&other) noexcept {
        if (this != &other) {
            reset();
            layout_ = other.layout_;
            other.layout_ = {};
        }
        return *this;
    }

    void reset() noexcept {
        av_channel_layout_uninit(&layout_);
        layout_ = {};
    }

    void init_from_mask_or_default(uint32_t channels, uint32_t mask) noexcept {
        reset();
        if (mask && av_channel_layout_from_mask(&layout_, mask) == 0 &&
            layout_.nb_channels == static_cast<int>(channels)) {
            return;
        }
        reset();
        av_channel_layout_default(&layout_, static_cast<int>(channels));
    }

    [[nodiscard]] bool copy_from(const AVChannelLayout &src) noexcept {
        reset();
        return av_channel_layout_copy(&layout_, &src) == 0;
    }

    [[nodiscard]] bool equals(const ScopedChannelLayout &other) const noexcept {
        return av_channel_layout_compare(&layout_, &other.layout_) == 0;
    }

    [[nodiscard]] AVChannelLayout *ptr() noexcept { return &layout_; }
    [[nodiscard]] const AVChannelLayout *ptr() const noexcept { return &layout_; }
    [[nodiscard]] const AVChannelLayout &ref() const noexcept { return layout_; }
    [[nodiscard]] int nb_channels() const noexcept { return layout_.nb_channels; }

private:
    AVChannelLayout layout_{};
};

/* ---------------- Exception-Free Byte FIFO ---------------- */

class ByteFifo {
public:
    explicit ByteFifo(size_t initial_growth = 16384) noexcept : min_growth_(initial_growth) {}
    ~ByteFifo() noexcept { std::free(buf_); }

    ByteFifo(const ByteFifo &) = delete;
    ByteFifo &operator=(const ByteFifo &) = delete;

    [[nodiscard]] bool append(const uint8_t *data, size_t len) noexcept {
        if (len == 0) return true;

        if (head_ > 0 && head_ + len_ + len > cap_) {
            if (len_ > 0) std::memmove(buf_, buf_ + head_, len_);
            head_ = 0;
        }
        if (head_ + len_ + len > cap_) {
            size_t new_cap = cap_ ? cap_ * 2 : min_growth_;
            while (new_cap < len_ + len) new_cap *= 2;
            auto *new_buf = static_cast<uint8_t *>(std::realloc(buf_, new_cap));
            if (!new_buf) return false;
            buf_ = new_buf;
            cap_ = new_cap;
        }
        std::memcpy(buf_ + head_ + len_, data, len);
        len_ += len;
        return true;
    }

    size_t consume(uint8_t *dst, size_t bytes) noexcept {
        if (bytes > len_) bytes = len_;
        if (bytes > 0) {
            std::memcpy(dst, buf_ + head_, bytes);
            head_ += bytes;
            len_ -= bytes;
            if (len_ == 0) head_ = 0;
        }
        return bytes;
    }

    void clear() noexcept {
        head_ = 0;
        len_ = 0;
    }

    [[nodiscard]] size_t size() const noexcept { return len_; }
    [[nodiscard]] bool empty() const noexcept { return len_ == 0; }

private:
    uint8_t *buf_ = nullptr;
    size_t cap_ = 0;
    size_t head_ = 0;
    size_t len_ = 0;
    size_t min_growth_;
};

/* ---------------- Shared Format & Plane Helpers ---------------- */

inline AVPixelFormat to_av_pix_fmt(flagon_pix_fmt_t fmt, bool &is_yv12) noexcept {
    is_yv12 = false;
    switch (fmt) {
    case FLAGON_PIX_FMT_NV12:   return AV_PIX_FMT_NV12;
    case FLAGON_PIX_FMT_I420:   return AV_PIX_FMT_YUV420P;
    case FLAGON_PIX_FMT_YV12:   is_yv12 = true; return AV_PIX_FMT_YUV420P;
    case FLAGON_PIX_FMT_YUY2:   return AV_PIX_FMT_YUYV422;
    case FLAGON_PIX_FMT_UYVY:   return AV_PIX_FMT_UYVY422;
    case FLAGON_PIX_FMT_YVYU:   return AV_PIX_FMT_YVYU422;
    case FLAGON_PIX_FMT_AYUV:   return AV_PIX_FMT_VUYA;
    case FLAGON_PIX_FMT_BGRA:   return AV_PIX_FMT_BGRA;
    case FLAGON_PIX_FMT_RGBA:   return AV_PIX_FMT_RGBA;
    case FLAGON_PIX_FMT_BGR24:  return AV_PIX_FMT_BGR24;
    case FLAGON_PIX_FMT_RGB565: return AV_PIX_FMT_RGB565LE;
    case FLAGON_PIX_FMT_RGB555: return AV_PIX_FMT_RGB555LE;
    case FLAGON_PIX_FMT_GRAY8:  return AV_PIX_FMT_GRAY8;
    default:                    return AV_PIX_FMT_NONE;
    }
}

inline int32_t default_stride_for_format(AVPixelFormat fmt, uint32_t width) noexcept {
    switch (fmt) {
    case AV_PIX_FMT_NV12:
    case AV_PIX_FMT_YUV420P:
    case AV_PIX_FMT_GRAY8:
        return static_cast<int32_t>(width);
    case AV_PIX_FMT_YUYV422:
    case AV_PIX_FMT_UYVY422:
    case AV_PIX_FMT_YVYU422:
    case AV_PIX_FMT_RGB565LE:
    case AV_PIX_FMT_RGB555LE:
        return static_cast<int32_t>(width * 2);
    case AV_PIX_FMT_BGR24:
        return static_cast<int32_t>((width * 3 + 3) & ~3u);
    case AV_PIX_FMT_BGRA:
    case AV_PIX_FMT_BGR0:
    case AV_PIX_FMT_RGBA:
    case AV_PIX_FMT_VUYA:
        return static_cast<int32_t>(width * 4);
    default:
        return 0;
    }
}

inline bool setup_video_planes(AVPixelFormat fmt, bool is_yv12, uint32_t width, uint32_t height,
                               int32_t stride, uint8_t *buf, uint32_t buf_size,
                               uint8_t *planes[4], int linesizes[4],
                               uint32_t *out_required = nullptr) noexcept {
    const uint32_t abs_stride =
        stride < 0 ? static_cast<uint32_t>(-static_cast<int64_t>(stride))
                   : static_cast<uint32_t>(stride);
    uint64_t required = 0;

    for (int i = 0; i < 4; ++i) {
        planes[i] = nullptr;
        linesizes[i] = 0;
    }

    if (!abs_stride || !width || !height) return false;

    switch (fmt) {
    case AV_PIX_FMT_NV12:
        required = static_cast<uint64_t>(abs_stride) * height +
                   static_cast<uint64_t>(abs_stride) * ((height + 1) / 2);
        if (buf_size < required) return false;
        planes[0] = buf;
        planes[1] = buf + static_cast<size_t>(abs_stride) * height;
        linesizes[0] = static_cast<int>(abs_stride);
        linesizes[1] = static_cast<int>(abs_stride);
        break;

    case AV_PIX_FMT_YUV420P: {
        const uint32_t uv_stride = (abs_stride + 1) / 2;
        const uint32_t uv_height = (height + 1) / 2;
        required = static_cast<uint64_t>(abs_stride) * height +
                   2 * static_cast<uint64_t>(uv_stride) * uv_height;
        if (buf_size < required) return false;
        planes[0] = buf;
        if (is_yv12) {
            planes[2] = buf + static_cast<size_t>(abs_stride) * height;
            planes[1] = planes[2] + static_cast<size_t>(uv_stride) * uv_height;
        } else {
            planes[1] = buf + static_cast<size_t>(abs_stride) * height;
            planes[2] = planes[1] + static_cast<size_t>(uv_stride) * uv_height;
        }
        linesizes[0] = static_cast<int>(abs_stride);
        linesizes[1] = static_cast<int>(uv_stride);
        linesizes[2] = static_cast<int>(uv_stride);
        break;
    }

    default:
        required = static_cast<uint64_t>(abs_stride) * height;
        if (buf_size < required) return false;
        if (stride < 0) {
            /* Bottom-up RGB: row 0 is at the last row in memory, stride is negative. */
            planes[0] = buf + static_cast<size_t>(abs_stride) * (height - 1);
            linesizes[0] = static_cast<int>(stride);
        } else {
            planes[0] = buf;
            linesizes[0] = static_cast<int>(abs_stride);
        }
        break;
    }

    if (out_required) *out_required = static_cast<uint32_t>(required);
    return true;
}

inline int sws_colorspace_from_hint(uint32_t hint, uint32_t height) noexcept {
    if (hint == 2) return SWS_CS_ITU709;
    if (hint == 1) return SWS_CS_ITU601;
    return height >= 720 ? SWS_CS_ITU709 : SWS_CS_ITU601;
}

struct SampleFormatInfo {
    AVSampleFormat swr_fmt = AV_SAMPLE_FMT_NONE;
    uint32_t bytes_per_sample = 0;
    bool is_24bit = false;
};

inline SampleFormatInfo to_av_sample_fmt(flagon_sample_fmt_t fmt) noexcept {
    switch (fmt) {
    case FLAGON_SAMPLE_FMT_U8:  return {AV_SAMPLE_FMT_U8,  1, false};
    case FLAGON_SAMPLE_FMT_S16: return {AV_SAMPLE_FMT_S16, 2, false};
    case FLAGON_SAMPLE_FMT_S24: return {AV_SAMPLE_FMT_S32, 3, true};
    case FLAGON_SAMPLE_FMT_S32: return {AV_SAMPLE_FMT_S32, 4, false};
    case FLAGON_SAMPLE_FMT_F32: return {AV_SAMPLE_FMT_FLT, 4, false};
    case FLAGON_SAMPLE_FMT_F64: return {AV_SAMPLE_FMT_DBL, 8, false};
    default:                    return {AV_SAMPLE_FMT_NONE, 0, false};
    }
}

/* Unpack 24-bit little-endian PCM samples into top 24 bits of signed 32-bit integers. */
inline void unpack_s24_to_s32(const uint8_t *src, int32_t *dst, size_t total_samples) noexcept {
    for (size_t i = 0; i < total_samples; ++i) {
        const uint8_t *p = src + i * 3;
        dst[i] = static_cast<int32_t>((static_cast<uint32_t>(p[0]) << 8) |
                                      (static_cast<uint32_t>(p[1]) << 16) |
                                      (static_cast<uint32_t>(p[2]) << 24));
    }
}

/* Pack top 24 bits of signed 32-bit integers into 24-bit little-endian PCM samples. */
inline void pack_s32_to_s24(const int32_t *src, uint8_t *dst, size_t total_samples) noexcept {
    for (size_t i = 0; i < total_samples; ++i) {
        const uint32_t v = static_cast<uint32_t>(src[i]) >> 8;
        dst[i * 3 + 0] = static_cast<uint8_t>(v & 0xffu);
        dst[i * 3 + 1] = static_cast<uint8_t>((v >> 8) & 0xffu);
        dst[i * 3 + 2] = static_cast<uint8_t>((v >> 16) & 0xffu);
    }
}

} /* namespace flagon::media */

#endif /* FLAGON_MEDIA_FFMPEG_RAII_HPP */
