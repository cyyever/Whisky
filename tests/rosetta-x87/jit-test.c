#include "x87-jit.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <windows.h>
#include <xmmintrin.h>
#ifdef HAVE_ORIGINAL_FILTER
#include "original.h"
#endif

struct environment {
  uint32_t cw, sw, tag, ip, cs_op, dp, ds;
};
struct result {
  struct environment env;
  float value;
  uint32_t argument;
};
_Static_assert(sizeof(struct result) == 36, "capture ABI");
extern void capture(x87jit_fn, void *, float, struct result *);
extern unsigned check_abi(x87jit_fn, void *, float);
extern float call_aliased(x87jit_fn);
#define PATTERN(name)                                                          \
  extern const unsigned char pattern_##name[], pattern_##name##_end[]
PATTERN(memory);
PATTERN(stack);
PATTERN(transaction);
PATTERN(depth);
struct fixture {
  const char *name;
  const unsigned char *source;
  size_t length;
  x87jit_fn original, compiled;
  struct x87jit_block *block;
};
static unsigned failures, comparisons;
static uint32_t random_value(uint32_t *seed) {
  *seed = *seed * 1664525u + 1013904223u;
  return *seed;
}
static float from_bits(uint32_t bits) {
  float f;
  memcpy(&f, &bits, 4);
  return f;
}
static uint32_t bits(float f) {
  uint32_t b;
  memcpy(&b, &f, 4);
  return b;
}
static void reset(unsigned pc, unsigned rounding, unsigned mxcsr,
                  unsigned top) {
  uint16_t cw = (uint16_t)(0x7f | pc | (rounding << 10));
  __asm__ volatile("fninit; fldcw %0" : : "m"(cw));
  struct environment env;
  __asm__ volatile("fnstenv %0" : "=m"(env));
  env.sw = (env.sw & ~0xffffu) | 0x4515 | (top << 11);
  __asm__ volatile("fldenv %0" : : "m"(env));
  _mm_setcsr(mxcsr);
}
static void init(float *data) {
  for (unsigned i = 0; i < 80; ++i)
    data[i] = (i % 5 + 1) * .125f;
}
static unsigned compare(const struct fixture *f, const float *data, float input,
                        unsigned pc, unsigned rounding, unsigned mxcsr,
                        unsigned top, bool nonempty, bool verbose) {
  float a[80], b[80];
  memcpy(a, data, sizeof(a));
  memcpy(b, data, sizeof(b));
  struct result ra, rb;
  reset(pc, rounding, mxcsr, top);
  if (nonempty)
    __asm__ volatile("fld1");
  capture(f->original, a, input, &ra);
  unsigned ma = _mm_getcsr();
  double sentinel_a = 0, sentinel_b = 0;
  if (nonempty)
    __asm__ volatile("fstpl %0" : "=m"(sentinel_a));
  reset(pc, rounding, mxcsr, top);
  if (nonempty)
    __asm__ volatile("fld1");
  capture(f->compiled, b, input, &rb);
  unsigned mb = _mm_getcsr();
  if (nonempty)
    __asm__ volatile("fstpl %0" : "=m"(sentinel_b));
  /* Object/argument locations differ between calls. Normalize only addresses,
   * preserving exact instruction pointer, status, tag, opcode and selectors. */
  uint32_t da = ra.env.dp, db = rb.env.dp;
  if (da == ra.argument)
    da = 0;
  else if (da >= (uintptr_t)a && da < (uintptr_t)(a + 80))
    da -= (uintptr_t)a;
  if (db == rb.argument)
    db = 0;
  else if (db >= (uintptr_t)b && db < (uintptr_t)(b + 80))
    db -= (uintptr_t)b;
  bool bad = bits(ra.value) != bits(rb.value) || memcmp(a, b, sizeof(a)) ||
             ((ra.env.cw ^ rb.env.cw) & 0xffff) ||
             ((ra.env.sw ^ rb.env.sw) & 0xffff) ||
             ((ra.env.tag ^ rb.env.tag) & 0xffff) || ra.env.ip != rb.env.ip ||
             ((ra.env.cs_op ^ rb.env.cs_op) & 0x07ffffff) || da != db ||
             ((ra.env.ds ^ rb.env.ds) & 0xffff) || ma != mxcsr || mb != mxcsr ||
             (nonempty && (sentinel_a != 1 || sentinel_b != 1));
  if (bad && verbose)
    printf("mismatch %s pc=%x rc=%u input=%08x value=%08x/%08x "
           "sw=%x/%x tag=%x/%x ip=%x/%x op=%x/%x dp=%x/%x ds=%x/%x mx=%x/%x\n",
           f->name, pc, rounding, bits(input), bits(ra.value), bits(rb.value),
           ra.env.sw, rb.env.sw, ra.env.tag, rb.env.tag, ra.env.ip, rb.env.ip,
           ra.env.cs_op, rb.env.cs_op, da, db, ra.env.ds, rb.env.ds, ma, mb);
  __asm__ volatile("fninit");
  _mm_setcsr(0x1f80);
  return bad;
}
static void require(bool condition, const char *message) {
  if (!condition) {
    printf("FAIL: %s\n", message);
    ++failures;
  }
}
static void differential(struct fixture *f) {
  uint32_t seed = 0x12345678;
  float data[80];
  init(data);
  unsigned bad = 0;
  for (unsigned rc = 0; rc < 4; ++rc)
    for (unsigned i = 0; i < 20000; ++i) {
      for (unsigned j = 0; j < 80; ++j) {
        uint32_t v = random_value(&seed);
        /* Small normal, wide normal, arbitrary bits: fast and fallback paths.
         */
        if (i % 3 == 0)
          v = (v & 0x807fffff) | (126u << 23);
        else if (i % 3 == 1)
          v = (v & 0x807fffff) | ((1 + v % 254) << 23);
        data[j] = from_bits(v);
      }
      float input =
          from_bits((random_value(&seed) & 0x807fffff) | (125u << 23));
      unsigned mx =
          0x1fbf | ((3 - rc) << 13) | ((i & 1) << 6) | ((i & 2) << 14);
      bad += compare(f, data, input, 0, rc, mx, i % 8, false, bad < 3);
      ++comparisons;
    }
  printf("%s differential=80000 failures=%u\n", f->name, bad);
  failures += bad;
}
static void guards(struct fixture *f) {
  float data[80];
  init(data);
  struct x87jit_stats before = x87jit_get_stats(f->block);
  require(!compare(f, data, .125f, 0, 0, 0x9fc0, 0, false, true),
          "fast parity");
  require(x87jit_get_stats(f->block).fast_calls == before.fast_calls + 1,
          "normal PC24 takes generated code");
  const unsigned pcs[] = {0x100, 0x200, 0x300};
  for (unsigned i = 0; i < 3; ++i) {
    before = x87jit_get_stats(f->block);
    require(!compare(f, data, .125f, pcs[i], i, 0x1f80, 0, false, true),
            "PC fallback parity");
    require(x87jit_get_stats(f->block).fallback_calls ==
                before.fallback_calls + 1,
            "unsupported PC takes original");
  }
  if (strcmp(f->name, "depth")) {
    before = x87jit_get_stats(f->block);
    require(!compare(f, data, .125f, 0, 0, 0x1f80, 0, true, true),
            "nonempty stack parity");
    require(x87jit_get_stats(f->block).fallback_calls ==
                before.fallback_calls + 1,
            "nonempty stack takes original");
  }
  uint32_t special[] = {0,          0x80000000, 1,          0x80000001,
                        0x007fffff, 0x00800000, 0x7f7fffff, 0x7f800000,
                        0xff800000, 0x7fc12345, 0x7f812345};
  for (unsigned rc = 0; rc < 4; ++rc)
    for (unsigned i = 0; i < sizeof(special) / sizeof(*special); ++i) {
      require(!compare(f, data, from_bits(special[i]), 0, rc, 0x9fc0, 0, false,
                       true),
              "special input parity");
      ++comparisons;
    }
  reset(0, 0, 0x1f80, 0);
  require(check_abi(f->compiled, data, .125f) == 0, "i386 thiscall ABI");
  MEMORY_BASIC_INFORMATION info;
  require(VirtualQuery((void *)f->compiled, &info, sizeof(info)) ==
                  sizeof(info) &&
              info.Protect == PAGE_EXECUTE_READ,
          "published code is RX, not RWX");
  /* Each individual exception mask must force the original path. Use exact
   * zero operations and clear pending flags before unmasking any exception. */
  for (unsigned mask = 0; mask < 6; ++mask) {
    memset(data, 0, sizeof(data));
    uint16_t cw = (uint16_t)(0x7f & ~(1u << mask));
    reset(0, 0, 0x1f80, 0);
    __asm__ volatile("fnclex; fldcw %0" : : "m"(cw));
    struct result result;
    before = x87jit_get_stats(f->block);
    capture(f->compiled, data, 0, &result);
    __asm__ volatile("fninit");
    require((result.env.cw & 0xffff) == cw && result.value == 0 &&
                x87jit_get_stats(f->block).fallback_calls ==
                    before.fallback_calls + 1,
            "unmasked exceptions execute original with original control word");
  }
}

static void rollback(struct fixture *f) {
  float data[80] = {0};
  const float values[][3] = {
      {0x1p120f, 0x1p120f, 0x1p20f},    /* overflow after a speculative store */
      {0x1p-100f, 0x1p-100f, 0x1p-40f}, /* exact subnormal */
      {0x1p-100f, 0x1p-100f, 0x1p-100f} /* underflow rounded to zero */
  };
  for (unsigned r = 0; r < 4; ++r)
    for (unsigned i = 0; i < 3; ++i) {
      data[0] = values[i][0];
      data[1] = values[i][2];
      struct x87jit_stats before = x87jit_get_stats(f->block);
      require(!compare(f, data, values[i][1], 0, r, 0x9fc0, 0, false, true),
              "late fallback has no partial stores or leaked SSE flags");
      require(x87jit_get_stats(f->block).fallback_calls ==
                  before.fallback_calls + 1,
              "exponent-range failure really executes original");
    }
  reset(0, 0, 0x1f80, 0);
  struct x87jit_stats before = x87jit_get_stats(f->block);
  require(call_aliased(f->compiled) == .5f &&
              x87jit_get_stats(f->block).fallback_calls ==
                  before.fallback_calls + 1,
          "object/argument alias falls back before snapshotting");
  init(data);
  unsigned char unaligned[sizeof(data) + 1];
  memcpy(unaligned + 1, data, sizeof(data));
  before = x87jit_get_stats(f->block);
  struct result result;
  capture(f->compiled, unaligned + 1, .125f, &result);
  require(result.value == .0625f && x87jit_get_stats(f->block).fallback_calls ==
                                        before.fallback_calls + 1,
          "unaligned objects remain supported by original path");
  puts("rollback: late overflow/underflow, unmasked exceptions and alias "
       "checks passed");
}

static bool prepare(struct fixture *f) {
  void *p =
      VirtualAlloc(NULL, f->length, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  if (!p)
    return false;
  memcpy(p, f->source, f->length);
  DWORD old;
  if (!VirtualProtect(p, f->length, PAGE_EXECUTE_READ, &old) ||
      !FlushInstructionCache(GetCurrentProcess(), p, f->length)) {
    VirtualFree(p, 0, MEM_RELEASE);
    return false;
  }
  f->original = (x87jit_fn)p;
  if (x87jit_compile(f->original, f->length, 320, true, &f->block) !=
      X87JIT_OK) {
    VirtualFree(p, 0, MEM_RELEASE);
    return false;
  }
  f->compiled = x87jit_entry(f->block);
  return true;
}
static void release(struct fixture *f) {
  require(!memcmp((const void *)f->original, f->source, f->length),
          "original code remains unchanged");
  x87jit_destroy(f->block);
  VirtualFree((void *)f->original, 0, MEM_RELEASE);
}
static void random_programs(void) {
  uint32_t seed = 0x91abcd;
  unsigned bad = 0, fast = 0;
  for (unsigned program = 0; program < 300; ++program) {
    uint8_t code[512];
    size_t n = 0;
    unsigned depth = 0;
    for (unsigned i = 0; i < 40; ++i) {
      uint32_t v = random_value(&seed);
      unsigned action = !depth ? 0 : v % 7;
      if (depth == 8 && action <= 1)
        action = 3;
      unsigned reg = depth ? (v >> 8) % depth : 0;
      const unsigned groups[] = {0, 1, 4, 5};
      unsigned group = groups[(v >> 12) & 3];
      bool memory = false;
      unsigned opcode = 0, modrm = 0;
      if (action == 0) {
        opcode = 0xd9;
        memory = true;
        ++depth;
      } else if (action == 1) {
        opcode = 0xd9;
        modrm = 0xc0 | reg;
        ++depth;
      } else if (action == 2) {
        opcode = 0xd9;
        modrm = 0xc8 | reg;
      } else if (action == 3) {
        opcode = 0xd8;
        modrm = group << 3;
        memory = true;
      } else if (action == 4) {
        opcode = 0xd8;
        modrm = 0xc0 | (group << 3) | reg;
      } else if (action == 5 && depth > 1) {
        opcode = 0xde;
        modrm = 0xc0 | (group << 3) | (1 + reg % (depth - 1));
        --depth;
      } else {
        opcode = 0xd9;
        modrm = (v & 1) ? 0x18 : 0x10;
        memory = true;
        if (v & 1)
          --depth;
      }
      code[n++] = (uint8_t)opcode;
      if (!memory)
        code[n++] = (uint8_t)modrm;
      else if (v & 2) {
        code[n++] = (uint8_t)(modrm | 0x44);
        code[n++] = 0x24;
        code[n++] = 4;
      } else {
        unsigned offset = ((v >> 16) % 80) * 4;
        if (offset == 0)
          code[n++] = (uint8_t)(modrm | 1);
        else if (offset < 128) {
          code[n++] = (uint8_t)(modrm | 0x41);
          code[n++] = (uint8_t)offset;
        } else {
          code[n++] = (uint8_t)(modrm | 0x81);
          for (unsigned j = 0; j < 4; ++j)
            code[n++] = (uint8_t)(offset >> (j * 8));
        }
      }
    }
    if (!depth) {
      code[n++] = 0xd9;
      code[n++] = 1;
      ++depth;
    }
    while (depth > 1) {
      code[n++] = 0xde;
      code[n++] = 0xc1;
      --depth;
    }
    /* Alternate object and stack final loads to test FIP/FDP/FOP restoration.
     */
    if (program & 1) {
      code[n++] = 0xd9;
      code[n++] = 0x19;
      code[n++] = 0xd9;
      code[n++] = 1;
    } else {
      const uint8_t tail[] = {0xd9, 0x5c, 0x24, 4, 0xd9, 0x44, 0x24, 4};
      memcpy(code + n, tail, sizeof(tail));
      n += sizeof(tail);
    }
    code[n++] = 0xc2;
    code[n++] = 4;
    code[n++] = 0;
    struct fixture f = {"generated", code, n, NULL, NULL, NULL};
    if (!prepare(&f)) {
      require(false, "compile generated supported program");
      return;
    }
    float data[80];
    for (unsigned sample = 0; sample < 100; ++sample) {
      for (unsigned j = 0; j < 80; ++j)
        data[j] = from_bits((random_value(&seed) & 0x807fffff) | (125u << 23));
      float input =
          from_bits((random_value(&seed) & 0x807fffff) | (126u << 23));
      bad += compare(&f, data, input, 0, sample % 4, 0x9fc0, sample % 8, false,
                     bad < 3);
      ++comparisons;
    }
    fast += x87jit_get_stats(f.block).fast_calls;
    release(&f);
  }
  require(fast > 25000, "generated programs exercise compiled path");
  printf("generated programs=300 comparisons=30000 fast=%u failures=%u\n", fast,
         bad);
  failures += bad;
}
struct worker {
  struct fixture *f;
  unsigned index, bad;
};
static DWORD WINAPI concurrent(void *arg) {
  struct worker *w = arg;
  float data[80];
  init(data);
  for (unsigned i = 0; i < 5000; ++i)
    w->bad += compare(w->f, data, .125f, i & 1 ? 0x200 : 0, w->index, 0x9fc0,
                      w->index, false, false);
  return 0;
}
static void threads(struct fixture *f) {
  struct worker workers[4];
  HANDLE handles[4];
  struct x87jit_stats before = x87jit_get_stats(f->block);
  for (unsigned i = 0; i < 4; ++i) {
    workers[i] = (struct worker){f, i, 0};
    handles[i] = CreateThread(NULL, 0, concurrent, &workers[i], 0, NULL);
    if (!handles[i]) {
      fprintf(stderr, "CreateThread failed\n");
      exit(2);
    }
  }
  require(WaitForMultipleObjects(4, handles, TRUE, INFINITE) == WAIT_OBJECT_0,
          "all concurrent calls complete");
  for (unsigned i = 0; i < 4; ++i) {
    require(workers[i].bad == 0, "per-thread rounding/environment isolation");
    CloseHandle(handles[i]);
  }
  struct x87jit_stats after = x87jit_get_stats(f->block);
  require(after.fast_calls - before.fast_calls == 10000 &&
              after.fallback_calls - before.fallback_calls == 10000,
          "shared code and exact atomic counters");
  puts("concurrency: 20000 calls on four threads");
}
static void benchmark(struct fixture *f) {
  struct x87jit_block *uncounted = NULL;
  require(x87jit_compile(f->original, f->length, 320, false, &uncounted) ==
              X87JIT_OK,
          "compile uninstrumented benchmark");
  if (!uncounted)
    return;
  LARGE_INTEGER hz, a, b;
  QueryPerformanceFrequency(&hz);
  for (unsigned variant = 0; variant < 2; ++variant) {
    x87jit_fn fn = variant ? x87jit_entry(uncounted) : f->original;
    float data[80];
    init(data);
    if (!strcmp(f->name, "filter")) {
      memset(data, 0, sizeof(data));
      data[2] = .165f;
      data[5] = -1.668f;
      data[6] = .668f;
      data[21] = 1;
      data[23] = -1;
    }
    reset(0, 3, 0x1f80, 0);
    volatile float sum = 0;
    QueryPerformanceCounter(&a);
    for (unsigned i = 0; i < 500000; ++i)
      sum += fn(data, (i % 1000) * .001f - .5f);
    QueryPerformanceCounter(&b);
    printf("%s %s ns/call=%.2f checksum=%g\n", f->name,
           variant ? "JIT" : "original",
           (double)(b.QuadPart - a.QuadPart) * 1e9 / hz.QuadPart / 500000,
           (double)sum);
  }
  x87jit_destroy(uncounted);
}
int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
#define FIXTURE(name)                                                          \
  {                                                                            \
    #name, pattern_##name, (size_t)(pattern_##name##_end - pattern_##name),    \
        NULL, NULL, NULL                                                       \
  }
  struct fixture fixtures[] = {
      FIXTURE(memory),
      FIXTURE(stack),
      FIXTURE(transaction),
      FIXTURE(depth),
#ifdef HAVE_ORIGINAL_FILTER
      {"filter", original_code, sizeof(original_code), NULL, NULL, NULL},
#endif
  };
  struct x87jit_block *invalid = (void *)1;
  const uint8_t rejected[] = {0xcc, 0xc3};
  require(x87jit_compile((x87jit_fn)rejected, sizeof(rejected), 320, true,
                         &invalid) == X87JIT_UNSUPPORTED &&
              !invalid,
          "unsupported code never publishes an entry");
  for (unsigned i = 0; i < sizeof(fixtures) / sizeof(*fixtures); ++i) {
    struct fixture *f = &fixtures[i];
    if (!prepare(f)) {
      printf("compile failed: %s\n", f->name);
      return 2;
    }
    struct x87jit_stats stats = x87jit_get_stats(f->block);
    printf("compiled %s source=%zu code=%zu ops=%u slots=%u\n", f->name,
           f->length, stats.code_bytes, stats.instructions, stats.memory_slots);
    guards(f);
    if (!strcmp(f->name, "transaction"))
      rollback(f);
    differential(f);
    if (!strcmp(f->name, "memory"))
      threads(f);
    if (!strcmp(f->name, "memory") || !strcmp(f->name, "filter"))
      benchmark(f);
    release(f);
  }
  random_programs();
  printf("JIT comparisons=%u failures=%u\n", comparisons, failures);
  return failures ? 1 : 0;
}
