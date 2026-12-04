/*
 * Flagon Media Engine — Pure C ABI for wmvcore per-stream sample queue.
 *
 * Manages per-stream decoded/compressed sample FIFOs, monotonic audio PTS
 * tracking, and aligned audio chunk detachment so callers can allocate COM
 * output buffers completely outside any lock.
 *
 * Zero Wine dependencies; safe to include from pure C or C++ callers.
 */

#ifndef FLAGON_WM_QUEUE_H
#define FLAGON_WM_QUEUE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Matches Windows Media SDK WM_SF_* sample flags. */
#define FLAGON_WM_SF_CLEANPOINT    0x1u
#define FLAGON_WM_SF_DISCONTINUITY 0x2u

typedef struct flagon_wm_queue flagon_wm_queue_t;

typedef struct flagon_wm_chunk
{
    uint8_t *data;
    uint32_t size;
    uint64_t pts;
    uint64_t duration;
    uint32_t flags;
} flagon_wm_chunk_t;

/* Create / destroy a per-stream sample queue. */
flagon_wm_queue_t *flagon_wm_queue_create(void);
void flagon_wm_queue_destroy(flagon_wm_queue_t *q);

/*
 * Copy `size` bytes from `data` into the queue tail.
 * Returns 1 on success, 0 on invalid arguments or allocation failure.
 */
int flagon_wm_queue_push(flagon_wm_queue_t *q, const void *data, uint32_t size,
                         uint64_t pts, uint64_t duration, uint32_t flags);

/*
 * Push an audio sample with monotonic `next_audio_pts` tracking:
 *   - If `has_pts` is non-zero and (`pts > 0` or `next_audio_pts == 0`), uses `pts`.
 *   - Otherwise uses the current `next_audio_pts`.
 *   - Advances `next_audio_pts = effective_pts + duration`.
 * Returns 1 on success, 0 on invalid arguments or allocation failure.
 */
int flagon_wm_queue_push_audio(flagon_wm_queue_t *q, const void *data, uint32_t size,
                               int has_pts, uint64_t pts, uint64_t duration,
                               uint32_t flags);

/* Discard all queued samples and reset `next_audio_pts = 0`. */
void flagon_wm_queue_clear(flagon_wm_queue_t *q);

/* Returns 1 if queue is NULL or empty, 0 otherwise. */
int flagon_wm_queue_empty(const flagon_wm_queue_t *q);

/*
 * Peek the effective PTS of the head sample (accounting for partial chunk offset).
 * Returns 1 and writes `*out_pts` if non-empty, 0 if NULL or empty.
 */
int flagon_wm_queue_peek_pts(const flagon_wm_queue_t *q, uint64_t *out_pts);

/*
 * Detach the head sample (or an aligned prefix up to `max_chunk` bytes when
 * `max_chunk > 0` and remaining bytes exceed `max_chunk`) into `*out_chunk`.
 * Caller owns `out_chunk->data` and must release it with `flagon_wm_chunk_free`.
 *
 * When a sample is split across multiple chunks:
 *   - `pts` and `duration` are linearly interpolated from byte offset / size.
 *   - `FLAGON_WM_SF_DISCONTINUITY` is preserved on the first chunk only and
 *     cleared for subsequent chunks of the same sample.
 *
 * Returns:
 *    1  detached a chunk into `*out_chunk`
 *    0  queue is empty
 *   -1  invalid arguments or allocation failure (queue left unmodified)
 */
int flagon_wm_queue_detach_head(flagon_wm_queue_t *q, uint32_t max_chunk,
                                uint32_t block_align, flagon_wm_chunk_t *out_chunk);

/* Release a chunk previously produced by `flagon_wm_queue_detach_head`. */
void flagon_wm_chunk_free(flagon_wm_chunk_t *chunk);

#ifdef __cplusplus
}
#endif

#endif /* FLAGON_WM_QUEUE_H */
