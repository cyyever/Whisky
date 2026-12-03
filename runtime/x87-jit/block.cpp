// Standalone C++26 straight-line i386 + x87-to-SSE2 translator with recursive
// direct-call inlining, store-to-load peephole elimination, and C ABI export.
// Built with -std=c++26 -fno-exceptions -fno-rtti for zero C++ runtime
// dependency when linked into pure C callers or Wine DLLs.
#include "x87-jit.h"

#include <array>
#include <bit>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <expected>
#include <limits>
#include <span>
#include <utility>

namespace x87jit {

constexpr unsigned kMaxCallDepth = 4;
constexpr unsigned kMaxInsnsPerFn = 512;
constexpr unsigned kMaxTotalInsns = 2048;
constexpr size_t kMaxFnBytes = 2048;

// Stack frame below EBP:
//   [ebp - 128 .. ebp - 1]   SAVE_XMM (xmm0..xmm7, 128 bytes)
//   [ebp - 156 .. ebp - 129] SAVE_ENV (28 bytes)
//   [ebp - 160 .. ebp - 157] SAVE_MXCSR (4 bytes)
//   [ebp - 164 .. ebp - 161] WORK_MXCSR (4 bytes)
//   [ebp - 168 .. ebp - 165] SAVE_EAX (4 bytes)
//   [ebp - 176 .. ebp - 169] SIGNMASK64 (8 bytes: 0, 0x80000000)
//   [ebp - 184 .. ebp - 177] SCRATCH64 (8 bytes)
//   [ebp - 192 .. ebp - 185] SPILL64 (8 bytes)
//   [ebp - 200 .. ebp - 193] ONE64 (8 bytes: 1.0)
constexpr int32_t kJitFrameSize = 208;
constexpr int32_t kOffSaveXmm = -128;
constexpr int32_t kOffSaveEnv = -156;
constexpr int32_t kOffSaveMxcsr = -160;
constexpr int32_t kOffWorkMxcsr = -164;
constexpr int32_t kOffSaveEax = -168;
constexpr int32_t kOffSignMask64 = -176;
constexpr int32_t kOffScratch64 = -184;
constexpr int32_t kOffSpill64 = -192;
constexpr int32_t kOffOne64 = -200;

// Compile-time lookup table for straight-line 32-bit GPR ALU/MOV/LEA opcodes.
constexpr auto kPassthroughGprOpcodes = []() consteval {
  std::array<bool, 256> t{};
  for (uint8_t op : {0x01, 0x03, 0x09, 0x0b, 0x21, 0x23, 0x29, 0x2b, 0x31,
                     0x33, 0x89, 0x8b, 0x8d}) {
    t[op] = true;
  }
  return t;
}();

// Compile-time lookup table mapping x87 arithmetic group -> SSE2 sd opcode.
constexpr std::array<uint8_t, 8> kSseArithOpcode = {
    0x58, // /0 addsd
    0x59, // /1 mulsd
    0x00, // /2 (fcom - unsupported)
    0x00, // /3 (fcomp - unsupported)
    0x5c, // /4 subsd
    0x5c, // /5 subsd (reverse)
    0x5e, // /6 divsd
    0x5e, // /7 divsd (reverse)
};

struct ModRM {
  uint8_t mod = 0;
  uint8_t reg = 0;
  uint8_t rm = 0;
  bool has_sib = false;
  uint8_t sib = 0;
  uint8_t disp_size = 0;
  int32_t disp = 0;

  [[nodiscard]] constexpr bool same_mem(const ModRM &other) const noexcept {
    return mod == other.mod && rm == other.rm && has_sib == other.has_sib &&
           sib == other.sib && disp_size == other.disp_size &&
           disp == other.disp;
  }

  [[nodiscard]] constexpr bool uses_ebp() const noexcept {
    if (mod == 3)
      return rm == 5;
    if (!has_sib)
      return rm == 5 && mod != 0;
    const uint8_t base = sib & 7u;
    const uint8_t index = (sib >> 3) & 7u;
    return (base == 5 && mod != 0) || index == 5;
  }

  // Adjust top-level ESP-relative accesses that reach above the function's own
  // stack frame into caller stack arguments (past saved EBP + JIT frame).
  [[nodiscard]] constexpr bool adjust_esp(unsigned call_depth,
                                          int32_t esp_delta) noexcept {
    if (uses_ebp())
      return false;
    if (mod == 3 || call_depth != 0)
      return true;
    const bool uses_esp = has_sib ? ((sib & 7u) == 4) : (rm == 4);
    if (!uses_esp)
      return true;
    if (has_sib && ((sib >> 3) & 7u) != 4)
      return false;
    const int32_t local_bytes = -esp_delta;
    if (disp < local_bytes)
      return true;
    constexpr int32_t kShift = kJitFrameSize + 4;
    if (disp > std::numeric_limits<int32_t>::max() - kShift)
      return false;
    disp += kShift;
    mod = 2;
    disp_size = 4;
    return true;
  }
};

struct ParsedModRM {
  ModRM m;
  size_t len;
};

[[nodiscard]] constexpr std::expected<ParsedModRM, x87jit_result>
decode_modrm(std::span<const uint8_t> bytes) noexcept {
  if (bytes.empty())
    return std::unexpected(X87JIT_UNSUPPORTED);
  ModRM m{};
  size_t pos = 0;
  const uint8_t b = bytes[pos++];
  m.mod = b >> 6;
  m.reg = (b >> 3) & 7u;
  m.rm = b & 7u;
  if (m.mod == 3)
    return ParsedModRM{m, pos};

  if (m.rm == 4) {
    if (pos >= bytes.size())
      return std::unexpected(X87JIT_UNSUPPORTED);
    m.has_sib = true;
    m.sib = bytes[pos++];
    if (m.mod == 0 && (m.sib & 7u) == 5)
      m.disp_size = 4;
  } else if (m.mod == 0 && m.rm == 5) {
    m.disp_size = 4;
  }

  if (m.mod == 1)
    m.disp_size = 1;
  else if (m.mod == 2)
    m.disp_size = 4;

  if (m.disp_size == 1) {
    if (pos >= bytes.size())
      return std::unexpected(X87JIT_UNSUPPORTED);
    m.disp = static_cast<int8_t>(bytes[pos++]);
  } else if (m.disp_size == 4) {
    if (bytes.size() - pos < 4)
      return std::unexpected(X87JIT_UNSUPPORTED);
    uint32_t raw = 0;
    for (unsigned i = 0; i < 4; ++i)
      raw |= static_cast<uint32_t>(bytes[pos++]) << (8u * i);
    m.disp = std::bit_cast<int32_t>(raw);
  }
  return ParsedModRM{m, pos};
}

class BlockEmitter {
public:
  std::array<uint8_t, X87JIT_MAX_BLOCK_BYTES> code{};
  size_t size = 0;
  std::array<size_t, 16> fallback_branches{};
  unsigned fallback_count = 0;
  unsigned total_insns = 0;
  std::array<unsigned, 8> x87_map{};
  unsigned x87_depth = 0;
  uint8_t used_xmm_mask = 0;
  bool uses_signmask = false;
  bool uses_one64 = false;
  bool failed = false;

  void emit8(unsigned b) noexcept {
    if (size >= code.size()) {
      failed = true;
      return;
    }
    code[size++] = static_cast<uint8_t>(b);
  }

  void emit16(unsigned w) noexcept {
    emit8(w & 0xffu);
    emit8((w >> 8) & 0xffu);
  }

  void emit32(uint32_t v) noexcept {
    emit16(v & 0xffffu);
    emit16((v >> 16) & 0xffffu);
  }

  void emit_ebp_mem(unsigned reg, int32_t disp) noexcept {
    if (disp >= -128 && disp <= 127) {
      emit8(0x45u | ((reg & 7u) << 3));
      emit8(static_cast<uint8_t>(static_cast<int8_t>(disp)));
    } else {
      emit8(0x85u | ((reg & 7u) << 3));
      emit32(static_cast<uint32_t>(disp));
    }
  }

  void emit_modrm(unsigned reg_field, const ModRM &m) noexcept {
    emit8(((m.mod & 3u) << 6) | ((reg_field & 7u) << 3) | (m.rm & 7u));
    if (m.has_sib)
      emit8(m.sib);
    if (m.disp_size == 1)
      emit8(static_cast<uint8_t>(static_cast<int8_t>(m.disp)));
    else if (m.disp_size == 4)
      emit32(static_cast<uint32_t>(m.disp));
  }

  void emit_fallback_jcc(unsigned cc) noexcept {
    if (fallback_count >= fallback_branches.size()) {
      failed = true;
      return;
    }
    emit8(0x0f);
    emit8(0x80u | (cc & 0xfu));
    fallback_branches[fallback_count++] = size;
    emit32(0);
  }

  void patch_rel32(size_t at, size_t target) noexcept {
    if (at + 4 > size) {
      failed = true;
      return;
    }
    const uint32_t delta = static_cast<uint32_t>(target - (at + 4));
    for (unsigned i = 0; i < 4; ++i)
      code[at + i] = static_cast<uint8_t>(delta >> (8u * i));
  }

  void emit_counter(uint32_t addr) noexcept {
    emit8(0xf0);
    emit8(0xff);
    emit8(0x05);
    emit32(addr);
  }

  void emit_sse_sd_rr(unsigned op, unsigned dst, unsigned src) noexcept {
    used_xmm_mask |= static_cast<uint8_t>((1u << dst) | (1u << src));
    emit8(0xf2);
    emit8(0x0f);
    emit8(op);
    emit8(0xc0u | ((dst & 7u) << 3) | (src & 7u));
  }

  void emit_sse_sd_mem(unsigned op, unsigned reg, const ModRM &m) noexcept {
    used_xmm_mask |= static_cast<uint8_t>(1u << reg);
    emit8(0xf2);
    emit8(0x0f);
    emit8(op);
    emit_modrm(reg, m);
  }

  void emit_sse_sd_ebp(unsigned op, unsigned reg, int32_t disp) noexcept {
    used_xmm_mask |= static_cast<uint8_t>(1u << reg);
    emit8(0xf2);
    emit8(0x0f);
    emit8(op);
    emit_ebp_mem(reg, disp);
  }

  void emit_cvtss2sd_mem(unsigned dst, const ModRM &m) noexcept {
    used_xmm_mask |= static_cast<uint8_t>(1u << dst);
    emit8(0xf3);
    emit8(0x0f);
    emit8(0x5a);
    emit_modrm(dst, m);
  }

  void emit_cvtss2sd_rr(unsigned dst, unsigned src) noexcept {
    used_xmm_mask |= static_cast<uint8_t>((1u << dst) | (1u << src));
    emit8(0xf3);
    emit8(0x0f);
    emit8(0x5a);
    emit8(0xc0u | ((dst & 7u) << 3) | (src & 7u));
  }

  void emit_cvtsd2ss_rr(unsigned dst, unsigned src) noexcept {
    used_xmm_mask |= static_cast<uint8_t>((1u << dst) | (1u << src));
    emit8(0xf2);
    emit8(0x0f);
    emit8(0x5a);
    emit8(0xc0u | ((dst & 7u) << 3) | (src & 7u));
  }

  void emit_movss_store(unsigned src, const ModRM &m) noexcept {
    used_xmm_mask |= static_cast<uint8_t>(1u << src);
    emit8(0xf3);
    emit8(0x0f);
    emit8(0x11);
    emit_modrm(src, m);
  }

  void emit_xorpd_rr(unsigned dst, unsigned src) noexcept {
    used_xmm_mask |= static_cast<uint8_t>((1u << dst) | (1u << src));
    emit8(0x66);
    emit8(0x0f);
    emit8(0x57);
    emit8(0xc0u | ((dst & 7u) << 3) | (src & 7u));
  }

  [[nodiscard]] unsigned alloc_free_xmm() const noexcept {
    unsigned used = 0;
    for (unsigned i = 0; i < x87_depth; ++i)
      used |= 1u << x87_map[i];
    for (unsigned r = 0; r < 8; ++r)
      if ((used & (1u << r)) == 0)
        return r;
    return 8;
  }

  struct ScratchGuard {
    BlockEmitter &e;
    unsigned reg;
    bool spilled;
    ~ScratchGuard() noexcept {
      if (spilled)
        e.emit_sse_sd_ebp(0x10, reg, kOffSpill64);
    }
  };

  [[nodiscard]] ScratchGuard acquire_scratch(unsigned avoid) noexcept {
    unsigned used = 0;
    for (unsigned i = 0; i < x87_depth; ++i)
      used |= 1u << x87_map[i];
    for (unsigned r = 0; r < 8; ++r) {
      if ((used & (1u << r)) == 0 && r != avoid)
        return ScratchGuard{*this, r, false};
    }
    const unsigned pick = (avoid == 7) ? 6u : 7u;
    emit_sse_sd_ebp(0x11, pick, kOffSpill64);
    return ScratchGuard{*this, pick, true};
  }

  void x87_pop() noexcept {
    --x87_depth;
    for (unsigned i = 0; i < x87_depth; ++i)
      x87_map[i] = x87_map[i + 1];
  }

  unsigned x87_push() noexcept {
    const unsigned reg = alloc_free_xmm();
    for (unsigned i = x87_depth; i > 0; --i)
      x87_map[i] = x87_map[i - 1];
    x87_map[0] = reg;
    ++x87_depth;
    used_xmm_mask |= static_cast<uint8_t>(1u << reg);
    return reg;
  }

  std::expected<uint16_t, x87jit_result>
  translate_fn(x87jit_read_fn reader, void *ctx, uint32_t fn_addr,
               unsigned call_depth) noexcept {
    if (call_depth > kMaxCallDepth)
      return std::unexpected(X87JIT_UNSUPPORTED);

    std::array<uint8_t, kMaxFnBytes> buf{};
    size_t avail = 0;
    size_t chunk = buf.size();
    while (avail < buf.size() && chunk >= 1) {
      if (reader(ctx, fn_addr + static_cast<uint32_t>(avail),
                 buf.data() + avail, chunk)) {
        avail += chunk;
        chunk = buf.size() - avail;
      } else {
        chunk /= 2;
      }
    }
    if (avail == 0)
      return std::unexpected(X87JIT_UNSUPPORTED);

    const std::span<const uint8_t> bytes{buf.data(), avail};
    int32_t esp_delta = 0;
    unsigned fn_insns = 0;

    for (size_t at = 0; at < bytes.size();) {
      if (failed || ++fn_insns > kMaxInsnsPerFn ||
          ++total_insns > kMaxTotalInsns)
        return std::unexpected(X87JIT_UNSUPPORTED);

      const uint8_t op = bytes[at++];

      // Return
      if (op == 0xc3) {
        if (esp_delta != 0)
          return std::unexpected(X87JIT_UNSUPPORTED);
        return uint16_t{0};
      }
      if (op == 0xc2) {
        if (bytes.size() - at < 2 || esp_delta != 0)
          return std::unexpected(X87JIT_UNSUPPORTED);
        const uint16_t imm =
            static_cast<uint16_t>(bytes[at] | (uint16_t{bytes[at + 1]} << 8));
        return imm;
      }

      // Direct CALL rel32: recursively inline callee
      if (op == 0xe8) {
        if (bytes.size() - at < 4)
          return std::unexpected(X87JIT_UNSUPPORTED);
        uint32_t raw = 0;
        for (unsigned i = 0; i < 4; ++i)
          raw |= static_cast<uint32_t>(bytes[at++]) << (8u * i);
        const uint32_t target = fn_addr + static_cast<uint32_t>(at) + raw;

        emit8(0x83);
        emit8(0xec);
        emit8(0x04); // sub esp, 4 (placeholder return-address slot)
        const auto callee_ret = translate_fn(reader, ctx, target, call_depth + 1);
        if (!callee_ret)
          return callee_ret;
        const uint32_t pop_bytes = 4u + *callee_ret;
        if (pop_bytes <= 127) {
          emit8(0x83);
          emit8(0xc4);
          emit8(pop_bytes);
        } else {
          emit8(0x81);
          emit8(0xc4);
          emit32(pop_bytes);
        }
        esp_delta += static_cast<int32_t>(*callee_ret);
        if (esp_delta > 0)
          return std::unexpected(X87JIT_UNSUPPORTED);
        continue;
      }

      // push r32 / pop r32
      if (op >= 0x50 && op <= 0x57) {
        const unsigned r = op - 0x50u;
        if (r == 4 || r == 5)
          return std::unexpected(X87JIT_UNSUPPORTED);
        esp_delta -= 4;
        emit8(op);
        continue;
      }
      if (op >= 0x58 && op <= 0x5f) {
        const unsigned r = op - 0x58u;
        if (r == 4 || r == 5)
          return std::unexpected(X87JIT_UNSUPPORTED);
        esp_delta += 4;
        if (esp_delta > 0)
          return std::unexpected(X87JIT_UNSUPPORTED);
        emit8(op);
        continue;
      }

      // add/sub r/m32, imm8 / imm32
      if (op == 0x83 || op == 0x81) {
        auto parsed = decode_modrm(bytes.subspan(at));
        if (!parsed)
          return std::unexpected(parsed.error());
        auto [m, mlen] = *parsed;
        at += mlen;
        if (m.reg != 0 && m.reg != 5)
          return std::unexpected(X87JIT_UNSUPPORTED);

        int32_t imm = 0;
        if (op == 0x83) {
          if (at >= bytes.size())
            return std::unexpected(X87JIT_UNSUPPORTED);
          imm = static_cast<int8_t>(bytes[at++]);
        } else {
          if (bytes.size() - at < 4)
            return std::unexpected(X87JIT_UNSUPPORTED);
          uint32_t raw = 0;
          for (unsigned i = 0; i < 4; ++i)
            raw |= static_cast<uint32_t>(bytes[at++]) << (8u * i);
          imm = std::bit_cast<int32_t>(raw);
        }

        if (m.mod == 3 && m.rm == 4) {
          esp_delta += (m.reg == 0) ? imm : -imm;
          if (esp_delta > 0)
            return std::unexpected(X87JIT_UNSUPPORTED);
        } else {
          if (m.mod == 3 && m.rm == 5)
            return std::unexpected(X87JIT_UNSUPPORTED);
          if (!m.adjust_esp(call_depth, esp_delta))
            return std::unexpected(X87JIT_UNSUPPORTED);
        }
        emit8(op);
        emit_modrm(m.reg, m);
        if (op == 0x83)
          emit8(static_cast<uint8_t>(static_cast<int8_t>(imm)));
        else
          emit32(static_cast<uint32_t>(imm));
        continue;
      }

      // Straight-line 32-bit GPR MOV / LEA / ALU
      if (kPassthroughGprOpcodes[op]) {
        auto parsed = decode_modrm(bytes.subspan(at));
        if (!parsed)
          return std::unexpected(parsed.error());
        auto [m, mlen] = *parsed;
        at += mlen;
        if (op == 0x8d && m.mod == 3)
          return std::unexpected(X87JIT_UNSUPPORTED);
        if (m.reg == 4 || m.reg == 5)
          return std::unexpected(X87JIT_UNSUPPORTED);
        if (m.mod == 3 && (m.rm == 4 || m.rm == 5))
          return std::unexpected(X87JIT_UNSUPPORTED);
        if (!m.adjust_esp(call_depth, esp_delta))
          return std::unexpected(X87JIT_UNSUPPORTED);
        emit8(op);
        emit_modrm(m.reg, m);
        continue;
      }

      // x87 instructions (D8, D9, DC, DD, DE)
      if (op == 0xd8 || op == 0xd9 || op == 0xdc || op == 0xdd || op == 0xde) {
        auto parsed = decode_modrm(bytes.subspan(at));
        if (!parsed)
          return std::unexpected(parsed.error());
        auto [m, mlen] = *parsed;
        at += mlen;

        if (m.mod < 3) {
          if (!m.adjust_esp(call_depth, esp_delta))
            return std::unexpected(X87JIT_UNSUPPORTED);

          // Load / Store m32 (D9) or m64 (DD)
          if ((op == 0xd9 || op == 0xdd) &&
              (m.reg == 0 || m.reg == 2 || m.reg == 3)) {
            const bool is64 = (op == 0xdd);
            if (m.reg == 0) {
              if (x87_depth >= 8)
                return std::unexpected(X87JIT_UNSUPPORTED);
              const unsigned dst = x87_push();
              if (is64)
                emit_sse_sd_mem(0x10, dst, m);
              else
                emit_cvtss2sd_mem(dst, m);
            } else {
              if (x87_depth == 0)
                return std::unexpected(X87JIT_UNSUPPORTED);
              const unsigned src = x87_map[0];
              if (is64) {
                emit_sse_sd_mem(0x11, src, m);
                if (m.reg == 3)
                  x87_pop();
              } else {
                // Peephole: FSTP m32 immediately followed by FLD m32 of the
                // exact same memory operand (MSVC x87 spill-to-float32 idiom).
                // Keep exact float32 rounding + store, but forward via register
                // to avoid store-to-load forwarding stalls.
                bool fused_reload = false;
                if (m.reg == 3 && at < bytes.size() && bytes[at] == 0xd9) {
                  if (auto next = decode_modrm(bytes.subspan(at + 1));
                      next && next->m.mod < 3 && next->m.reg == 0) {
                    ModRM nm = next->m;
                    if (nm.adjust_esp(call_depth, esp_delta) &&
                        nm.same_mem(m)) {
                      const auto scratch = acquire_scratch(src);
                      emit_cvtsd2ss_rr(scratch.reg, src);
                      emit_movss_store(scratch.reg, m);
                      emit_cvtss2sd_rr(src, scratch.reg);
                      at += 1 + next->len;
                      fused_reload = true;
                    }
                  }
                }
                if (!fused_reload) {
                  const auto scratch = acquire_scratch(src);
                  emit_cvtsd2ss_rr(scratch.reg, src);
                  emit_movss_store(scratch.reg, m);
                  if (m.reg == 3)
                    x87_pop();
                }
              }
            }
            continue;
          }

          // Memory arithmetic: D8 (m32) / DC (m64)
          if ((op == 0xd8 || op == 0xdc) && kSseArithOpcode[m.reg] != 0) {
            if (x87_depth == 0)
              return std::unexpected(X87JIT_UNSUPPORTED);
            const bool is64 = (op == 0xdc);
            const bool reverse = (m.reg == 5 || m.reg == 7);
            const uint8_t sse_op = kSseArithOpcode[m.reg];
            const unsigned dst = x87_map[0];
            if (!reverse && is64) {
              emit_sse_sd_mem(sse_op, dst, m);
            } else {
              const auto scratch = acquire_scratch(dst);
              if (is64)
                emit_sse_sd_mem(0x10, scratch.reg, m);
              else
                emit_cvtss2sd_mem(scratch.reg, m);
              if (reverse) {
                emit_sse_sd_rr(sse_op, scratch.reg, dst);
                emit_sse_sd_rr(0x10, dst, scratch.reg);
              } else {
                emit_sse_sd_rr(sse_op, dst, scratch.reg);
              }
            }
            continue;
          }
          return std::unexpected(X87JIT_UNSUPPORTED);
        }

        // Register-form x87 (mod == 3)
        const unsigned idx = m.rm;
        if (op == 0xd9 && m.reg == 0) { // FLD ST(i)
          if (idx >= x87_depth || x87_depth >= 8)
            return std::unexpected(X87JIT_UNSUPPORTED);
          const unsigned src = x87_map[idx];
          const unsigned dst = x87_push();
          emit_sse_sd_rr(0x10, dst, src);
          continue;
        }
        if (op == 0xd9 && m.reg == 1) { // FXCH ST(i)
          if (idx >= x87_depth)
            return std::unexpected(X87JIT_UNSUPPORTED);
          std::swap(x87_map[0], x87_map[idx]);
          continue;
        }
        if (op == 0xd9 && m.reg == 4 && idx == 0) { // FCHS
          if (x87_depth == 0)
            return std::unexpected(X87JIT_UNSUPPORTED);
          uses_signmask = true;
          const unsigned dst = x87_map[0];
          const auto scratch = acquire_scratch(dst);
          emit_sse_sd_ebp(0x10, scratch.reg, kOffSignMask64);
          emit_xorpd_rr(dst, scratch.reg);
          continue;
        }
        if (op == 0xd9 && m.reg == 5 && idx == 6) { // FLDZ
          if (x87_depth >= 8)
            return std::unexpected(X87JIT_UNSUPPORTED);
          const unsigned dst = x87_push();
          emit_xorpd_rr(dst, dst);
          continue;
        }
        if (op == 0xd9 && m.reg == 5 && idx == 0) { // FLD1
          if (x87_depth >= 8)
            return std::unexpected(X87JIT_UNSUPPORTED);
          uses_one64 = true;
          const unsigned dst = x87_push();
          emit_sse_sd_ebp(0x10, dst, kOffOne64);
          continue;
        }
        if (op == 0xdd && m.reg == 3) { // FSTP ST(i)
          if (idx >= x87_depth)
            return std::unexpected(X87JIT_UNSUPPORTED);
          if (idx != 0)
            emit_sse_sd_rr(0x10, x87_map[idx], x87_map[0]);
          x87_pop();
          continue;
        }
        if ((op == 0xd8 || op == 0xdc || op == 0xde) &&
            kSseArithOpcode[m.reg] != 0) {
          if (idx >= x87_depth)
            return std::unexpected(X87JIT_UNSUPPORTED);
          const bool pop = (op == 0xde);
          const bool dst_is_sti = (op == 0xdc || op == 0xde);
          if (pop && idx == 0)
            return std::unexpected(X87JIT_UNSUPPORTED);
          const unsigned dst = x87_map[dst_is_sti ? idx : 0];
          const unsigned src = x87_map[dst_is_sti ? 0 : idx];
          const bool reverse = dst_is_sti ? (m.reg == 4 || m.reg == 6)
                                          : (m.reg == 5 || m.reg == 7);
          const uint8_t sse_op = kSseArithOpcode[m.reg];
          if (!reverse) {
            emit_sse_sd_rr(sse_op, dst, src);
          } else {
            const auto scratch = acquire_scratch(dst);
            emit_sse_sd_rr(0x10, scratch.reg, src);
            emit_sse_sd_rr(sse_op, scratch.reg, dst);
            emit_sse_sd_rr(0x10, dst, scratch.reg);
          }
          if (pop)
            x87_pop();
          continue;
        }
        return std::unexpected(X87JIT_UNSUPPORTED);
      }

      return std::unexpected(X87JIT_UNSUPPORTED);
    }
    return std::unexpected(X87JIT_UNSUPPORTED);
  }
};

} // namespace x87jit

extern "C" enum x87jit_result
x87jit_build_block(x87jit_read_fn reader, void *ctx, uint32_t original_address,
                   uint32_t fast_counter, uint32_t slow_counter, void *output,
                   size_t capacity, size_t *written) {
  if (!written)
    return X87JIT_UNSUPPORTED;
  *written = 0;
  if (!reader || !output || !original_address ||
      (fast_counter != 0) != (slow_counter != 0) ||
      ((fast_counter | slow_counter) & 3u) != 0 ||
      (fast_counter != 0 && fast_counter == slow_counter))
    return X87JIT_UNSUPPORTED;

  // Two-buffer emission: translate the guest body into `body` first so we know
  // the exact bitmask of touched XMM registers and constants, then emit a
  // minimal prologue/epilogue into `out`.
  auto *body = static_cast<x87jit::BlockEmitter *>(
      std::calloc(1, sizeof(x87jit::BlockEmitter)));
  auto *out = static_cast<x87jit::BlockEmitter *>(
      std::calloc(1, sizeof(x87jit::BlockEmitter)));
  if (!body || !out) {
    std::free(body);
    std::free(out);
    return X87JIT_NO_MEMORY;
  }

  const auto ret_imm = body->translate_fn(reader, ctx, original_address, 0);
  bool ok = ret_imm.has_value() && !body->failed && body->x87_depth <= 1;

  if (ok) {
    // Prologue: EBP frame
    out->emit8(0x55); // push ebp
    out->emit8(0x89);
    out->emit8(0xe5); // mov ebp, esp
    out->emit8(0x81);
    out->emit8(0xec);
    out->emit32(static_cast<uint32_t>(x87jit::kJitFrameSize));

    // Save EAX, MXCSR, and capture x87 environment
    out->emit8(0x89);
    out->emit_ebp_mem(0, x87jit::kOffSaveEax);
    out->emit8(0x0f);
    out->emit8(0xae);
    out->emit_ebp_mem(3, x87jit::kOffSaveMxcsr);
    out->emit8(0xd9);
    out->emit_ebp_mem(6, x87jit::kOffSaveEnv);

    // Guard 1: all 6 x87 exceptions masked ((CW & 0x3f) == 0x3f)
    out->emit8(0x0f);
    out->emit8(0xb7);
    out->emit_ebp_mem(0, x87jit::kOffSaveEnv);
    out->emit8(0x83);
    out->emit8(0xe0);
    out->emit8(0x3f);
    out->emit8(0x83);
    out->emit8(0xf8);
    out->emit8(0x3f);
    out->emit_fallback_jcc(5);

    // Guard 2: x87 tag word empty (0xffff)
    out->emit8(0x66);
    out->emit8(0x83);
    out->emit_ebp_mem(7, x87jit::kOffSaveEnv + 8);
    out->emit8(0xff);
    out->emit_fallback_jcc(5);

    // Guard 3: no pending x87 exception summary (SW & 0x80 == 0)
    out->emit8(0xf6);
    out->emit_ebp_mem(0, x87jit::kOffSaveEnv + 4);
    out->emit8(0x80);
    out->emit_fallback_jcc(5);

    // Save ONLY the XMM registers actually touched by the translated body
    for (unsigned r = 0; r < 8; ++r) {
      if ((body->used_xmm_mask & (1u << r)) == 0)
        continue;
      out->emit8(0xf3);
      out->emit8(0x0f);
      out->emit8(0x7f);
      out->emit_ebp_mem(r, x87jit::kOffSaveXmm + static_cast<int32_t>(r * 16));
    }

    // Working MXCSR: rounding mode from x87 CW bits 10..11, all masked (0x1f80)
    out->emit8(0x0f);
    out->emit8(0xb7);
    out->emit_ebp_mem(0, x87jit::kOffSaveEnv);
    out->emit8(0x25);
    out->emit32(0xc00);
    out->emit8(0xc1);
    out->emit8(0xe0);
    out->emit8(3);
    out->emit8(0x0d);
    out->emit32(0x1f80);
    out->emit8(0x89);
    out->emit_ebp_mem(0, x87jit::kOffWorkMxcsr);
    out->emit8(0x0f);
    out->emit8(0xae);
    out->emit_ebp_mem(2, x87jit::kOffWorkMxcsr);

    if (body->uses_signmask) {
      out->emit8(0xc7);
      out->emit_ebp_mem(0, x87jit::kOffSignMask64);
      out->emit32(0);
      out->emit8(0xc7);
      out->emit_ebp_mem(0, x87jit::kOffSignMask64 + 4);
      out->emit32(0x80000000u);
    }
    if (body->uses_one64) {
      out->emit8(0xc7);
      out->emit_ebp_mem(0, x87jit::kOffOne64);
      out->emit32(0);
      out->emit8(0xc7);
      out->emit_ebp_mem(0, x87jit::kOffOne64 + 4);
      out->emit32(0x3ff00000u);
    }

    // Restore original EAX before guest body
    out->emit8(0x8b);
    out->emit_ebp_mem(0, x87jit::kOffSaveEax);

    // Append translated body bytes
    if (out->size + body->size > out->code.size()) {
      out->failed = true;
    } else {
      std::memcpy(out->code.data() + out->size, body->code.data(), body->size);
      out->size += body->size;
    }

    // Epilogue
    if (body->x87_depth == 1) {
      out->emit_sse_sd_ebp(0x11, body->x87_map[0], x87jit::kOffScratch64);
      out->emit8(0xdd);
      out->emit_ebp_mem(0, x87jit::kOffScratch64); // fld qword
    }
    for (unsigned r = 0; r < 8; ++r) {
      if ((body->used_xmm_mask & (1u << r)) == 0)
        continue;
      out->emit8(0xf3);
      out->emit8(0x0f);
      out->emit8(0x6f);
      out->emit_ebp_mem(r, x87jit::kOffSaveXmm + static_cast<int32_t>(r * 16));
    }
    out->emit8(0x0f);
    out->emit8(0xae);
    out->emit_ebp_mem(2, x87jit::kOffSaveMxcsr);
    if (fast_counter)
      out->emit_counter(fast_counter);
    out->emit8(0x89);
    out->emit8(0xec); // mov esp, ebp
    out->emit8(0x5d); // pop ebp
    if (*ret_imm != 0) {
      out->emit8(0xc2);
      out->emit16(*ret_imm);
    } else {
      out->emit8(0xc3);
    }

    // Fallback path
    const size_t slow = out->size;
    out->emit8(0xd9);
    out->emit_ebp_mem(4, x87jit::kOffSaveEnv); // fldenv
    out->emit8(0x0f);
    out->emit8(0xae);
    out->emit_ebp_mem(2, x87jit::kOffSaveMxcsr);
    if (slow_counter)
      out->emit_counter(slow_counter);
    out->emit8(0x8b);
    out->emit_ebp_mem(0, x87jit::kOffSaveEax);
    out->emit8(0x89);
    out->emit8(0xec);
    out->emit8(0x5d);
    out->emit8(0x68);
    out->emit32(original_address);
    out->emit8(0xc3);

    for (unsigned i = 0; i < out->fallback_count; ++i)
      out->patch_rel32(out->fallback_branches[i], slow);
  }

  ok = ok && !out->failed && out->size <= capacity;
  if (ok) {
    std::memcpy(output, out->code.data(), out->size);
    *written = out->size;
  }
  std::free(body);
  std::free(out);
  return ok ? X87JIT_OK : X87JIT_UNSUPPORTED;
}
