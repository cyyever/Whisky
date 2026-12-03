#ifndef WHISKY_X87_IR_H
#define WHISKY_X87_IR_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { X87_MAX_OPS = 128, X87_MAX_SLOTS = 64, X87_MAX_BYTES = 512 };
enum x87_op {
  X87_LOAD,
  X87_STORE,
  X87_DUP,
  X87_SWAP,
  X87_ADD,
  X87_MUL,
  X87_SUB
};
struct x87_insn {
  enum x87_op op;
  unsigned offset, slot, reg;
  bool memory, pop, reverse;
};
struct x87_slot {
  unsigned offset;
  bool argument, read_initial, written;
};
struct x87_ir {
  struct x87_insn ops[X87_MAX_OPS];
  struct x87_slot slots[X87_MAX_SLOTS];
  unsigned count, slot_count;
  uint16_t last_opcode;
};
/* Bounded decoder, also built natively for sanitizer/fuzz tests. */
bool x87_decode(const uint8_t *bytes, size_t length, size_t object_bytes,
                struct x87_ir *ir);

#ifdef __cplusplus
}
#endif
#endif
