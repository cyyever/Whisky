// C++26 transactional i386 leaf x87-to-SSE JIT, exporting C ABI (x87-jit.h).
#include "ir.h"
#include "x87-jit.h"

#include <array>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <utility>
#include <windows.h>

#if !defined(__i386__)
#error This emitter implements only the i386 Windows thiscall ABI
#endif

struct x87jit_block {
  void *code;
  size_t code_bytes;
  unsigned instructions, slots;
  std::atomic<uint32_t> fast, fallback;
};

namespace {

constexpr size_t kCodeCapacity = X87JIT_MAX_CODE_BYTES;
constexpr size_t kMaxBranches = 512;
// Stack frame: x87 environment, original MXCSR, working MXCSR, scratch,
// followed by transactional binary32 memory slots.
constexpr unsigned kEnv = 0;
constexpr unsigned kMxcsr = 28;
constexpr unsigned kWork = 32;
constexpr unsigned kScratch = 36;
constexpr unsigned kSlots = 40;

class LeafEmitter {
public:
  std::array<uint8_t, kCodeCapacity> code{};
  size_t size = 0;
  std::array<size_t, kMaxBranches> branches{};
  unsigned branch_count = 0;
  bool failed = false;

  void emit8(unsigned b) noexcept {
    if (size == code.size()) {
      failed = true;
      return;
    }
    code[size++] = static_cast<uint8_t>(b);
  }

  void word(unsigned w) noexcept {
    emit8(w);
    emit8(w >> 8);
  }

  void dword(uint32_t v) noexcept {
    word(v);
    word(v >> 16);
  }

  // All memory operands use disp32, with an explicit ESP SIB when necessary.
  void mem(unsigned reg, unsigned base, unsigned offset) noexcept {
    emit8(0x80u | (reg << 3) | base);
    if (base == 4)
      emit8(0x24);
    dword(offset);
  }

  void fp_env(unsigned group) noexcept {
    emit8(0xd9);
    mem(group, 4, kEnv);
  }

  void mxcsr(unsigned group, unsigned offset) noexcept {
    emit8(0x0f);
    emit8(0xae);
    mem(group, 4, offset);
  }

  size_t jump(unsigned condition) noexcept {
    emit8(0x0f);
    emit8(0x80u | condition);
    const size_t at = size;
    dword(0);
    return at;
  }

  void fix(size_t at, size_t target) noexcept {
    if (at + 4 > size) {
      failed = true;
      return;
    }
    const uint32_t delta = static_cast<uint32_t>(target - (at + 4));
    for (unsigned i = 0; i < 4; ++i)
      code[at + i] = static_cast<uint8_t>(delta >> (8u * i));
  }

  void fallback_if(unsigned condition) noexcept {
    if (branch_count == branches.size()) {
      failed = true;
      return;
    }
    branches[branch_count++] = jump(condition);
  }

  void stack(bool release, unsigned frame) noexcept {
    emit8(0x81);
    emit8(release ? 0xc4 : 0xec);
    dword(frame);
  }

  void immediate(unsigned group, uint32_t value) noexcept {
    emit8(0x81);
    emit8(0xc0u | (group << 3)); // operation on EAX
    dword(value);
  }

  void sse_mem(unsigned opcode, unsigned reg, unsigned offset) noexcept {
    emit8(0xf3);
    emit8(0x0f);
    emit8(opcode);
    mem(reg, 4, offset);
  }

  void sse_reg(unsigned opcode, unsigned dst, unsigned src) noexcept {
    emit8(0xf3);
    emit8(0x0f);
    emit8(opcode);
    emit8(0xc0u | (dst << 3) | src);
  }

  void counter(uint32_t address) noexcept {
    emit8(0xf0); // lock inc dword [absolute]
    emit8(0xff);
    emit8(0x05);
    dword(address);
  }

  void normal_or_zero() noexcept {
    emit8(0x01); // add eax, eax
    emit8(0xc0);
    const size_t zero = jump(4);
    immediate(5, 0x01000000u);
    immediate(7, 0xfdffffffu);
    fallback_if(7);
    fix(zero, size);
  }

  void check_result(unsigned reg) noexcept {
    emit8(0x66); // movd eax, xmmN
    emit8(0x0f);
    emit8(0x7e);
    emit8(0xc0u | (reg << 3));
    normal_or_zero();
  }

  bool emit(const x87_ir &ir, uint32_t original, unsigned object_bytes,
            uint32_t fast_counter, uint32_t slow_counter) noexcept {
    if (ir.count == 0 || ir.count > X87_MAX_OPS)
      return false;
    const unsigned frame = kSlots + 4u * ir.slot_count;
    stack(false, frame);
    mxcsr(3, kMxcsr); // stmxcsr
    fp_env(6);        // fnstenv (if CW&0x3f==0x3f, CW is unchanged; fallback runs fldenv)

    emit8(0x0f);
    emit8(0xb7);
    mem(0, 4, kEnv); // movzx eax, cw
    immediate(4, 0x33fu);
    immediate(7, 0x3fu);
    fallback_if(5);

    emit8(0x66);
    emit8(0x83);
    mem(7, 4, kEnv + 8);
    emit8(0xff);
    fallback_if(5); // tag word must be empty

    emit8(0xf6);
    mem(0, 4, kEnv + 4);
    emit8(0x80);
    fallback_if(5); // pending x87 exception summary

    emit8(0xf6);
    emit8(0xc1);
    emit8(3); // test cl, 3
    fallback_if(5);

    emit8(0x8d);
    mem(0, 4, frame + 4); // lea eax, argument
    emit8(0x29);
    emit8(0xc8); // sub eax, ecx
    immediate(7, object_bytes);
    fallback_if(2); // object overlaps argument

    for (unsigned i = 0; i < ir.slot_count; ++i) {
      const x87_slot &s = ir.slots[i];
      if (!s.read_initial)
        continue;
      emit8(0x8b);
      mem(0, s.argument ? 4u : 1u, s.argument ? frame + 4u : s.offset);
      emit8(0x89);
      mem(0, 4, kSlots + 4u * i);
      normal_or_zero();
    }

    emit8(0x0f);
    emit8(0xb7);
    mem(0, 4, kEnv);
    immediate(4, 0xc00u);
    emit8(0xc1);
    emit8(0xe0);
    emit8(3); // RC: x87 bits 10..11 -> SSE 13..14
    immediate(1, 0x1f80u);
    emit8(0x89);
    mem(0, 4, kWork);
    mxcsr(2, kWork);

    std::array<unsigned, 8> map{};
    unsigned depth = 0;
    for (unsigned i = 0; i < ir.count; ++i) {
      const x87_insn &op = ir.ops[i];
      if (op.op == X87_LOAD || op.op == X87_DUP) {
        unsigned used = 0, reg = 0;
        for (unsigned j = 0; j < depth; ++j)
          used |= 1u << map[j];
        while (used & (1u << reg))
          ++reg;
        if (op.op == X87_LOAD)
          sse_mem(0x10, reg, kSlots + 4u * op.slot);
        else
          sse_reg(0x10, reg, map[op.reg]);
        for (unsigned j = depth; j > 0; --j)
          map[j] = map[j - 1];
        map[0] = reg;
        ++depth;
      } else if (op.op == X87_SWAP) {
        std::swap(map[0], map[op.reg]);
      } else if (op.op == X87_STORE) {
        sse_mem(0x11, map[0], kSlots + 4u * op.slot);
      } else {
        const unsigned dst = map[op.pop ? op.reg : 0];
        const unsigned src = map[op.pop ? 0 : op.reg];
        const unsigned opcode = (op.op == X87_ADD)   ? 0x58u
                                : (op.op == X87_MUL) ? 0x59u
                                                     : 0x5cu;
        if (op.reverse) {
          sse_mem(0x11, dst, kScratch);
          if (op.memory)
            sse_mem(0x10, dst, kSlots + 4u * op.slot);
          else
            sse_reg(0x10, dst, src);
          sse_mem(opcode, dst, kScratch);
        } else if (op.memory) {
          sse_mem(opcode, dst, kSlots + 4u * op.slot);
        } else {
          sse_reg(opcode, dst, src);
        }
        check_result(dst);
      }
      if (op.pop) {
        --depth;
        for (unsigned j = 0; j < depth; ++j)
          map[j] = map[j + 1];
      }
    }

    mxcsr(3, kWork);
    emit8(0xf6);
    mem(0, 4, kWork);
    emit8(0x1f);
    fallback_if(5);

    // Commit final memory values
    for (unsigned i = 0; i < ir.slot_count; ++i) {
      const x87_slot &s = ir.slots[i];
      if (!s.written)
        continue;
      emit8(0x8b);
      mem(0, 4, kSlots + 4u * i);
      emit8(0x89);
      mem(0, s.argument ? 4u : 1u, s.argument ? frame + 4u : s.offset);
    }

    emit8(0x8b);
    mem(0, 4, kWork);
    immediate(4, 0x20u);
    emit8(0x66);
    emit8(0x09);
    mem(0, 4, kEnv + 4);
    fp_env(4);
    mxcsr(2, kMxcsr);

    const x87_insn &last = ir.ops[ir.count - 1];
    const x87_slot &last_slot = ir.slots[last.slot];
    emit8(0xd9);
    mem(0, 4, kSlots + 4u * last.slot); // result in ST0

    fp_env(6);
    emit8(0xc7);
    mem(0, 4, kEnv + 12);
    dword(original + last.offset);
    emit8(0x66);
    emit8(0xc7);
    mem(0, 4, kEnv + 18);
    word(ir.last_opcode);
    emit8(0x8d);
    mem(0, last_slot.argument ? 4u : 1u,
        last_slot.argument ? frame + 4u : last_slot.offset);
    emit8(0x89);
    mem(0, 4, kEnv + 20);
    emit8(0x8c);
    emit8(last_slot.argument ? 0xd0 : 0xd8); // mov ax, ss/ds
    emit8(0x66);
    emit8(0x89);
    mem(0, 4, kEnv + 24);
    fp_env(4);

    if (fast_counter)
      counter(fast_counter);
    stack(true, frame);
    emit8(0xc2);
    word(4);

    const size_t slow = size;
    mxcsr(2, kMxcsr);
    fp_env(4);
    if (slow_counter)
      counter(slow_counter);
    stack(true, frame);
    emit8(0xb8);
    dword(original);
    emit8(0xff);
    emit8(0xe0); // jmp original

    for (unsigned i = 0; i < branch_count; ++i)
      fix(branches[i], slow);
    return !failed;
  }
};

} // namespace

extern "C" enum x87jit_result
x87jit_build_image(const void *source, size_t length, size_t object_bytes,
                   uint32_t original_address, uint32_t fast_counter,
                   uint32_t slow_counter, void *output, size_t capacity,
                   size_t *written) {
  if (!written)
    return X87JIT_UNSUPPORTED;
  *written = 0;
  x87_ir ir{};
  if (!output || !original_address ||
      (fast_counter != 0) != (slow_counter != 0) ||
      ((fast_counter | slow_counter) & 3u) != 0 ||
      (fast_counter != 0 && fast_counter == slow_counter) ||
      !x87_decode(static_cast<const uint8_t *>(source), length, object_bytes,
                  &ir))
    return X87JIT_UNSUPPORTED;

  auto *e = static_cast<LeafEmitter *>(std::calloc(1, sizeof(LeafEmitter)));
  if (!e)
    return X87JIT_NO_MEMORY;
  const bool ok =
      e->emit(ir, original_address, static_cast<unsigned>(object_bytes),
              fast_counter, slow_counter) &&
      e->size <= capacity;
  if (ok) {
    std::memcpy(output, e->code.data(), e->size);
    *written = e->size;
  }
  std::free(e);
  return ok ? X87JIT_OK : X87JIT_UNSUPPORTED;
}

extern "C" enum x87jit_result
x87jit_compile(x87jit_fn original, size_t length, size_t object_bytes,
               bool counters, struct x87jit_block **out) {
  if (!out)
    return X87JIT_UNSUPPORTED;
  *out = nullptr;
  x87_ir ir{};
  if (!x87_decode(reinterpret_cast<const uint8_t *>(original), length,
                  object_bytes, &ir))
    return X87JIT_UNSUPPORTED;

  auto *block = static_cast<x87jit_block *>(std::calloc(1, sizeof(x87jit_block)));
  auto *e = static_cast<LeafEmitter *>(std::calloc(1, sizeof(LeafEmitter)));
  if (!block || !e) {
    std::free(e);
    std::free(block);
    return X87JIT_NO_MEMORY;
  }
  block->fast.store(0, std::memory_order_relaxed);
  block->fallback.store(0, std::memory_order_relaxed);

  const uint32_t orig_addr =
      static_cast<uint32_t>(reinterpret_cast<uintptr_t>(original));
  const uint32_t fast_addr =
      counters ? static_cast<uint32_t>(reinterpret_cast<uintptr_t>(&block->fast))
               : 0u;
  const uint32_t slow_addr =
      counters
          ? static_cast<uint32_t>(reinterpret_cast<uintptr_t>(&block->fallback))
          : 0u;

  if (!e->emit(ir, orig_addr, static_cast<unsigned>(object_bytes), fast_addr,
               slow_addr)) {
    std::free(e);
    std::free(block);
    return X87JIT_UNSUPPORTED;
  }

  block->code =
      VirtualAlloc(nullptr, e->size, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  if (!block->code) {
    std::free(e);
    std::free(block);
    return X87JIT_NO_MEMORY;
  }
  std::memcpy(block->code, e->code.data(), e->size);
  block->code_bytes = e->size;
  block->instructions = ir.count;
  block->slots = ir.slot_count;
  std::free(e);

  DWORD old = 0;
  if (!VirtualProtect(block->code, block->code_bytes, PAGE_EXECUTE_READ, &old) ||
      !FlushInstructionCache(GetCurrentProcess(), block->code,
                             block->code_bytes)) {
    x87jit_destroy(block);
    return X87JIT_PUBLISH_FAILED;
  }
  *out = block;
  return X87JIT_OK;
}

extern "C" x87jit_fn x87jit_entry(const struct x87jit_block *block) {
  return block ? reinterpret_cast<x87jit_fn>(block->code) : nullptr;
}

extern "C" struct x87jit_stats
x87jit_get_stats(const struct x87jit_block *block) {
  if (!block)
    return x87jit_stats{};
  return x87jit_stats{
      block->code_bytes,
      block->instructions,
      block->slots,
      block->fast.load(std::memory_order_relaxed),
      block->fallback.load(std::memory_order_relaxed),
  };
}

extern "C" void x87jit_destroy(struct x87jit_block *block) {
  if (block) {
    if (block->code)
      VirtualFree(block->code, 0, MEM_RELEASE);
    std::free(block);
  }
}
