/* Experimental i386 leaf-function JIT. No game-specific offsets or bytes.
 *
 * ABI: float __thiscall function(void *object, float argument), ret 4.
 * Only straight-line, binary32 x87 load/store/add/subtract/multiply operations
 * are accepted; the final operation must be FLD m32 and leave one result.
 *
 * The caller supplies an exact function extent and a bounded object size.
 * Source code must remain executable, immutable and alive until destruction.
 * Objects must be exclusively owned during the call, with ordinary committed
 * readable/writable memory: no MMIO, guard pages, write watches, observers of
 * intermediate stores, or signal handlers inspecting intermediate FP state.
 * Stores are transactional. This is a callable-function prototype, not an
 * arbitrary instruction hook or a precise fault/signal-context translator.
 * Objects may not occupy the callee's private stack frame or return address.
 * Empty x87 register payloads and caller-saved GPR/XMM registers are
 * unspecified.
 *
 * Generated entries are immutable and may be shared across threads. Publish
 * the returned pointer with normal thread synchronization. Destroy only after
 * all callers have stopped. This module does not patch the source entry.
 *
 * Usage: compile(original, exact_length, sizeof(object), false, &block),
 * then call x87jit_entry(block)(object, argument). Unsupported functions keep
 * their original entry. Keep the block for repeated calls; compilation and
 * VirtualProtect/FlushInstructionCache happen once, outside the hot path.
 * Tests: bash tests/rosetta-x87/run-jit.sh [SSFIV.exe] [bottle]
 */
#ifndef WHISKY_X87_JIT_H
#define WHISKY_X87_JIT_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef __i386__
typedef float(__attribute__((thiscall)) * x87jit_fn)(void *, float);
#else
typedef float (*x87jit_fn)(void *, float);
#endif
struct x87jit_block;
struct x87jit_stats {
  size_t code_bytes;
  unsigned instructions, memory_slots;
  uint32_t fast_calls, fallback_calls;
};
enum x87jit_result {
  X87JIT_OK,
  X87JIT_UNSUPPORTED,
  X87JIT_NO_MEMORY,
  X87JIT_PUBLISH_FAILED
};

/* Build a relocatable code image for a controlled remote-process test. Only
 * internal branches are relative; original_address and optional aligned
 * counter addresses belong to the destination process. Both counters must be
 * supplied together, or zero. The caller publishes RX memory, flushes caches
 * and owns synchronization/lifetime. This function never executes the image.
 */
enum { X87JIT_MAX_CODE_BYTES = 32768, X87JIT_MAX_BLOCK_BYTES = 65536 };
enum x87jit_result x87jit_build_image(const void *source, size_t length,
                                      size_t object_bytes,
                                      uint32_t original_address,
                                      uint32_t fast_counter,
                                      uint32_t slow_counter, void *output,
                                      size_t capacity, size_t *written);

/* Callback to read guest code bytes at a 32-bit virtual address. */
typedef bool (*x87jit_read_fn)(void *ctx, uint32_t address, void *out,
                               size_t size);

/* Translate a straight-line or internal-CFG i386 function (mixing integer +
 * x87 instructions and optional direct calls to translatable straight-line
 * callees) into a relocatable SSE2 image. No game-specific offsets or bytes.
 */
struct x87jit_block_info {
  size_t code_bytes;
  uint32_t x87_insns;
  uint32_t total_insns;
  uint32_t loop_edges;
  uint8_t stolen_bytes;
};

enum x87jit_result x87jit_build_block(x87jit_read_fn reader, void *ctx,
                                      uint32_t original_address,
                                      uint32_t fast_counter,
                                      uint32_t slow_counter, void *output,
                                      size_t capacity, size_t *written);

enum x87jit_result x87jit_build_block_ex(x87jit_read_fn reader, void *ctx,
                                         uint32_t original_address,
                                         uint32_t fallback_address,
                                         uint32_t fast_counter,
                                         uint32_t slow_counter, void *output,
                                         size_t capacity,
                                         struct x87jit_block_info *info);

struct x87jit_candidate {
  uint32_t address;
  uint32_t x87_insns;
  uint32_t total_insns;
  uint32_t loop_edges;
  uint32_t call_refs;
  uint8_t stolen_bytes;
};

struct x87jit_scan_options {
  uint32_t min_x87_insns;      /* 0 -> default (6 straight-line, 3 with loop) */
  uint32_t max_candidates;     /* 0 -> unlimited up to caller buffer */
};

/* Automatically scan a 32-bit PE image and return qualifying x87 functions that
 * pass full CFG + stack verification and have a clean >=5-byte entry prefix.
 */
size_t x87jit_scan_pe(x87jit_read_fn reader, void *ctx, uint32_t image_base,
                      const struct x87jit_scan_options *opts,
                      struct x87jit_candidate *out, size_t max_out);

#ifdef __i386__
struct x87jit_module_stats {
  uint32_t candidates_found;
  uint32_t functions_patched;
  size_t code_bytes_used;
};

/* Automatically scan a loaded 32-bit PE module in the current process,
 * translate qualifying x87 functions into an RX slab, and install entry-point
 * trampolines. Intended for module-load time before concurrent execution.
 */
enum x87jit_result x87jit_accelerate_module(
    void *module_base, const struct x87jit_scan_options *opts,
    struct x87jit_module_stats *stats);
#endif

/* No source invocation during compilation. On any failure *out is NULL.
 * Counters are optional, atomic and intended for tests/profiling.
 * Runtime guards fall back for non-PC24, unmasked exceptions, a nonempty
 * x87 stack, special operands or results, and SSE exponent-range exceptions.
 */
enum x87jit_result x87jit_compile(x87jit_fn original, size_t length,
                                  size_t object_bytes, bool counters,
                                  struct x87jit_block **out);
x87jit_fn x87jit_entry(const struct x87jit_block *block);
struct x87jit_stats x87jit_get_stats(const struct x87jit_block *block);
void x87jit_destroy(struct x87jit_block *block);

#ifdef __cplusplus
}
#endif
#endif
