/* End-to-end Wine i386 test for x87jit_accelerate_module (zero hardcoded VAs). */
#include "x87-jit.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <windows.h>

extern void __attribute__((stdcall))
test_reverb_step(void *obj, float input, float *out0, float *out1);
extern void __attribute__((cdecl))
test_mix_loop(float *dst, const float *src, uint32_t n, float gain);

struct reverb_obj {
  float *buf;
  uint32_t delay, pos, mask;
  float feedback, b0, b1, b2, a1, a2, x1, x2, y1, y2;
};

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);

  /* 1. Capture baseline reference outputs BEFORE auto-acceleration */
  uint16_t pc53 = 0x027f;
  __asm__ volatile("fninit; fldcw %0" : : "m"(pc53));

  float ring_ref[64] = {0}, ring_jit[64] = {0};
  struct reverb_obj ref = {.buf = ring_ref, .delay = 7, .pos = 0, .mask = 63,
                           .feedback = 0.45f, .b0 = 0.25f, .b1 = 0.25f,
                           .b2 = 0.125f, .a1 = -0.25f, .a2 = 0.125f};
  struct reverb_obj jit = ref;
  jit.buf = ring_jit;

  float ref_o0[100], ref_o1[100];
  for (int i = 0; i < 100; ++i) {
    float in = (i < 16) ? (0.5f - 0.03f * (float)i) : 0.0f;
    test_reverb_step(&ref, in, &ref_o0[i], &ref_o1[i]);
  }

  float dst_ref[64], dst_jit[64], src[64];
  for (unsigned i = 0; i < 64; ++i) {
    dst_ref[i] = dst_jit[i] = (float)i * 0.125f - 2.0f;
    src[i] = (float)(64 - i) * 0.0625f;
  }
  test_mix_loop(dst_ref, src, 64, 0.375f);

  /* 2. Automatically scan & accelerate our own loaded PE module! */
  struct x87jit_module_stats stats = {0};
  enum x87jit_result r =
      x87jit_accelerate_module(GetModuleHandleA(NULL), NULL, &stats);
  assert(r == X87JIT_OK);
  assert(stats.candidates_found >= 2 && stats.functions_patched >= 2);
  /* Verify entry point of test_reverb_step and test_mix_loop got E9 jmp */
  assert(*(const uint8_t *)(void *)test_reverb_step == 0xe9);
  assert(*(const uint8_t *)(void *)test_mix_loop == 0xe9);

  /* 3. Execute patched functions directly and compare bit-for-bit! */
  __asm__ volatile("fninit; fldcw %0" : : "m"(pc53));
  for (int i = 0; i < 100; ++i) {
    float in = (i < 16) ? (0.5f - 0.03f * (float)i) : 0.0f;
    float o0 = 0, o1 = 0;
    test_reverb_step(&jit, in, &o0, &o1);
    assert(o0 == ref_o0[i] && o1 == ref_o1[i]);
  }
  test_mix_loop(dst_jit, src, 64, 0.375f);
  for (unsigned i = 0; i < 64; ++i)
    assert(dst_jit[i] == dst_ref[i]);

  /* 4. Verify stolen-prefix fallback trampoline works when x87 stack nonempty */
  __asm__ volatile("fninit; fld1");
  float o0 = 0, o1 = 0;
  test_reverb_step(&jit, 0.25f, &o0, &o1);
  double sentinel = 0;
  __asm__ volatile("fstpl %0" : "=m"(sentinel));
  assert(sentinel == 1.0);

  printf("auto-module: PASS found=%u patched=%u slab_bytes=%zu\n",
         stats.candidates_found, stats.functions_patched,
         stats.code_bytes_used);
  return 0;
}
