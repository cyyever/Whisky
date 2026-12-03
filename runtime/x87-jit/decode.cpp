// C++26 bounded x87 leaf-function decoder, exporting C ABI (x87_decode).
#include "ir.h"

#include <bit>
#include <cstring>
#include <span>

namespace {

[[nodiscard]] bool decode_memory(std::span<const uint8_t> bytes, size_t &at,
                                 unsigned modrm, size_t object_bytes,
                                 x87_ir &ir, unsigned &slot) noexcept {
  const unsigned mod = modrm >> 6;
  const unsigned base = modrm & 7u;
  int32_t displacement = 0;

  if (base == 4) {
    // Only ESP, without an index register.
    if (at == bytes.size())
      return false;
    if (bytes[at++] != 0x24)
      return false;
  } else if (base != 1) {
    return false;
  }

  if (mod == 1) {
    if (at == bytes.size())
      return false;
    displacement = static_cast<int8_t>(bytes[at++]);
  } else if (mod == 2) {
    if (bytes.size() - at < 4)
      return false;
    uint32_t value = 0;
    for (unsigned i = 0; i < 4; ++i)
      value |= static_cast<uint32_t>(bytes[at++]) << (8u * i);
    displacement = std::bit_cast<int32_t>(value);
  }

  if (base == 4) {
    if (displacement != 4)
      return false;
  } else if (displacement < 0 || (displacement & 3) != 0 ||
             static_cast<size_t>(displacement) + 4 > object_bytes) {
    return false;
  }

  const bool is_arg = (base == 4);
  for (slot = 0; slot < ir.slot_count; ++slot) {
    if (ir.slots[slot].argument == is_arg &&
        ir.slots[slot].offset == static_cast<unsigned>(displacement))
      return true;
  }
  if (ir.slot_count == X87_MAX_SLOTS)
    return false;
  ir.slots[ir.slot_count++] = x87_slot{
      .offset = static_cast<unsigned>(displacement),
      .argument = is_arg,
      .read_initial = false,
      .written = false,
  };
  return true;
}

} // namespace

extern "C" bool x87_decode(const uint8_t *raw_bytes, size_t length,
                           size_t object_bytes, struct x87_ir *ir) {
  if (!ir)
    return false;
  std::memset(ir, 0, sizeof(*ir));
  if (!raw_bytes || length == 0 || length > X87_MAX_BYTES ||
      object_bytes > 4096)
    return false;

  const std::span<const uint8_t> bytes{raw_bytes, length};
  unsigned depth = 0;

  for (size_t at = 0; at < bytes.size();) {
    const unsigned start = static_cast<unsigned>(at);
    const unsigned opcode = bytes[at++];

    if (opcode == 0xc2) {
      return bytes.size() - at == 2 && bytes[at] == 4 && bytes[at + 1] == 0 &&
             depth == 1 && ir->count != 0 &&
             ir->ops[ir->count - 1].op == X87_LOAD;
    }
    if (ir->count == X87_MAX_OPS || at == bytes.size())
      return false;

    const unsigned modrm = bytes[at++];
    const unsigned group = (modrm >> 3) & 7u;
    x87_insn op{};
    op.offset = start;

    if (modrm < 0xc0) {
      if (opcode == 0xd9 && (group == 0 || group == 2 || group == 3)) {
        op.op = (group == 0) ? X87_LOAD : X87_STORE;
        op.pop = (group == 3);
      } else if (opcode == 0xd8 &&
                 (group == 0 || group == 1 || group == 4 || group == 5)) {
        op.op = (group == 0) ? X87_ADD : (group == 1) ? X87_MUL : X87_SUB;
        op.reverse = (group == 5);
      } else {
        return false;
      }
      op.memory = true;
      if (!decode_memory(bytes, at, modrm, object_bytes, *ir, op.slot))
        return false;
      x87_slot &s = ir->slots[op.slot];
      if (op.op == X87_STORE)
        s.written = true;
      else if (!s.written)
        s.read_initial = true;
    } else {
      op.reg = modrm & 7u;
      if (op.reg >= depth)
        return false;
      if (opcode == 0xd9 && group <= 1) {
        op.op = group ? X87_SWAP : X87_DUP;
      } else if ((opcode == 0xd8 || opcode == 0xde) &&
                 (group == 0 || group == 1 || group == 4 || group == 5)) {
        op.op = (group == 0) ? X87_ADD : (group == 1) ? X87_MUL : X87_SUB;
        op.pop = (opcode == 0xde);
        // D8 /5: ST0 = STi - ST0; DE /4: STi = ST0 - STi.
        op.reverse = (group == (op.pop ? 4u : 5u));
        if (op.pop && op.reg == 0)
          return false;
      } else {
        return false;
      }
    }

    if (op.op == X87_LOAD || op.op == X87_DUP) {
      if (depth == 8)
        return false;
      ++depth;
    } else {
      if (depth == 0)
        return false;
      if (op.pop)
        --depth;
    }

    ir->last_opcode = static_cast<uint16_t>(((opcode & 7u) << 8) | modrm);
    ir->ops[ir->count++] = op;
  }
  return false;
}
