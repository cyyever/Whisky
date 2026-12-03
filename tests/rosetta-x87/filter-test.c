/* Offline, version-specific CRI scalar-filter translation experiment.
 * Original bytes are extracted from a user-supplied executable by extract.py.
 * No game injection, disk modification, or general-purpose x87 rewriting.
 * The guarded path requires an empty x87 stack, masked exceptions, and PC24.
 * Nonzero inputs/state must be finite and in [2^-32, 2^32]; otherwise it
 * executes the original bytes. This conservative range keeps products,
 * cancellations, and the final gain within binary32's normal exponent range.
 * Exception flags are merged back into x87; the caller's MXCSR is restored.
 * Tests cover numeric results, mutable filter state, and sticky exception
 * flags, not exact x87 instruction/data-pointer or condition-code metadata.
 */
#include "copy-only.h"
#include "original.h"
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <windows.h>
#include <xmmintrin.h>
typedef struct {
  float f[32];
} Filter;
typedef float(__attribute__((thiscall)) * Fn)(Filter *, float);
extern float __attribute__((thiscall)) filter_sse(Filter *, float);
extern float __attribute__((thiscall)) filter_sse_flags(Filter *, float);
static Fn fallback;
static unsigned fallback_calls;
extern unsigned check_abi(Fn fn, Filter *filter, float input);
static float __attribute__((thiscall)) fallback_spy(Filter *f, float x) {
  fallback_calls++;
  return fallback(f, x);
}
struct x87_environment {
  uint32_t control, status, tag, ip, cs, dp, ds;
};
_Static_assert(sizeof(struct x87_environment) == 28, "32-bit x87 environment");
static struct x87_environment environment(void) {
  struct x87_environment env;
  __asm__ volatile("fnstenv %0; fldenv %0" : "=m"(env) : : "memory");
  return env;
}

static uint32_t bits(float v) {
  uint32_t x;
  memcpy(&x, &v, 4);
  return x;
}
static void cw(unsigned short v) { __asm__ volatile("fldcw %0" ::"m"(v)); }
static unsigned short getcw(void) {
  unsigned short v;
  __asm__ volatile("fnstcw %0" : "=m"(v));
  return v;
}
static float __attribute__((thiscall)) guarded(Filter *f, float x) {
  struct x87_environment env = environment();
  unsigned short v = env.control;
  if ((v & 0x33f) != 0x3f || (env.tag & 0xffff) != 0xffff)
    return fallback_spy(f, x);
  uint32_t a = bits(x) & 0x7fffffff;
  if (a && (a < 0x2f800000 || a > 0x4f800000))
    return fallback_spy(f, x);
  const unsigned fields[] = {2, 5, 6, 13, 14, 21, 22, 23, 30, 31};
  for (unsigned i = 0; i < 10; i++) {
    a = bits(f->f[fields[i]]) & 0x7fffffff;
    if (a && (a < 0x2f800000 || a > 0x4f800000))
      return fallback_spy(f, x);
  }
  return filter_sse_flags(f, x);
}
static Filter init(void) {
  Filter f = {0};
  f.f[2] = .165f;
  f.f[5] = -1.668f;
  f.f[6] = .668f;
  f.f[21] = 1;
  f.f[23] = -1;
  return f;
}
int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  void *p = VirtualAlloc(NULL, sizeof(original_code), MEM_COMMIT | MEM_RESERVE,
                         PAGE_READWRITE);
  if (!p) {
    fprintf(stderr, "VirtualAlloc failed: %lu\n", GetLastError());
    return 2;
  }
  memcpy(p, original_code, sizeof(original_code));
  DWORD old;
  if (!VirtualProtect(p, sizeof(original_code), PAGE_EXECUTE_READ, &old) ||
      !FlushInstructionCache(GetCurrentProcess(), p, sizeof(original_code))) {
    fprintf(stderr, "Executable mapping failed: %lu\n", GetLastError());
    VirtualFree(p, 0, MEM_RELEASE);
    return 2;
  }
  void *p2 = VirtualAlloc(NULL, sizeof(copy_only_code),
                          MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  if (!p2) {
    VirtualFree(p, 0, MEM_RELEASE);
    return 2;
  }
  memcpy(p2, copy_only_code, sizeof(copy_only_code));
  if (!VirtualProtect(p2, sizeof(copy_only_code), PAGE_EXECUTE_READ, &old) ||
      !FlushInstructionCache(GetCurrentProcess(), p2, sizeof(copy_only_code))) {
    VirtualFree(p2, 0, MEM_RELEASE);
    VirtualFree(p, 0, MEM_RELEASE);
    return 2;
  }
  Fn copied = (Fn)p2;
  Fn original = (Fn)p;
  fallback = original;
  unsigned abi_failures = 0;
  Fn variants[] = {original, copied, filter_sse, guarded};
  for (unsigned i = 0; i < 4; i++) {
    Filter f = init();
    cw(0xc7f);
    _mm_setcsr(0x1f80);
    unsigned mask = check_abi(variants[i], &f, .125f);
    if (mask) {
      printf("ABI variant=%u failed mask=%x\n", i, mask);
      abi_failures++;
    }
  }
  printf("abi failures=%u\n", abi_failures);
  unsigned mismatch = 0, total = 0;
  uint32_t seed = 123456;
  for (unsigned rounding = 0; rounding < 4; rounding++) {
    Filter a = init(), b = a;
    cw(0x7f | (rounding << 10));
    _mm_setcsr(0x1f80);
    for (unsigned i = 0; i < 100000; i++) {
      seed = seed * 1664525u + 1013904223u;
      float x = ((int32_t)(seed >> 8) - 0x7fffff) * 0x1p-24f;
      float y = original(&a, x), z = guarded(&b, x);
      total++;
      if (bits(y) != bits(z) || memcmp(&a, &b, sizeof(a))) {
        if (mismatch < 5)
          printf("mismatch round=%u i=%u x=%08x y=%08x z=%08x\n", rounding, i,
                 bits(x), bits(y), bits(z));
        mismatch++;
        b = a;
      }
    }
  }
  printf("finite_normal steps=%u mismatches=%u\n", total, mismatch);
  float special[] = {0,          -0.f,     0x1p-149f, -0x1p-149f, 0x1p-126f,
                     -0x1p-126f, INFINITY, -INFINITY, NAN};
  unsigned edges = 0;
  for (unsigned r = 0; r < 4; r++)
    for (unsigned i = 0; i < sizeof(special) / sizeof(*special); i++) {
      Filter a = init(), b = a;
      cw(0x7f | (r << 10));
      _mm_setcsr(0x9fc0);
      float y = original(&a, special[i]), z = guarded(&b, special[i]);
      if (bits(y) != bits(z) || memcmp(&a, &b, sizeof(a))) {
        edges++;
        printf("edge_mismatch round=%u x=%08x y=%08x z=%08x\n", r,
               bits(special[i]), bits(y), bits(z));
      }
    }
  printf("edges mismatches=%u cw=%x mxcsr=%x\n", edges, getcw(), _mm_getcsr());
  unsigned precision_diffs = 0;
  for (unsigned pc = 1; pc < 3; pc++) {
    Filter a = init(), b = a;
    cw((pc == 1 ? 0x27f : 0x37f));
    _mm_setcsr(0x1f80);
    for (unsigned i = 0; i < 10000; i++) {
      float x = (i % 997) * .001f - .5f;
      float y = original(&a, x), z = guarded(&b, x);
      if (bits(y) != bits(z) || memcmp(&a, &b, sizeof(a))) {
        precision_diffs++;
        b = a;
      }
    }
  }
  printf("guarded_precision mismatches=%u (must be zero)\n", precision_diffs);
  unsigned status_diffs = 0;
  {
    Filter a = init(), b = a;
    unsigned short sa, sb;
    cw(0xc7f);
    _mm_setcsr(0x1f80);
    __asm__ volatile("fnclex");
    original(&a, .123f);
    __asm__ volatile("fnstsw %0" : "=am"(sa));
    __asm__ volatile("fnclex");
    guarded(&b, .123f);
    __asm__ volatile("fnstsw %0" : "=am"(sb));
    status_diffs = (sa ^ sb) & 0x3f;
    printf("x87_exception_status xor=%x (must be zero)\n", status_diffs);
  }
  unsigned dispatch_failures = 0;
  Filter probe = init();
  cw(0x7f);
  _mm_setcsr(0x1f80);
  unsigned before = fallback_calls;
  guarded(&probe, .125f);
  if (fallback_calls != before)
    dispatch_failures++;
  const unsigned short controls[] = {0x27f, 0x37f, 0x13f, 0x7e};
  for (unsigned i = 0; i < 4; i++) {
    probe = init();
    probe.f[2] = 0;
    cw(controls[i]);
    __asm__ volatile("fnclex");
    before = fallback_calls;
    guarded(&probe, 0);
    if (fallback_calls != before + 1)
      dispatch_failures++;
  }
  cw(0x7f);
  probe = init();
  before = fallback_calls;
  __asm__ volatile("fld1" : : : "st");
  guarded(&probe, .125f);
  double sentinel;
  __asm__ volatile("fstpl %0" : "=m"(sentinel));
  if (fallback_calls != before + 1 || sentinel != 1.)
    dispatch_failures++;
  const unsigned fields[] = {2, 5, 6, 13, 14, 21, 22, 23, 30, 31};
  const uint32_t rejected[] = {0x2f7fffff, 0x4f800001, 0x7fc12345,
                               0x7f812345, 0x7f800000, 1};
  for (unsigned i = 0; i < 10; i++)
    for (unsigned j = 0; j < 6; j++) {
      probe = init();
      memcpy(&probe.f[fields[i]], &rejected[j], 4);
      before = fallback_calls;
      guarded(&probe, .125f);
      if (fallback_calls != before + 1)
        dispatch_failures++;
    }
  printf("dispatch failures=%u\n", dispatch_failures);
  unsigned randomized_failures = 0;
  for (unsigned r = 0; r < 4; r++)
    for (unsigned i = 0; i < 10000; i++) {
      Filter a = init(), b;
      const unsigned fields[] = {2, 5, 6, 13, 14, 21, 22, 23, 30, 31};
      for (unsigned j = 0; j < 10; j++) {
        seed = seed * 1664525u + 1013904223u;
        uint32_t value =
            (seed & 0x807fffff) | ((95u + ((seed >> 24) % 65u)) << 23);
        if (i & 1)
          value = seed;
        memcpy(&a.f[fields[j]], &value, 4);
      }
      b = a;
      seed = seed * 1664525u + 1013904223u;
      uint32_t v = (seed & 0x807fffff) | ((95u + ((seed >> 24) % 65u)) << 23);
      if (i & 1)
        v = seed;
      float input;
      memcpy(&input, &v, 4);
      cw(0x7f | (r << 10));
      _mm_setcsr(0x9fc0);
      unsigned short sa, sb;
      __asm__ volatile("fnclex");
      float y = original(&a, input);
      __asm__ volatile("fnstsw %0" : "=am"(sa));
      __asm__ volatile("fnclex");
      float z = guarded(&b, input);
      __asm__ volatile("fnstsw %0" : "=am"(sb));
      if (bits(y) != bits(z) || memcmp(&a, &b, sizeof(a)) ||
          ((sa ^ sb) & 0x3f) || _mm_getcsr() != 0x9fc0) {
        if (randomized_failures < 5)
          printf("random_mismatch round=%u input=%08x y=%08x z=%08x "
                 "status=%x/%x mxcsr=%x\n",
                 r, v, bits(y), bits(z), sa, sb, _mm_getcsr());
        randomized_failures++;
      }
    }
  printf("randomized steps=40000 mismatches=%u\n", randomized_failures);
  unsigned environment_failures = 0;
  for (unsigned r = 0; r < 4; r++)
    for (unsigned daz_ftz = 0; daz_ftz < 4; daz_ftz++) {
      cw(0x7f | (r << 10));
      unsigned mxcsr = 0x1fbf | ((3 - r) << 13) | ((daz_ftz & 1) << 6) |
                       ((daz_ftz & 2) << 14);
      _mm_setcsr(mxcsr);
      struct x87_environment seeded = environment();
      seeded.status |=
          0x15; /* Existing invalid/divide-by-zero/underflow flags. */
      __asm__ volatile("fldenv %0" : : "m"(seeded) : "memory");
      probe = init();
      guarded(&probe, .123f);
      if (getcw() != (0x7f | (r << 10)) || _mm_getcsr() != mxcsr ||
          (environment().tag & 0xffff) != 0xffff ||
          (environment().status & 0x15) != 0x15)
        environment_failures++;
    }
  printf("environment failures=%u\n", environment_failures);
  LARGE_INTEGER freq, t0, t1;
  QueryPerformanceFrequency(&freq);
  for (unsigned which = 0; which < 4; which++) {
    Filter f = init();
    Fn fn = which == 3   ? guarded
            : which == 2 ? filter_sse
            : which == 1 ? copied
                         : original;
    cw(0xc7f);
    _mm_setcsr(0x1f80);
    volatile float sum = 0;
    QueryPerformanceCounter(&t0);
    for (unsigned i = 0; i < 1000000; i++)
      sum += fn(&f, (i % 1000) * .001f - .5f);
    QueryPerformanceCounter(&t1);
    double ns =
        (double)(t1.QuadPart - t0.QuadPart) * 1e9 / freq.QuadPart / 1000000;
    printf("%s ns_per_sample=%.2f sum=%g\n",
           which == 3   ? "SSE_guarded_flags"
           : which == 2 ? "SSE_full"
           : which == 1 ? "SSE_copy_only"
                        : "original_bytes",
           ns, sum);
  }
  VirtualFree(p2, 0, MEM_RELEASE);
  VirtualFree(p, 0, MEM_RELEASE);
  return mismatch || edges || precision_diffs || status_diffs ||
                 randomized_failures || abi_failures || dispatch_failures ||
                 environment_failures
             ? 1
             : 0;
}
