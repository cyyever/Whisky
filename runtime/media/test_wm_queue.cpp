/*
 * Native ASan+UBSan unit tests for runtime/media/wm_queue.{h,cpp}.
 */

#include "wm_queue.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

int g_failures = 0;

#define CHECK(cond)                                                            \
    do {                                                                       \
        if (!(cond)) {                                                         \
            std::fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__,     \
                         #cond);                                               \
            ++g_failures;                                                      \
            return;                                                            \
        }                                                                      \
    } while (0)

void test_empty_and_null() {
    CHECK(flagon_wm_queue_empty(nullptr) == 1);
    uint64_t pts = 999;
    CHECK(flagon_wm_queue_peek_pts(nullptr, &pts) == 0);
    CHECK(pts == 999);

    flagon_wm_chunk_t chunk{};
    CHECK(flagon_wm_queue_detach_head(nullptr, 0, 0, &chunk) == -1);
    flagon_wm_chunk_free(nullptr);
    flagon_wm_queue_clear(nullptr);
    flagon_wm_queue_destroy(nullptr);

    flagon_wm_queue_t *q = flagon_wm_queue_create();
    CHECK(q != nullptr);
    CHECK(flagon_wm_queue_empty(q) == 1);
    CHECK(flagon_wm_queue_peek_pts(q, &pts) == 0);
    CHECK(flagon_wm_queue_detach_head(q, 0, 0, &chunk) == 0);
    CHECK(flagon_wm_queue_detach_head(q, 0, 0, nullptr) == -1);
    CHECK(flagon_wm_queue_push(q, nullptr, 4, 0, 0, 0) == 0);
    CHECK(flagon_wm_queue_push_audio(q, nullptr, 4, 1, 0, 0, 0) == 0);

    flagon_wm_queue_destroy(q);
}

void test_fifo_order_and_copy_semantics() {
    flagon_wm_queue_t *q = flagon_wm_queue_create();
    CHECK(q != nullptr);

    uint8_t buf1[4] = {0x11, 0x22, 0x33, 0x44};
    uint8_t buf2[3] = {0xAA, 0xBB, 0xCC};

    CHECK(flagon_wm_queue_push(q, buf1, sizeof(buf1), 1000, 333333,
                               FLAGON_WM_SF_CLEANPOINT | FLAGON_WM_SF_DISCONTINUITY) == 1);
    /* Mutate caller buffer to verify queue copied the bytes. */
    std::memset(buf1, 0, sizeof(buf1));

    CHECK(flagon_wm_queue_push(q, buf2, sizeof(buf2), 334333, 333333, 0) == 1);
    CHECK(flagon_wm_queue_push(q, nullptr, 0, 667666, 0, FLAGON_WM_SF_CLEANPOINT) == 1);

    CHECK(flagon_wm_queue_empty(q) == 0);

    uint64_t pts = 0;
    CHECK(flagon_wm_queue_peek_pts(q, &pts) == 1);
    CHECK(pts == 1000);

    flagon_wm_chunk_t c{};
    CHECK(flagon_wm_queue_detach_head(q, 0, 0, &c) == 1);
    CHECK(c.size == 4);
    CHECK(c.data != nullptr);
    CHECK(c.data[0] == 0x11 && c.data[1] == 0x22 && c.data[2] == 0x33 && c.data[3] == 0x44);
    CHECK(c.pts == 1000);
    CHECK(c.duration == 333333);
    CHECK(c.flags == (FLAGON_WM_SF_CLEANPOINT | FLAGON_WM_SF_DISCONTINUITY));
    flagon_wm_chunk_free(&c);
    CHECK(c.data == nullptr && c.size == 0);

    CHECK(flagon_wm_queue_peek_pts(q, &pts) == 1);
    CHECK(pts == 334333);
    CHECK(flagon_wm_queue_detach_head(q, 0, 0, &c) == 1);
    CHECK(c.size == 3);
    CHECK(c.data[0] == 0xAA && c.data[1] == 0xBB && c.data[2] == 0xCC);
    CHECK(c.pts == 334333);
    CHECK(c.flags == 0);
    flagon_wm_chunk_free(&c);

    /* Zero-length sample */
    CHECK(flagon_wm_queue_detach_head(q, 0, 0, &c) == 1);
    CHECK(c.size == 0 && c.data == nullptr);
    CHECK(c.pts == 667666);
    CHECK(c.flags == FLAGON_WM_SF_CLEANPOINT);
    flagon_wm_chunk_free(&c);

    CHECK(flagon_wm_queue_empty(q) == 1);
    flagon_wm_queue_destroy(q);
}

void test_audio_chunk_splitting_and_alignment() {
    flagon_wm_queue_t *q = flagon_wm_queue_create();
    CHECK(q != nullptr);

    /* 20 bytes of stereo 16-bit PCM (block_align = 4), max_chunk = 10 -> aligned chunk = 8 */
    std::vector<uint8_t> pcm(20);
    for (size_t i = 0; i < pcm.size(); ++i) {
        pcm[i] = static_cast<uint8_t>(i + 1);
    }

    const uint64_t base_pts = 10000;
    const uint64_t total_dur = 2000; /* 100 per byte */
    CHECK(flagon_wm_queue_push(q, pcm.data(), static_cast<uint32_t>(pcm.size()),
                               base_pts, total_dur,
                               FLAGON_WM_SF_CLEANPOINT | FLAGON_WM_SF_DISCONTINUITY) == 1);

    /* Chunk 1: bytes [0..8), pts=10000, dur=800, retains DISCONTINUITY */
    flagon_wm_chunk_t c{};
    uint64_t peek = 0;
    CHECK(flagon_wm_queue_peek_pts(q, &peek) == 1);
    CHECK(peek == 10000);

    CHECK(flagon_wm_queue_detach_head(q, 10, 4, &c) == 1);
    CHECK(c.size == 8);
    CHECK(c.pts == 10000);
    CHECK(c.duration == 800);
    CHECK(c.flags == (FLAGON_WM_SF_CLEANPOINT | FLAGON_WM_SF_DISCONTINUITY));
    for (uint32_t i = 0; i < 8; ++i) CHECK(c.data[i] == i + 1);
    flagon_wm_chunk_free(&c);

    /* Chunk 2: bytes [8..16), pts=10800, dur=800, DISCONTINUITY cleared */
    CHECK(flagon_wm_queue_peek_pts(q, &peek) == 1);
    CHECK(peek == 10800);

    CHECK(flagon_wm_queue_detach_head(q, 10, 4, &c) == 1);
    CHECK(c.size == 8);
    CHECK(c.pts == 10800);
    CHECK(c.duration == 800);
    CHECK(c.flags == FLAGON_WM_SF_CLEANPOINT);
    for (uint32_t i = 0; i < 8; ++i) CHECK(c.data[i] == i + 9);
    flagon_wm_chunk_free(&c);

    /* Chunk 3: tail bytes [16..20), pts=11600, dur=400 */
    CHECK(flagon_wm_queue_peek_pts(q, &peek) == 1);
    CHECK(peek == 11600);

    CHECK(flagon_wm_queue_detach_head(q, 10, 4, &c) == 1);
    CHECK(c.size == 4);
    CHECK(c.pts == 11600);
    CHECK(c.duration == 400);
    CHECK(c.flags == FLAGON_WM_SF_CLEANPOINT);
    for (uint32_t i = 0; i < 4; ++i) CHECK(c.data[i] == i + 17);
    flagon_wm_chunk_free(&c);

    CHECK(flagon_wm_queue_empty(q) == 1);

    /* Edge case: block_align > max_chunk falls back to min(avail, max_chunk) */
    uint8_t small[6] = {1, 2, 3, 4, 5, 6};
    CHECK(flagon_wm_queue_push(q, small, sizeof(small), 500, 600, 0) == 1);
    CHECK(flagon_wm_queue_detach_head(q, 3, 8, &c) == 1);
    CHECK(c.size == 3);
    CHECK(c.pts == 500);
    CHECK(c.duration == 300);
    flagon_wm_chunk_free(&c);
    CHECK(flagon_wm_queue_detach_head(q, 3, 8, &c) == 1);
    CHECK(c.size == 3);
    CHECK(c.pts == 800);
    CHECK(c.duration == 300);
    flagon_wm_chunk_free(&c);
    CHECK(flagon_wm_queue_empty(q) == 1);

    flagon_wm_queue_destroy(q);
}

void test_monotonic_audio_pts_and_clear_reset() {
    flagon_wm_queue_t *q = flagon_wm_queue_create();
    CHECK(q != nullptr);

    const uint8_t sample[4] = {0, 1, 2, 3};

    /* 1. Initial sample with pts=0 when next_audio_pts==0 -> uses 0, next=1000 */
    CHECK(flagon_wm_queue_push_audio(q, sample, 4, 1, 0, 1000, FLAGON_WM_SF_CLEANPOINT) == 1);
    /* 2. Decoder outputs pts=0 again -> uses next_audio_pts (1000), next=2000 */
    CHECK(flagon_wm_queue_push_audio(q, sample, 4, 1, 0, 1000, FLAGON_WM_SF_CLEANPOINT) == 1);
    /* 3. Decoder outputs no PTS -> uses next_audio_pts (2000), next=3500 */
    CHECK(flagon_wm_queue_push_audio(q, sample, 4, 0, 99999, 1500, FLAGON_WM_SF_CLEANPOINT) == 1);
    /* 4. Decoder outputs explicit non-zero PTS=5000 -> uses 5000, next=6000 */
    CHECK(flagon_wm_queue_push_audio(q, sample, 4, 1, 5000, 1000, FLAGON_WM_SF_CLEANPOINT) == 1);
    /* 5. Decoder outputs pts=0 again -> uses next_audio_pts (6000), next=7000 */
    CHECK(flagon_wm_queue_push_audio(q, sample, 4, 1, 0, 1000, FLAGON_WM_SF_CLEANPOINT) == 1);

    const uint64_t expected_pts[5] = {0, 1000, 2000, 5000, 6000};
    for (int i = 0; i < 5; ++i) {
        flagon_wm_chunk_t c{};
        CHECK(flagon_wm_queue_detach_head(q, 0, 0, &c) == 1);
        CHECK(c.pts == expected_pts[i]);
        flagon_wm_chunk_free(&c);
    }
    CHECK(flagon_wm_queue_empty(q) == 1);

    /* Clear resets next_audio_pts back to 0 even after prior samples. */
    CHECK(flagon_wm_queue_push_audio(q, sample, 4, 1, 0, 1000, FLAGON_WM_SF_CLEANPOINT) == 1);
    flagon_wm_queue_clear(q);
    CHECK(flagon_wm_queue_empty(q) == 1);

    CHECK(flagon_wm_queue_push_audio(q, sample, 4, 1, 0, 500, FLAGON_WM_SF_CLEANPOINT) == 1);
    flagon_wm_chunk_t c{};
    CHECK(flagon_wm_queue_detach_head(q, 0, 0, &c) == 1);
    CHECK(c.pts == 0);
    CHECK(c.duration == 500);
    flagon_wm_chunk_free(&c);

    /* Destroy with non-empty queue (verifies zero leaks under ASan/LSan). */
    for (int i = 0; i < 64; ++i) {
        CHECK(flagon_wm_queue_push_audio(q, sample, 4, 0, 0, 250, FLAGON_WM_SF_CLEANPOINT) == 1);
    }
    flagon_wm_queue_destroy(q);
}

}  // namespace

int main() {
    test_empty_and_null();
    test_fifo_order_and_copy_semantics();
    test_audio_chunk_splitting_and_alignment();
    test_monotonic_audio_pts_and_clear_reset();

    if (g_failures != 0) {
        std::fprintf(stderr, "test_wm_queue: %d failure(s)\n", g_failures);
        return 1;
    }
    std::printf("test_wm_queue: ALL PASSED\n");
    return 0;
}
