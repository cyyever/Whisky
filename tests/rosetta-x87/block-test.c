/* Native sanitizer/fuzz + Wine i386 differential test for x87jit_build_block. */
#include "x87-jit.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef __i386__
struct mem_reader {
  uint32_t base;
  const uint8_t *data;
  size_t size;
};

static bool read_mem_buf(void *ctx, uint32_t addr, void *out, size_t size) {
  const struct mem_reader *r = ctx;
  if (addr < r->base)
    return false;
  uint64_t off = (uint64_t)(addr - r->base);
  if (off > r->size || size > r->size - off)
    return false;
  memcpy(out, r->data + off, size);
  return true;
}

/* Host native sanitizer & fuzz test */
int main(void) {
  /* Simple straight-line function with m32 load, m64 mul, fchs, ret 4:
   *   flds [esp+4]   : d9 44 24 04
   *   fchs           : d9 e0
   *   fstps [ecx]    : d9 19
   *   ret 4          : c2 04 00
   */
  const uint8_t simple[] = {0xd9, 0x44, 0x24, 0x04, 0xd9, 0xe0,
                            0xd9, 0x19, 0xc2, 0x04, 0x00};
  struct mem_reader r = {.base = 0x401000, .data = simple, .size = sizeof(simple)};
  uint8_t out[X87JIT_MAX_BLOCK_BYTES];
  size_t written = 0;
  assert(x87jit_build_block(read_mem_buf, &r, 0x401000, 0, 0, out, sizeof(out),
                            &written) == X87JIT_OK);
  assert(written > 0 && written < sizeof(out));

  /* Nested call inlining test: caller at 0x401000 calls callee at 0x401020. */
  uint8_t nested[64];
  memset(nested, 0xcc, sizeof(nested));
  /* caller (0x401000): push ecx; flds [esp+8]; fstps [esp]; call +0x11; fstps [ecx]; ret 4 */
  const uint8_t caller[] = {
      0x51,                   /* push ecx */
      0xd9, 0x44, 0x24, 0x08, /* flds [esp+8] */
      0xd9, 0x1c, 0x24,       /* fstps [esp] */
      0xe8, 0x13, 0x00, 0x00, 0x00, /* call 0x401020 (at 0x40100d -> 0x401020) */
      0xd9, 0x19,             /* fstps [ecx] */
      0xc2, 0x04, 0x00        /* ret 4 */
  };
  /* callee (0x401020): flds [esp+4]; fchs; ret 4 */
  const uint8_t callee[] = {0xd9, 0x44, 0x24, 0x04, 0xd9, 0xe0, 0xc2, 0x04, 0x00};
  memcpy(nested, caller, sizeof(caller));
  memcpy(nested + 0x20, callee, sizeof(callee));
  struct mem_reader rn = {.base = 0x401000, .data = nested, .size = sizeof(nested)};
  assert(x87jit_build_block(read_mem_buf, &rn, 0x401000, 0, 0, out, sizeof(out),
                            &written) == X87JIT_OK);
  assert(written > 0);

  /* Valid internal branch / loop test */
  const uint8_t ok_branch[] = {0xeb, 0x00, 0xc3};
  struct mem_reader rb = {.base = 0x401000, .data = ok_branch, .size = sizeof(ok_branch)};
  assert(x87jit_build_block(read_mem_buf, &rb, 0x401000, 0, 0, out, sizeof(out),
                            &written) == X87JIT_OK);

  /* Rejection tests: out-of-bounds branch, join depth mismatch, ebp, recursion */
  const uint8_t bad_oob[] = {0xeb, 0x20, 0xc3};
  struct mem_reader roob = {.base = 0x401000, .data = bad_oob, .size = sizeof(bad_oob)};
  assert(x87jit_build_block(read_mem_buf, &roob, 0x401000, 0, 0, out, sizeof(out),
                            &written) == X87JIT_UNSUPPORTED);

  /* jz +2 (skips fldz): join at ret has depth 0 vs depth 1 -> MUST reject */
  const uint8_t bad_join[] = {0x85, 0xc0, 0x74, 0x02, 0xd9, 0xee, 0xc3};
  struct mem_reader rj = {.base = 0x401000, .data = bad_join, .size = sizeof(bad_join)};
  assert(x87jit_build_block(read_mem_buf, &rj, 0x401000, 0, 0, out, sizeof(out),
                            &written) == X87JIT_UNSUPPORTED);

  const uint8_t bad_ebp[] = {0x8b, 0x45, 0x08, 0xc3}; /* mov eax, [ebp+8]; ret */
  struct mem_reader re = {.base = 0x401000, .data = bad_ebp, .size = sizeof(bad_ebp)};
  assert(x87jit_build_block(read_mem_buf, &re, 0x401000, 0, 0, out, sizeof(out),
                            &written) == X87JIT_UNSUPPORTED);

  const uint8_t bad_recur[] = {0xe8, 0xfb, 0xff, 0xff, 0xff, 0xc3}; /* call self */
  struct mem_reader rr = {.base = 0x401000, .data = bad_recur, .size = sizeof(bad_recur)};
  assert(x87jit_build_block(read_mem_buf, &rr, 0x401000, 0, 0, out, sizeof(out),
                            &written) == X87JIT_UNSUPPORTED);

  /* Fuzz 100,000 random byte buffers under ASan+UBSan */
  uint32_t seed = 0x87b10c4u;
  uint8_t fuzz[256];
  unsigned accepted = 0;
  for (unsigned i = 0; i < 100000; ++i) {
    seed = seed * 1664525u + 1013904223u;
    size_t n = 1 + (seed % sizeof(fuzz));
    for (size_t j = 0; j < n; ++j) {
      seed = seed * 1664525u + 1013904223u;
      fuzz[j] = (uint8_t)(seed >> 24);
    }
    struct mem_reader rf = {.base = 0x401000, .data = fuzz, .size = n};
    if (x87jit_build_block(read_mem_buf, &rf, 0x401000, 0, 0, out, sizeof(out),
                           &written) == X87JIT_OK)
      ++accepted;
  }
  printf("block-host: simple, nested, rejection, and 100000 fuzz cases passed (accepted=%u)\n",
         accepted);
  return 0;
}
#else
/* Wine i386 live execution & differential test */
#include <windows.h>
#include <xmmintrin.h>

static bool read_self_mem(void *ctx, uint32_t addr, void *out, size_t size) {
  (void)ctx;
  memcpy(out, (const void *)(uintptr_t)addr, size);
  return true;
}

/* Synthetic reverb-like 3-level hierarchy + counted x87 mix loop. */
extern void __attribute__((stdcall))
test_reverb_step(void *obj, float input, float *out0, float *out1);
extern void __attribute__((cdecl))
test_mix_loop(float *dst, const float *src, uint32_t n, float gain);
extern void __attribute__((cdecl))
test_peephole_xmm_order(float *out, float a, float b);
extern void __attribute__((cdecl))
test_call_preserves_eflags(float *out, int flag, float x);
extern void __attribute__((thiscall))
test_ebp_frame_args(const float *mat, float *out, const float *in)
    __asm__("_test_ebp_frame_args@8");
extern void __attribute__((cdecl))
test_ebp_leave_ret(float *out, float a, float b);
extern void __attribute__((cdecl))
test_x87_cmp_ops(float *out, float a, float b);
extern void __attribute__((cdecl))
test_fild_and_gpr0f(float *dst, const uint8_t *lut, int32_t *vals, uint32_t n);

struct reverb_obj {
  float *buf;
  uint32_t delay;
  uint32_t pos;
  uint32_t mask;
  float feedback;
  float b0, b1, b2, a1, a2;
  float x1, x2, y1, y2;
};

static uintptr_t g_code_base;
static LONG WINAPI crash_handler(EXCEPTION_POINTERS *ep) {
  PCONTEXT c = ep->ContextRecord;
  printf("CRASH code=%08lx eip=%08lx (off=%ld) eax=%08lx ecx=%08lx edx=%08lx "
         "esi=%08lx edi=%08lx esp=%08lx ebp=%08lx\n",
         ep->ExceptionRecord->ExceptionCode, c->Eip,
         (long)(c->Eip - g_code_base), c->Eax, c->Ecx, c->Edx, c->Esi, c->Edi,
         c->Esp, c->Ebp);
  return EXCEPTION_CONTINUE_SEARCH;
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  AddVectoredExceptionHandler(1, crash_handler);
  uint8_t *code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                               MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(code != NULL);
  g_code_base = (uintptr_t)code;
  uint32_t fast_cnt = 0, slow_cnt = 0;
  size_t written = 0;
  enum x87jit_result res = x87jit_build_block(
      read_self_mem, NULL, (uint32_t)(uintptr_t)test_reverb_step,
      (uint32_t)(uintptr_t)&fast_cnt, (uint32_t)(uintptr_t)&slow_cnt, code,
      X87JIT_MAX_BLOCK_BYTES, &written);
  if (res != X87JIT_OK) {
    printf("FAIL: x87jit_build_block returned %d\n", (int)res);
    return 1;
  }
  DWORD old;
  assert(VirtualProtect(code, written, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), code, written));

  typedef void(__attribute__((stdcall)) * step_fn)(void *, float, float *, float *);
  step_fn jit_step = (step_fn)(void *)code;

  float ring_a[64] = {0}, ring_b[64] = {0};
  struct reverb_obj a = {.buf = ring_a, .delay = 7, .pos = 0, .mask = 63,
                         .feedback = 0.45f, .b0 = 0.25f, .b1 = 0.25f, .b2 = 0.125f,
                         .a1 = -0.25f, .a2 = 0.125f};
  struct reverb_obj b = a;
  b.buf = ring_b;

  /* Test under PC24 (0x007f) and PC53 (0x027f) */
  const uint16_t cws[2] = {0x007f, 0x027f};
  float max_err = 0.0f;
  for (int mode = 0; mode < 2; ++mode) {
    uint16_t cw = cws[mode];
    __asm__ volatile("fninit; fldcw %0" : : "m"(cw));
    for (int i = 0; i < 1000; ++i) {
      float in = (i < 16) ? (0.5f - 0.03f * (float)i) : 0.0f;
      float o0a = 0, o1a = 0, o0b = 0, o1b = 0;
      test_reverb_step(&a, in, &o0a, &o1a);
      jit_step(&b, in, &o0b, &o1b);
      float e0 = fabsf(o0a - o0b), e1 = fabsf(o1a - o1b);
      float tol = (mode == 1) ? 0.0f : 1e-6f * (1.0f + fabsf(o0a));
      if (e0 > max_err) max_err = e0;
      if (e1 > max_err) max_err = e1;
      if (!(e0 <= tol && e1 <= tol)) {
        printf("MISMATCH mode=%d i=%d orig=(%g,%g) jit=(%g,%g) err=(%g,%g)\n",
               mode, i, (double)o0a, (double)o1a, (double)o0b, (double)o1b,
               (double)e0, (double)e1);
        return 2;
      }
    }
  }
  assert(fast_cnt == 2000 && slow_cnt == 0);

  /* Test fallback when x87 stack is nonempty */
  __asm__ volatile("fninit; fld1");
  float o0 = 0, o1 = 0;
  jit_step(&b, 0.25f, &o0, &o1);
  double sentinel = 0;
  __asm__ volatile("fstpl %0" : "=m"(sentinel));
  assert(sentinel == 1.0 && slow_cnt == 1);

  /* Test fallback when an exception is unmasked */
  uint16_t unmasked = 0x007e;
  __asm__ volatile("fninit; fldcw %0" : : "m"(unmasked));
  jit_step(&b, 0.25f, &o0, &o1);
  uint16_t cw_after = 0;
  __asm__ volatile("fnstcw %0" : "=m"(cw_after));
  assert(cw_after == unmasked && slow_cnt == 2);

  /* Test counted x87 mix loop (internal CFG + back-edge + early exit) */
  uint8_t *loop_code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                                    MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(loop_code != NULL);
  uint32_t lfast = 0, lslow = 0;
  size_t lwritten = 0;
  assert(x87jit_build_block(read_self_mem, NULL,
                            (uint32_t)(uintptr_t)test_mix_loop,
                            (uint32_t)(uintptr_t)&lfast,
                            (uint32_t)(uintptr_t)&lslow, loop_code,
                            X87JIT_MAX_BLOCK_BYTES, &lwritten) == X87JIT_OK);
  assert(VirtualProtect(loop_code, lwritten, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), loop_code, lwritten));
  typedef void(__attribute__((cdecl)) * mix_fn)(float *, const float *, uint32_t, float);
  mix_fn jit_mix = (mix_fn)(void *)loop_code;

  uint16_t pc53 = 0x027f;
  __asm__ volatile("fninit; fldcw %0" : : "m"(pc53));
  float dst_a[64], dst_b[64], src[64];
  for (unsigned i = 0; i < 64; ++i) {
    dst_a[i] = dst_b[i] = (float)i * 0.125f - 2.0f;
    src[i] = (float)(64 - i) * 0.0625f;
  }
  test_mix_loop(dst_a, src, 0, 0.5f);
  jit_mix(dst_b, src, 0, 0.5f);
  test_mix_loop(dst_a, src, 64, 0.375f);
  jit_mix(dst_b, src, 64, 0.375f);
  for (unsigned i = 0; i < 64; ++i)
    assert(dst_a[i] == dst_b[i]);
  assert(lfast == 2 && lslow == 0);

  /* Regression #2: FSTP m32 + FLD m32 peephole register order */
  uint8_t *peep_code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                                    MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(peep_code != NULL);
  uint32_t pfast = 0, pslow = 0;
  size_t pwritten = 0;
  assert(x87jit_build_block(read_self_mem, NULL,
                            (uint32_t)(uintptr_t)test_peephole_xmm_order,
                            (uint32_t)(uintptr_t)&pfast,
                            (uint32_t)(uintptr_t)&pslow, peep_code,
                            X87JIT_MAX_BLOCK_BYTES, &pwritten) == X87JIT_OK);
  assert(VirtualProtect(peep_code, pwritten, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), peep_code, pwritten));
  typedef void(__attribute__((cdecl)) * peep_fn)(float *, float, float);
  peep_fn jit_peep = (peep_fn)(void *)peep_code;
  float pout_a[2] = {0}, pout_b[2] = {0};
  test_peephole_xmm_order(pout_a, 3.0f, 10.0f);
  jit_peep(pout_b, 3.0f, 10.0f);
  assert(pout_a[0] == 13.0f && pout_b[0] == 13.0f &&
         pout_a[1] == 3.0f && pout_b[1] == 3.0f && pfast == 1 && pslow == 0);

  /* Regression #3: EFLAGS preserved across inlined CallRel32 */
  uint8_t *ef_code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                                  MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(ef_code != NULL);
  uint32_t efast = 0, eslow = 0;
  size_t ewritten = 0;
  assert(x87jit_build_block(read_self_mem, NULL,
                            (uint32_t)(uintptr_t)test_call_preserves_eflags,
                            (uint32_t)(uintptr_t)&efast,
                            (uint32_t)(uintptr_t)&eslow, ef_code,
                            X87JIT_MAX_BLOCK_BYTES, &ewritten) == X87JIT_OK);
  assert(VirtualProtect(ef_code, ewritten, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), ef_code, ewritten));
  typedef void(__attribute__((cdecl)) * ef_fn)(float *, int, float);
  ef_fn jit_ef = (ef_fn)(void *)ef_code;
  float ef0_a = 0, ef0_b = 0, ef1_a = 0, ef1_b = 0;
  test_call_preserves_eflags(&ef0_a, 0, 4.0f);
  jit_ef(&ef0_b, 0, 4.0f);
  test_call_preserves_eflags(&ef1_a, 1, 4.0f);
  jit_ef(&ef1_b, 1, 4.0f);
  assert(ef0_a == 12.0f && ef0_b == 12.0f &&
         ef1_a == 20.0f && ef1_b == 20.0f && efast == 2 && eslow == 0);

  /* Frame-pointer test 1: push ebp; mov ebp, esp; locals + caller args; mov esp, ebp; pop ebp; ret $8 */
  uint8_t *fp1_code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                                   MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(fp1_code != NULL);
  uint32_t fp1_fast = 0, fp1_slow = 0;
  size_t fp1_written = 0;
  assert(x87jit_build_block(read_self_mem, NULL,
                            (uint32_t)(uintptr_t)test_ebp_frame_args,
                            (uint32_t)(uintptr_t)&fp1_fast,
                            (uint32_t)(uintptr_t)&fp1_slow, fp1_code,
                            X87JIT_MAX_BLOCK_BYTES, &fp1_written) == X87JIT_OK);
  assert(VirtualProtect(fp1_code, fp1_written, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), fp1_code, fp1_written));
  typedef void(__attribute__((thiscall)) * fp1_fn)(const float *, float *, const float *);
  fp1_fn jit_fp1 = (fp1_fn)(void *)fp1_code;
  const float mat[6] = {2.0f, -3.0f, 1.5f, 0.5f, 4.0f, -2.5f};
  const float in2[2] = {3.0f, 5.0f};
  float fp1_a[2] = {0}, fp1_b[2] = {0};
  test_ebp_frame_args(mat, fp1_a, in2);
  jit_fp1(mat, fp1_b, in2);
  assert(fp1_a[0] == fp1_b[0] && fp1_a[1] == fp1_b[1] &&
         fp1_fast == 1 && fp1_slow == 0);

  /* Frame-pointer test 2: push ebp; mov ebp, esp; leave; ret */
  uint8_t *fp2_code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                                   MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(fp2_code != NULL);
  uint32_t fp2_fast = 0, fp2_slow = 0;
  size_t fp2_written = 0;
  assert(x87jit_build_block(read_self_mem, NULL,
                            (uint32_t)(uintptr_t)test_ebp_leave_ret,
                            (uint32_t)(uintptr_t)&fp2_fast,
                            (uint32_t)(uintptr_t)&fp2_slow, fp2_code,
                            X87JIT_MAX_BLOCK_BYTES, &fp2_written) == X87JIT_OK);
  assert(VirtualProtect(fp2_code, fp2_written, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), fp2_code, fp2_written));
  typedef void(__attribute__((cdecl)) * fp2_fn)(float *, float, float);
  fp2_fn jit_fp2 = (fp2_fn)(void *)fp2_code;
  float fp2_a = 0, fp2_b = 0;
  test_ebp_leave_ret(&fp2_a, 2.5f, 4.0f);
  jit_fp2(&fp2_b, 2.5f, 4.0f);
  assert(fp2_a == 12.5f && fp2_b == 12.5f && fp2_fast == 1 && fp2_slow == 0);

  /* x87 comparison (FCOM/FUCOMPP/FNSTSW AX/TEST AH/FCOMIP) + FABS + FSQRT */
  uint8_t *cmp_code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                                   MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(cmp_code != NULL);
  uint32_t cfast = 0, cslow = 0;
  size_t cwritten = 0;
  assert(x87jit_build_block(read_self_mem, NULL,
                            (uint32_t)(uintptr_t)test_x87_cmp_ops,
                            (uint32_t)(uintptr_t)&cfast,
                            (uint32_t)(uintptr_t)&cslow, cmp_code,
                            X87JIT_MAX_BLOCK_BYTES, &cwritten) == X87JIT_OK);
  assert(VirtualProtect(cmp_code, cwritten, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), cmp_code, cwritten));
  typedef void(__attribute__((cdecl)) * cmp_fn)(float *, float, float);
  cmp_fn jit_cmp = (cmp_fn)(void *)cmp_code;
  const float pairs[4][2] = {
      {5.0f, 2.0f},     /* a > b */
      {-3.0f, 6.0f},    /* a < b */
      {4.5f, 4.5f},     /* a == b */
      {0.0f / 0.0f, 1.0f}, /* NaN (unordered) */
  };
  for (unsigned p = 0; p < 4; ++p) {
    float ca[3] = {0}, cb[3] = {0};
    test_x87_cmp_ops(ca, pairs[p][0], pairs[p][1]);
    jit_cmp(cb, pairs[p][0], pairs[p][1]);
    for (unsigned j = 0; j < 3; ++j) {
      if (ca[j] != ca[j]) {
        assert(cb[j] != cb[j]);
      } else {
        assert(ca[j] == cb[j]);
      }
    }
  }
  assert(cfast == 4 && cslow == 0);

  /* FILD m32 + MOVZX + IMUL imm8 + INC/DEC + AND EAX,imm32 loop test */
  uint8_t *fild_code = VirtualAlloc(NULL, X87JIT_MAX_BLOCK_BYTES,
                                    MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  assert(fild_code != NULL);
  uint32_t ffast = 0, fslow = 0;
  size_t fwritten = 0;
  assert(x87jit_build_block(read_self_mem, NULL,
                            (uint32_t)(uintptr_t)test_fild_and_gpr0f,
                            (uint32_t)(uintptr_t)&ffast,
                            (uint32_t)(uintptr_t)&fslow, fild_code,
                            X87JIT_MAX_BLOCK_BYTES, &fwritten) == X87JIT_OK);
  assert(VirtualProtect(fild_code, fwritten, PAGE_EXECUTE_READ, &old));
  assert(FlushInstructionCache(GetCurrentProcess(), fild_code, fwritten));
  typedef void(__attribute__((cdecl)) * fild_fn)(float *, const uint8_t *, int32_t *, uint32_t);
  fild_fn jit_fild = (fild_fn)(void *)fild_code;
  const uint8_t lut[8] = {0x10, 0x23, 0xff, 0x05, 0x81, 0x42, 0x77, 0x99};
  int32_t va[8] = {-100, 0, 42, 1000, -7, 13, 99999, -54321};
  int32_t vb[8];
  memcpy(vb, va, sizeof(va));
  float fa[8] = {0.5f, 1.5f, -2.0f, 3.25f, 0.0f, 4.0f, -1.25f, 2.5f};
  float fb[8];
  memcpy(fb, fa, sizeof(fa));
  test_fild_and_gpr0f(fa, lut, va, 8);
  jit_fild(fb, lut, vb, 8);
  for (unsigned i = 0; i < 8; ++i)
    assert(fa[i] == fb[i] && va[i] == vb[i]);
  assert(ffast == 1 && fslow == 0);

  printf("block-wine: PASS written=%zu loop_written=%zu fast=%u slow=%u max_err=%g\n",
         written, lwritten, fast_cnt, slow_cnt, (double)max_err);
  return 0;
}
#endif
