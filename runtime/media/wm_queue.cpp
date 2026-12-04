/*
 * Flagon Media Engine — C++26 + RAII per-stream sample queue for wmvcore.
 *
 * Uses a malloc-backed C++26 allocator and placement-new so the compiled static
 * library links into pure C Wine PE DLLs with zero C++ runtime dependencies,
 * while remaining fully checked by ASan/UBSan under native host tests.
 */

#if defined(_WIN32) && !defined(_LIBCPP_VERBOSE_ABORT)
#define _LIBCPP_VERBOSE_ABORT(...) __builtin_trap()
#endif

#include "wm_queue.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <new>
#include <vector>

namespace {

template <typename T>
struct MallocAllocator {
    using value_type = T;

    constexpr MallocAllocator() noexcept = default;
    template <typename U>
    constexpr MallocAllocator(const MallocAllocator<U> &) noexcept {}

    [[nodiscard]] T *allocate(std::size_t n) noexcept {
        if (n > static_cast<std::size_t>(-1) / sizeof(T)) {
            __builtin_trap();
        }
        const std::size_t bytes = n ? n * sizeof(T) : sizeof(T);
        void *p = std::malloc(bytes);
        if (!p) {
            __builtin_trap();
        }
        return static_cast<T *>(p);
    }

    void deallocate(T *p, std::size_t) noexcept {
        std::free(p);
    }

    template <typename U>
    bool operator==(const MallocAllocator<U> &) const noexcept {
        return true;
    }
};

using ByteVector = std::vector<uint8_t, MallocAllocator<uint8_t>>;

struct WmSample {
    ByteVector data;
    uint32_t offset = 0;
    uint64_t pts = 0;
    uint64_t duration = 0;
    uint32_t flags = 0;

    [[nodiscard]] uint64_t current_pts() const noexcept {
        if (!data.empty() && offset > 0) {
            return pts + (duration * static_cast<uint64_t>(offset)) /
                             static_cast<uint64_t>(data.size());
        }
        return pts;
    }
};

using SampleDeque = std::deque<WmSample, MallocAllocator<WmSample>>;

}  // namespace

struct flagon_wm_queue {
    SampleDeque samples;
    uint64_t next_audio_pts = 0;
};

#define FLAGON_WM_API __attribute__((visibility("default")))

extern "C" {

FLAGON_WM_API flagon_wm_queue_t *flagon_wm_queue_create(void) {
    void *mem = std::malloc(sizeof(flagon_wm_queue));
    if (!mem) {
        return nullptr;
    }
    return ::new (mem) flagon_wm_queue{};
}

FLAGON_WM_API void flagon_wm_queue_destroy(flagon_wm_queue_t *q) {
    if (!q) {
        return;
    }
    q->~flagon_wm_queue();
    std::free(q);
}

FLAGON_WM_API int flagon_wm_queue_push(flagon_wm_queue_t *q, const void *data,
                                       uint32_t size, uint64_t pts,
                                       uint64_t duration, uint32_t flags) {
    if (!q || (size > 0 && !data)) {
        return 0;
    }

    WmSample sample;
    sample.pts = pts;
    sample.duration = duration;
    sample.flags = flags;
    if (size > 0) {
        const auto *bytes = static_cast<const uint8_t *>(data);
        sample.data.assign(bytes, bytes + size);
    }

    q->samples.push_back(std::move(sample));
    return 1;
}

FLAGON_WM_API int flagon_wm_queue_push_audio(flagon_wm_queue_t *q,
                                             const void *data, uint32_t size,
                                             int has_pts, uint64_t pts,
                                             uint64_t duration,
                                             uint32_t flags) {
    if (!q || (size > 0 && !data)) {
        return 0;
    }

    uint64_t effective_pts;
    if (has_pts && (pts > 0 || q->next_audio_pts == 0)) {
        effective_pts = pts;
    } else {
        effective_pts = q->next_audio_pts;
    }
    q->next_audio_pts = effective_pts + duration;

    return flagon_wm_queue_push(q, data, size, effective_pts, duration, flags);
}

FLAGON_WM_API void flagon_wm_queue_clear(flagon_wm_queue_t *q) {
    if (!q) {
        return;
    }
    q->samples.clear();
    q->next_audio_pts = 0;
}

FLAGON_WM_API int flagon_wm_queue_empty(const flagon_wm_queue_t *q) {
    return (!q || q->samples.empty()) ? 1 : 0;
}

FLAGON_WM_API int flagon_wm_queue_peek_pts(const flagon_wm_queue_t *q,
                                           uint64_t *out_pts) {
    if (!q || q->samples.empty()) {
        return 0;
    }
    if (out_pts) {
        *out_pts = q->samples.front().current_pts();
    }
    return 1;
}

FLAGON_WM_API int flagon_wm_queue_detach_head(flagon_wm_queue_t *q,
                                              uint32_t max_chunk,
                                              uint32_t block_align,
                                              flagon_wm_chunk_t *out_chunk) {
    if (!q || !out_chunk) {
        return -1;
    }
    std::memset(out_chunk, 0, sizeof(*out_chunk));

    if (q->samples.empty()) {
        return 0;
    }

    WmSample &s = q->samples.front();
    const uint32_t total = static_cast<uint32_t>(s.data.size());
    const uint32_t avail = total - s.offset;
    uint32_t chunk = avail;

    if (max_chunk > 0 && chunk > max_chunk) {
        const uint32_t align = block_align ? block_align : 1u;
        chunk = max_chunk - (max_chunk % align);
        if (chunk == 0) {
            chunk = std::min(avail, max_chunk);
        }
    }

    uint8_t *buf = nullptr;
    if (chunk > 0) {
        buf = static_cast<uint8_t *>(std::malloc(chunk));
        if (!buf) {
            return -1;
        }
        std::memcpy(buf, s.data.data() + s.offset, chunk);
    }

    out_chunk->data = buf;
    out_chunk->size = chunk;
    if (total > 0) {
        out_chunk->pts =
            s.pts + (s.duration * static_cast<uint64_t>(s.offset)) /
                        static_cast<uint64_t>(total);
        out_chunk->duration =
            (s.duration * static_cast<uint64_t>(chunk)) /
            static_cast<uint64_t>(total);
    } else {
        out_chunk->pts = s.pts;
        out_chunk->duration = s.duration;
    }
    out_chunk->flags = s.flags;

    s.offset += chunk;
    s.flags &= ~FLAGON_WM_SF_DISCONTINUITY;
    if (s.offset >= total) {
        q->samples.pop_front();
    }

    return 1;
}

FLAGON_WM_API void flagon_wm_chunk_free(flagon_wm_chunk_t *chunk) {
    if (!chunk) {
        return;
    }
    std::free(chunk->data);
    std::memset(chunk, 0, sizeof(*chunk));
}

}  // extern "C"
