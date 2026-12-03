#include "ir.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static const uint8_t valid[] = {0xd9, 0x44, 0x24, 4, 0xd8, 1,
                                0xd9, 0x5c, 0x24, 4, 0xd9, 0x44,
                                0x24, 4,    0xc2, 4, 0};
int main(void) {
  struct x87_ir ir;
  assert(x87_decode(valid, sizeof(valid), 4, &ir));
  assert(ir.count == 4 && ir.slot_count == 2);
  assert(!x87_decode(NULL, 4, 4, &ir));
  assert(!x87_decode(valid, sizeof(valid), 4, NULL));
  assert(!x87_decode(valid, sizeof(valid), 3, &ir));
  assert(!x87_decode(valid, sizeof(valid), 4097, &ir));
  for (size_t n = 0; n < sizeof(valid); ++n)
    assert(!x87_decode(valid, n, 4, &ir));
  const uint8_t bad[][8] = {
      {0xeb, 0, 0xc2, 4, 0},             /* branch */
      {0xd9, 0x00, 0xc2, 4, 0},          /* EAX addressing */
      {0xd9, 0x41, 0xff, 0xc2, 4, 0},    /* negative object offset */
      {0xd9, 0x41, 2, 0xc2, 4, 0},       /* overlapping fields */
      {0xd9, 0x44, 0x64, 4, 0xc2, 4, 0}, /* indexed stack address */
      {0xd9, 0x44, 0x24, 0, 0xc2, 4, 0}, /* return address */
      {0xd9, 0x19, 0xc2, 4, 0},          /* empty stack store */
      {0xd9, 0xc0, 0xc2, 4, 0},          /* empty stack duplicate */
      {0xdd, 1, 0xc2, 4, 0},             /* double precision memory */
      {0xd9, 1, 0xd8, 0x31, 0xc2, 4, 0}, /* divide */
      {0xd9, 1, 0xc3},                   /* unsupported calling convention */
      {0xd9, 1, 0xc2, 4, 0, 0x90}        /* trailing bytes */
  };
  const unsigned bad_lengths[] = {5, 5, 6, 6, 7, 7, 5, 5, 5, 7, 3, 6};
  for (unsigned i = 0; i < sizeof(bad) / sizeof(*bad); ++i)
    assert(!x87_decode(bad[i], bad_lengths[i], 256, &ir));
  uint8_t deep[64];
  size_t n = 0;
  for (unsigned i = 0; i < 9; ++i) {
    deep[n++] = 0xd9;
    deep[n++] = 1;
  }
  deep[n++] = 0xc2;
  deep[n++] = 4;
  deep[n++] = 0;
  assert(!x87_decode(deep, n, 4, &ir));

  /* Exercise every first opcode/modrm with a valid suffix, then fuzz exact
   * buffer extents. No random bytes are executed by this decoder-only test. */
  uint8_t mutated[sizeof(valid)];
  for (unsigned i = 0; i < 65536; ++i) {
    memcpy(mutated, valid, sizeof(mutated));
    mutated[0] = i >> 8;
    mutated[1] = i;
    x87_decode(mutated, sizeof(mutated), 256, &ir);
  }
  uint32_t seed = 0x87;
  uint8_t bytes[X87_MAX_BYTES + 1];
  for (unsigned i = 0; i < 200000; ++i) {
    seed = seed * 1664525u + 1013904223u;
    size_t size = seed % sizeof(bytes);
    for (size_t j = 0; j < size; ++j) {
      seed = seed * 1664525u + 1013904223u;
      bytes[j] = seed >> 24;
    }
    /* VLA has a redzone under ASan, even though its size varies per iteration.
     */
    uint8_t bounded[size ? size : 1];
    memcpy(bounded, bytes, size);
    if (x87_decode(bounded, size, 256, &ir)) {
      assert(ir.count <= X87_MAX_OPS && ir.slot_count <= X87_MAX_SLOTS);
      for (unsigned j = 0; j < ir.count; ++j)
        assert(ir.ops[j].offset < size);
    }
  }
  puts("decoder: rejection, truncation and 200000 fuzz cases passed");
  return 0;
}
