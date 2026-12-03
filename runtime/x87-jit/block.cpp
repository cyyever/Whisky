// Standalone C++26 i386 + x87-to-SSE2 translator with internal CFG / bounded
// loop support, recursive straight-line direct-call inlining, store-to-load
// peephole elimination, and C ABI export (x87jit_build_block).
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
namespace {

constexpr unsigned kMaxCallDepth = 4;
constexpr unsigned kMaxInsnsPerFn = 512;
constexpr unsigned kMaxTotalInsns = 2048;
constexpr size_t kMaxFnBytes = 2048;
constexpr unsigned kMaxCfgBranches = 256;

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
//   [ebp - 204 .. ebp - 201] CMP_AH (1 byte: x87 C3/C2/C0 bits for FNSTSW AX)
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
constexpr int32_t kOffCmpAh = -204;

// Compile-time lookup table for 32-bit GPR ALU/MOV/LEA/CMP/TEST opcodes.
constexpr auto kPassthroughGprOpcodes = []() consteval {
  std::array<bool, 256> t{};
  for (uint8_t op : {0x01, 0x03, 0x09, 0x0b, 0x21, 0x23, 0x29, 0x2b, 0x31,
                     0x33, 0x39, 0x3b, 0x85, 0x89, 0x8b, 0x8d}) {
    t[op] = true;
  }
  return t;
}();

// Compile-time lookup table mapping x87 arithmetic group -> SSE2 sd opcode.
constexpr std::array<uint8_t, 8> kSseArithOpcode = {
    0x58, // /0 addsd
    0x59, // /1 mulsd
    0x00, // /2 (fcom)
    0x00, // /3 (fcomp)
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

  // Adjust ESP/EBP-relative accesses to account for the JIT stack frame.
  // `frame_dist` is the byte distance from current ESP up to the bottom of the
  // JIT frame (>= 0).
  // When `has_frame_ptr` is true (call_depth == 0, guest started with
  // `push ebp; mov ebp, esp`), JIT EBP equals guest EBP:
  //   - `[ebp + disp]` with `disp >= 8` accesses caller stack arguments directly.
  //   - `[ebp + disp]` with `disp < 0` accesses locals shifted below JIT frame.
  //   - `[ebp + 0..7]` (saved EBP / return address) is rejected.
  [[nodiscard]] constexpr bool adjust_esp(unsigned call_depth,
                                          int32_t frame_dist,
                                          bool has_frame_ptr = false) noexcept {
    if (mod == 3)
      return true;
    const bool ebp_index = has_sib && (((sib >> 3) & 7u) == 5);
    if (ebp_index)
      return false;
    const bool ebp_base =
        (!has_sib && mod != 0 && rm == 5) ||
        (has_sib && mod != 0 && (sib & 7u) == 5);
    if (ebp_base) {
      if (!has_frame_ptr || call_depth != 0)
        return false;
      if (disp >= 8)
        return true; // Caller stack arg: identical offset in JIT frame.
      if (disp < 0 && disp >= -65536) {
        disp -= kJitFrameSize;
        mod = 2;
        disp_size = 4;
        return true;
      }
      return false;
    }
    const bool uses_esp = has_sib ? ((sib & 7u) == 4) : (rm == 4);
    if (!uses_esp)
      return true;
    if (has_sib && ((sib >> 3) & 7u) != 4)
      return false;
    if (disp < 0)
      return false;
    if (disp < frame_dist)
      return true;
    if (call_depth != 0 || has_frame_ptr)
      return false; // Callee or frame-ptr fn would read/corrupt the JIT frame.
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

[[nodiscard]] constexpr uint32_t read_u32_le(std::span<const uint8_t> bytes,
                                             size_t off) noexcept {
  uint32_t v = 0;
  for (unsigned i = 0; i < 4; ++i)
    v |= static_cast<uint32_t>(bytes[off + i]) << (8u * i);
  return v;
}

struct AbstractState {
  int32_t esp_delta = 0;
  std::array<unsigned, 8> x87_map{};
  uint8_t x87_depth = 0;
  bool valid = false;

  [[nodiscard]] constexpr bool matches(const AbstractState &o) const noexcept {
    if (esp_delta != o.esp_delta || x87_depth != o.x87_depth)
      return false;
    for (unsigned i = 0; i < x87_depth; ++i)
      if (x87_map[i] != o.x87_map[i])
        return false;
    return true;
  }
};

enum class InsnKind : uint8_t {
  Nop,
  Ret,
  CallRel32,
  Jmp,
  Jcc,
  PushReg,
  PopReg,
  MovRegImm32,
  MovMemImm8,
  MovMemImm32,
  Grp81_83,
  ShiftC1,
  GprModRM,
  Gpr0FModRM,
  IncDecReg,
  AluEaxImm32,
  ImulImm,
  TestAhImm8,
  Sahf,
  X87,
};

struct DecodedInsn {
  uint16_t guest_off = 0;
  uint8_t len = 0;
  InsnKind kind = InsnKind::Nop;
  uint8_t op = 0;
  uint8_t cc = 0;
  bool resets_esp = false;
  ModRM m{};
  int32_t imm = 0;
  uint32_t target = 0; // guest offset for Jmp/Jcc, or VA for CallRel32
};

struct BranchFixup {
  size_t patch_pos = 0;
  uint16_t target_guest_off = 0;
  bool to_epilogue = false;
};

class BlockEmitter {
public:
  std::array<uint8_t, X87JIT_MAX_BLOCK_BYTES> code{};
  size_t size = 0;
  std::array<size_t, 16> fallback_branches{};
  unsigned fallback_count = 0;
  unsigned total_insns = 0;
  unsigned x87_insns = 0;
  unsigned loop_edges = 0;
  uint8_t stolen_bytes = 0;
  std::array<unsigned, 8> x87_map{};
  unsigned x87_depth = 0;
  uint8_t used_xmm_mask = 0;
  bool uses_signmask = false;
  bool uses_one64 = false;
  bool uses_cmp_ah = false;
  bool has_frame_ptr = false;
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

  void emit_andnpd_rr(unsigned dst, unsigned src) noexcept {
    used_xmm_mask |= static_cast<uint8_t>((1u << dst) | (1u << src));
    emit8(0x66);
    emit8(0x0f);
    emit8(0x55);
    emit8(0xc0u | ((dst & 7u) << 3) | (src & 7u));
  }

  void emit_ucomisd_rr(unsigned reg_a, unsigned reg_b) noexcept {
    used_xmm_mask |= static_cast<uint8_t>((1u << reg_a) | (1u << reg_b));
    emit8(0x66);
    emit8(0x0f);
    emit8(0x2e);
    emit8(0xc0u | ((reg_a & 7u) << 3) | (reg_b & 7u));
  }

  // Emit UCOMISD reg_a, reg_b and capture {C3, C2, C0} into [ebp + kOffCmpAh]
  // without clobbering EAX or caller EFLAGS.
  void emit_ucomisd_save_ah(unsigned reg_a, unsigned reg_b) noexcept {
    uses_cmp_ah = true;
    emit8(0x89);
    emit_ebp_mem(0, kOffSaveEax);
    emit8(0x9c); // pushfd
    emit_ucomisd_rr(reg_a, reg_b);
    emit8(0x9f); // lahf
    emit8(0x80);
    emit8(0xe4);
    emit8(0x45); // and ah, 0x45
    emit8(0x88);
    emit_ebp_mem(4, kOffCmpAh); // mov [ebp + kOffCmpAh], ah
    emit8(0x9d); // popfd
    emit8(0x8b);
    emit_ebp_mem(0, kOffSaveEax);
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

  static size_t read_fn_bytes(x87jit_read_fn reader, void *ctx,
                              uint32_t fn_addr,
                              std::span<uint8_t> dst) noexcept {
    size_t avail = 0;
    size_t chunk = dst.size();
    while (avail < dst.size() && chunk >= 1) {
      if (reader(ctx, fn_addr + static_cast<uint32_t>(avail),
                 dst.data() + avail, chunk)) {
        avail += chunk;
        chunk = dst.size() - avail;
      } else {
        chunk /= 2;
      }
    }
    return avail;
  }

  // Decode a single instruction at `at` within `bytes`.
  static std::expected<DecodedInsn, x87jit_result>
  decode_one(std::span<const uint8_t> bytes, size_t at,
             uint32_t fn_addr, bool frame_ptr = false) noexcept {
    if (at >= bytes.size())
      return std::unexpected(X87JIT_UNSUPPORTED);
    DecodedInsn ins{};
    ins.guest_off = static_cast<uint16_t>(at);
    size_t pos = at;
    const uint8_t op = bytes[pos++];
    ins.op = op;

    auto parse_ret_at = [&](size_t p, bool resets_esp)
        -> std::expected<DecodedInsn, x87jit_result> {
      if (p >= bytes.size())
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (bytes[p] == 0xc3) {
        ins.kind = InsnKind::Ret;
        ins.imm = 0;
        ins.resets_esp = resets_esp;
        ins.len = static_cast<uint8_t>(p + 1 - at);
        return ins;
      }
      if (bytes[p] == 0xc2 && bytes.size() - p >= 3) {
        ins.kind = InsnKind::Ret;
        ins.imm = static_cast<uint16_t>(bytes[p + 1] |
                                        (uint16_t{bytes[p + 2]} << 8));
        ins.resets_esp = resets_esp;
        ins.len = static_cast<uint8_t>(p + 3 - at);
        return ins;
      }
      return std::unexpected(X87JIT_UNSUPPORTED);
    };

    if (op == 0x90) {
      ins.kind = InsnKind::Nop;
      ins.len = 1;
      return ins;
    }
    if (frame_ptr) {
      // Standard frame-pointer epilogues:
      //   leave; ret [imm16]
      //   mov esp, ebp; pop ebp; ret [imm16]
      //   pop ebp; ret [imm16]
      if (op == 0xc9)
        return parse_ret_at(pos, true);
      if (((op == 0x8b && pos < bytes.size() && bytes[pos] == 0xe5) ||
           (op == 0x89 && pos < bytes.size() && bytes[pos] == 0xec)) &&
          pos + 1 < bytes.size() && bytes[pos + 1] == 0x5d)
        return parse_ret_at(pos + 2, true);
      if (op == 0x5d)
        return parse_ret_at(pos, false);
      if (op == 0xc3 || op == 0xc2)
        return std::unexpected(X87JIT_UNSUPPORTED);
    }
    if (op == 0xc3 || op == 0xc2)
      return parse_ret_at(at, false);
    if (op == 0xe8) {
      if (bytes.size() - pos < 4)
        return std::unexpected(X87JIT_UNSUPPORTED);
      const uint32_t rel = read_u32_le(bytes, pos);
      pos += 4;
      ins.kind = InsnKind::CallRel32;
      ins.target = fn_addr + static_cast<uint32_t>(pos) + rel;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0xeb) {
      if (pos >= bytes.size())
        return std::unexpected(X87JIT_UNSUPPORTED);
      const int32_t rel = static_cast<int8_t>(bytes[pos++]);
      const int32_t tgt = static_cast<int32_t>(pos) + rel;
      if (tgt < 0 || static_cast<size_t>(tgt) >= bytes.size())
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::Jmp;
      ins.target = static_cast<uint32_t>(tgt);
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0xe9) {
      if (bytes.size() - pos < 4)
        return std::unexpected(X87JIT_UNSUPPORTED);
      const int32_t rel = std::bit_cast<int32_t>(read_u32_le(bytes, pos));
      pos += 4;
      const int64_t tgt = static_cast<int64_t>(pos) + rel;
      if (tgt < 0 || static_cast<uint64_t>(tgt) >= bytes.size())
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::Jmp;
      ins.target = static_cast<uint32_t>(tgt);
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op >= 0x70 && op <= 0x7f) {
      if (pos >= bytes.size())
        return std::unexpected(X87JIT_UNSUPPORTED);
      const int32_t rel = static_cast<int8_t>(bytes[pos++]);
      const int32_t tgt = static_cast<int32_t>(pos) + rel;
      if (tgt < 0 || static_cast<size_t>(tgt) >= bytes.size())
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::Jcc;
      ins.cc = op & 0xfu;
      ins.target = static_cast<uint32_t>(tgt);
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0x0f && pos < bytes.size()) {
      const uint8_t op2 = bytes[pos];
      if (op2 >= 0x80 && op2 <= 0x8f) {
        const uint8_t cc = bytes[pos++] & 0xfu;
        if (bytes.size() - pos < 4)
          return std::unexpected(X87JIT_UNSUPPORTED);
        const int32_t rel = std::bit_cast<int32_t>(read_u32_le(bytes, pos));
        pos += 4;
        const int64_t tgt = static_cast<int64_t>(pos) + rel;
        if (tgt < 0 || static_cast<uint64_t>(tgt) >= bytes.size())
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.kind = InsnKind::Jcc;
        ins.cc = cc;
        ins.target = static_cast<uint32_t>(tgt);
        ins.len = static_cast<uint8_t>(pos - at);
        return ins;
      }
      if (op2 == 0xb6 || op2 == 0xb7 || op2 == 0xbe || op2 == 0xbf ||
          op2 == 0xaf || (op2 >= 0x40 && op2 <= 0x4f)) {
        ++pos;
        auto parsed = decode_modrm(bytes.subspan(pos));
        if (!parsed)
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.op = op2;
        ins.m = parsed->m;
        pos += parsed->len;
        if (ins.m.reg == 4 || ins.m.reg == 5)
          return std::unexpected(X87JIT_UNSUPPORTED);
        if (ins.m.mod == 3 && (ins.m.rm == 4 || ins.m.rm == 5) &&
            op2 != 0xb6 && op2 != 0xbe)
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.kind = InsnKind::Gpr0FModRM;
        ins.len = static_cast<uint8_t>(pos - at);
        return ins;
      }
      return std::unexpected(X87JIT_UNSUPPORTED);
    }
    if (op >= 0x40 && op <= 0x4f) {
      const unsigned r = op & 7u;
      if (r == 4 || r == 5)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::IncDecReg;
      ins.len = 1;
      return ins;
    }
    if (op == 0x05 || op == 0x0d || op == 0x25 || op == 0x2d || op == 0x35 ||
        op == 0x3d) {
      if (bytes.size() - pos < 4)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::AluEaxImm32;
      ins.imm = std::bit_cast<int32_t>(read_u32_le(bytes, pos));
      pos += 4;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0x69 || op == 0x6b) {
      auto parsed = decode_modrm(bytes.subspan(pos));
      if (!parsed)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.m = parsed->m;
      pos += parsed->len;
      if (ins.m.reg == 4 || ins.m.reg == 5)
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (ins.m.mod == 3 && (ins.m.rm == 4 || ins.m.rm == 5))
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (op == 0x6b) {
        if (pos >= bytes.size())
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.imm = static_cast<int8_t>(bytes[pos++]);
      } else {
        if (bytes.size() - pos < 4)
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.imm = std::bit_cast<int32_t>(read_u32_le(bytes, pos));
        pos += 4;
      }
      ins.kind = InsnKind::ImulImm;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op >= 0x50 && op <= 0x57) {
      const unsigned r = op - 0x50u;
      if (r == 4 || r == 5)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::PushReg;
      ins.len = 1;
      return ins;
    }
    if (op >= 0x58 && op <= 0x5f) {
      const unsigned r = op - 0x58u;
      if (r == 4 || r == 5)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::PopReg;
      ins.len = 1;
      return ins;
    }
    if (op >= 0xb8 && op <= 0xbf) {
      const unsigned r = op - 0xb8u;
      if (r == 4 || r == 5 || bytes.size() - pos < 4)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::MovRegImm32;
      ins.imm = std::bit_cast<int32_t>(read_u32_le(bytes, pos));
      pos += 4;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0xc6 || op == 0xc7) {
      auto parsed = decode_modrm(bytes.subspan(pos));
      if (!parsed || parsed->m.reg != 0 || parsed->m.mod == 3)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.m = parsed->m;
      pos += parsed->len;
      if (op == 0xc6) {
        if (pos >= bytes.size())
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.kind = InsnKind::MovMemImm8;
        ins.imm = static_cast<int8_t>(bytes[pos++]);
      } else {
        if (bytes.size() - pos < 4)
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.kind = InsnKind::MovMemImm32;
        ins.imm = std::bit_cast<int32_t>(read_u32_le(bytes, pos));
        pos += 4;
      }
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0x83 || op == 0x81) {
      auto parsed = decode_modrm(bytes.subspan(pos));
      if (!parsed)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.m = parsed->m;
      pos += parsed->len;
      // Support add(/0), and(/4), sub(/5), cmp(/7)
      if (ins.m.reg != 0 && ins.m.reg != 4 && ins.m.reg != 5 &&
          ins.m.reg != 7)
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (op == 0x83) {
        if (pos >= bytes.size())
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.imm = static_cast<int8_t>(bytes[pos++]);
      } else {
        if (bytes.size() - pos < 4)
          return std::unexpected(X87JIT_UNSUPPORTED);
        ins.imm = std::bit_cast<int32_t>(read_u32_le(bytes, pos));
        pos += 4;
      }
      if (ins.m.mod == 3 && ins.m.rm == 5)
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (ins.m.mod == 3 && ins.m.rm == 4 && ins.m.reg != 0 && ins.m.reg != 5)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::Grp81_83;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0xc1) {
      auto parsed = decode_modrm(bytes.subspan(pos));
      if (!parsed)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.m = parsed->m;
      pos += parsed->len;
      // shl(/4), shr(/5), sar(/7)
      if ((ins.m.reg != 4 && ins.m.reg != 5 && ins.m.reg != 7) ||
          pos >= bytes.size())
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (ins.m.mod == 3 && (ins.m.rm == 4 || ins.m.rm == 5))
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.imm = bytes[pos++];
      ins.kind = InsnKind::ShiftC1;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (kPassthroughGprOpcodes[op]) {
      auto parsed = decode_modrm(bytes.subspan(pos));
      if (!parsed)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.m = parsed->m;
      pos += parsed->len;
      if (op == 0x8d && ins.m.mod == 3)
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (ins.m.reg == 4 || ins.m.reg == 5)
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (ins.m.mod == 3 && (ins.m.rm == 4 || ins.m.rm == 5))
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::GprModRM;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    if (op == 0x9e) {
      ins.kind = InsnKind::Sahf;
      ins.len = 1;
      return ins;
    }
    if (op == 0xf6) {
      if (bytes.size() - pos < 2 || bytes[pos] != 0xc4)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.kind = InsnKind::TestAhImm8;
      ins.imm = bytes[pos + 1];
      ins.len = 3;
      return ins;
    }
    if (op == 0xd8 || op == 0xd9 || op == 0xda || op == 0xdb || op == 0xdc ||
        op == 0xdd || op == 0xde || op == 0xdf) {
      if (op == 0xda && (pos >= bytes.size() || bytes[pos] != 0xe9))
        return std::unexpected(X87JIT_UNSUPPORTED);
      if (op == 0xdb) {
        if (pos >= bytes.size())
          return std::unexpected(X87JIT_UNSUPPORTED);
        const uint8_t mb = bytes[pos];
        const bool is_fild32 = (mb < 0xc0u) && (((mb >> 3) & 7u) == 0);
        const bool is_fcomi = (mb >= 0xe8u && mb <= 0xf7u);
        if (!is_fild32 && !is_fcomi)
          return std::unexpected(X87JIT_UNSUPPORTED);
      }
      if (op == 0xdf && (pos >= bytes.size() ||
                         (bytes[pos] != 0xe0 &&
                          (bytes[pos] < 0xe8 || bytes[pos] > 0xf7))))
        return std::unexpected(X87JIT_UNSUPPORTED);
      auto parsed = decode_modrm(bytes.subspan(pos));
      if (!parsed)
        return std::unexpected(X87JIT_UNSUPPORTED);
      ins.m = parsed->m;
      pos += parsed->len;
      ins.kind = InsnKind::X87;
      ins.len = static_cast<uint8_t>(pos - at);
      return ins;
    }
    return std::unexpected(X87JIT_UNSUPPORTED);
  }

  // Emit LEA ESP, [ESP + delta] without modifying EFLAGS (preserves flags
  // across inlined CALL/RET boundaries).
  void emit_lea_esp(int32_t delta) noexcept {
    emit8(0x8d);
    if (delta >= -128 && delta <= 127) {
      emit8(0x64);
      emit8(0x24);
      emit8(static_cast<uint8_t>(static_cast<int8_t>(delta)));
    } else {
      emit8(0xa4);
      emit8(0x24);
      emit32(static_cast<uint32_t>(delta));
    }
  }

  static bool update_esp_delta(int32_t &esp_delta, int64_t change) noexcept {
    const int64_t next = static_cast<int64_t>(esp_delta) + change;
    if (next > 0 || next < -65536)
      return false;
    esp_delta = static_cast<int32_t>(next);
    return true;
  }

  // Emit one x87 instruction using current x87_map/x87_depth. Returns false if
  // unsupported or stack underflow/overflow.
  bool emit_x87(const DecodedInsn &ins, unsigned call_depth, int32_t frame_dist,
                const DecodedInsn *next_ins, bool next_is_branch_target,
                bool &consumed_next) noexcept {
    ++x87_insns;
    consumed_next = false;
    const uint8_t op = ins.op;
    ModRM m = ins.m;

    if (m.mod < 3) {
      if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr))
        return false;
      if ((op == 0xd9 || op == 0xdd) &&
          (m.reg == 0 || m.reg == 2 || m.reg == 3)) {
        const bool is64 = (op == 0xdd);
        if (m.reg == 0) {
          if (x87_depth >= 8)
            return false;
          const unsigned dst = x87_push();
          if (is64)
            emit_sse_sd_mem(0x10, dst, m);
          else
            emit_cvtss2sd_mem(dst, m);
        } else {
          if (x87_depth == 0)
            return false;
          const unsigned src = x87_map[0];
          if (is64) {
            emit_sse_sd_mem(0x11, src, m);
            if (m.reg == 3)
              x87_pop();
          } else {
            // Store-to-load peephole: FSTP m32 immediately followed by FLD m32
            // of the same memory operand (when next instruction is not a branch
            // target). Keeps exact binary32 rounding + store, forwards in reg,
            // and runs x87_pop()/x87_push() to stay 100% synchronized with Pass 1.
            if (m.reg == 3 && next_ins && !next_is_branch_target &&
                next_ins->kind == InsnKind::X87 && next_ins->op == 0xd9 &&
                next_ins->m.mod < 3 && next_ins->m.reg == 0) {
              ModRM nm = next_ins->m;
              if (nm.adjust_esp(call_depth, frame_dist, has_frame_ptr) &&
                  nm.same_mem(m)) {
                const auto scratch = acquire_scratch(src);
                emit_cvtsd2ss_rr(scratch.reg, src);
                emit_movss_store(scratch.reg, m);
                x87_pop();
                const unsigned dst = x87_push();
                emit_cvtss2sd_rr(dst, scratch.reg);
                consumed_next = true;
                return true;
              }
            }
            const auto scratch = acquire_scratch(src);
            emit_cvtsd2ss_rr(scratch.reg, src);
            emit_movss_store(scratch.reg, m);
            if (m.reg == 3)
              x87_pop();
          }
        }
        return true;
      }
      if (op == 0xdb && m.reg == 0) { // FILD m32
        if (x87_depth >= 8)
          return false;
        const unsigned dst = x87_push();
        emit_sse_sd_mem(0x2a, dst, m); // cvtsi2sd dst, dword ptr [m]
        return true;
      }
      if ((op == 0xd8 || op == 0xdc) && (m.reg == 2 || m.reg == 3)) {
        // FCOM / FCOMP m32 / m64
        if (x87_depth == 0)
          return false;
        const bool is64 = (op == 0xdc);
        const unsigned src = x87_map[0];
        const auto scratch = acquire_scratch(src);
        if (is64)
          emit_sse_sd_mem(0x10, scratch.reg, m);
        else
          emit_cvtss2sd_mem(scratch.reg, m);
        emit_ucomisd_save_ah(src, scratch.reg);
        if (m.reg == 3)
          x87_pop();
        return true;
      }
      if ((op == 0xd8 || op == 0xdc) && kSseArithOpcode[m.reg] != 0) {
        if (x87_depth == 0)
          return false;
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
        return true;
      }
      return false;
    }

    // Register-form x87
    const unsigned idx = m.rm;
    if (op == 0xd9 && m.reg == 0) { // FLD ST(i)
      if (idx >= x87_depth || x87_depth >= 8)
        return false;
      const unsigned src = x87_map[idx];
      const unsigned dst = x87_push();
      emit_sse_sd_rr(0x10, dst, src);
      return true;
    }
    if (op == 0xd9 && m.reg == 1) { // FXCH ST(i)
      if (idx >= x87_depth)
        return false;
      std::swap(x87_map[0], x87_map[idx]);
      return true;
    }
    if (op == 0xd9 && m.reg == 4 && idx == 0) { // FCHS
      if (x87_depth == 0)
        return false;
      uses_signmask = true;
      const unsigned dst = x87_map[0];
      const auto scratch = acquire_scratch(dst);
      emit_sse_sd_ebp(0x10, scratch.reg, kOffSignMask64);
      emit_xorpd_rr(dst, scratch.reg);
      return true;
    }
    if (op == 0xd9 && m.reg == 4 && idx == 1) { // FABS
      if (x87_depth == 0)
        return false;
      uses_signmask = true;
      const unsigned dst = x87_map[0];
      const auto scratch = acquire_scratch(dst);
      emit_sse_sd_ebp(0x10, scratch.reg, kOffSignMask64);
      emit_andnpd_rr(scratch.reg, dst);
      emit_sse_sd_rr(0x10, dst, scratch.reg);
      return true;
    }
    if (op == 0xd9 && m.reg == 7 && idx == 2) { // FSQRT (d9 fa)
      if (x87_depth == 0)
        return false;
      const unsigned dst = x87_map[0];
      emit_sse_sd_rr(0x51, dst, dst);
      return true;
    }
    if ((op == 0xd8 && (m.reg == 2 || m.reg == 3)) ||
        (op == 0xdd && (m.reg == 4 || m.reg == 5))) {
      // FCOM / FCOMP / FUCOM / FUCOMP ST(i)
      if (idx >= x87_depth)
        return false;
      emit_ucomisd_save_ah(x87_map[0], x87_map[idx]);
      if ((op == 0xd8 && m.reg == 3) || (op == 0xdd && m.reg == 5))
        x87_pop();
      return true;
    }
    if ((op == 0xde && m.reg == 3 && idx == 1) ||
        (op == 0xda && m.reg == 5 && idx == 1)) {
      // FCOMPP (de d9) / FUCOMPP (da e9)
      if (x87_depth < 2)
        return false;
      emit_ucomisd_save_ah(x87_map[0], x87_map[1]);
      x87_pop();
      x87_pop();
      return true;
    }
    if (op == 0xdf && m.reg == 4 && idx == 0) { // FNSTSW AX (df e0)
      uses_cmp_ah = true;
      emit8(0xb0);
      emit8(0x00); // mov al, 0
      emit8(0x8a);
      emit_ebp_mem(4, kOffCmpAh); // mov ah, [ebp + kOffCmpAh]
      return true;
    }
    if ((op == 0xdb || op == 0xdf) && (m.reg == 5 || m.reg == 6)) {
      // FUCOMI / FCOMI / FUCOMIP / FCOMIP ST(i)
      if (idx >= x87_depth)
        return false;
      emit_ucomisd_rr(x87_map[0], x87_map[idx]);
      if (op == 0xdf)
        x87_pop();
      return true;
    }
    if (op == 0xd9 && m.reg == 5 && idx == 6) { // FLDZ
      if (x87_depth >= 8)
        return false;
      const unsigned dst = x87_push();
      emit_xorpd_rr(dst, dst);
      return true;
    }
    if (op == 0xd9 && m.reg == 5 && idx == 0) { // FLD1
      if (x87_depth >= 8)
        return false;
      uses_one64 = true;
      const unsigned dst = x87_push();
      emit_sse_sd_ebp(0x10, dst, kOffOne64);
      return true;
    }
    if (op == 0xdd && m.reg == 3) { // FSTP ST(i)
      if (idx >= x87_depth)
        return false;
      if (idx != 0)
        emit_sse_sd_rr(0x10, x87_map[idx], x87_map[0]);
      x87_pop();
      return true;
    }
    if ((op == 0xd8 || op == 0xdc || op == 0xde) &&
        kSseArithOpcode[m.reg] != 0) {
      if (idx >= x87_depth)
        return false;
      const bool pop = (op == 0xde);
      const bool dst_is_sti = (op == 0xdc || op == 0xde);
      if (pop && idx == 0)
        return false;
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
      return true;
    }
    return false;
  }

  // Straight-line callee inlining (call_depth >= 1).
  // `parent_frame_dist` is the distance from callee-entry ESP up to the JIT
  // frame bottom (so callee cannot read/corrupt the JIT frame).
  std::expected<uint16_t, x87jit_result>
  inline_straight_callee(x87jit_read_fn reader, void *ctx, uint32_t fn_addr,
                         unsigned call_depth,
                         int32_t parent_frame_dist) noexcept {
    if (call_depth > kMaxCallDepth || parent_frame_dist < 0)
      return std::unexpected(X87JIT_UNSUPPORTED);
    auto *buf = static_cast<uint8_t *>(std::malloc(kMaxFnBytes));
    if (!buf)
      return std::unexpected(X87JIT_NO_MEMORY);
    const size_t avail =
        read_fn_bytes(reader, ctx, fn_addr, std::span<uint8_t>{buf, kMaxFnBytes});
    if (avail == 0) {
      std::free(buf);
      return std::unexpected(X87JIT_UNSUPPORTED);
    }
    const std::span<const uint8_t> bytes{buf, avail};

    int32_t esp_delta = 0;
    unsigned fn_insns = 0;
    for (size_t at = 0; at < bytes.size();) {
      if (failed || ++fn_insns > kMaxInsnsPerFn ||
          ++total_insns > kMaxTotalInsns) {
        std::free(buf);
        return std::unexpected(X87JIT_UNSUPPORTED);
      }
      auto d = decode_one(bytes, at, fn_addr);
      if (!d) {
        std::free(buf);
        return std::unexpected(d.error());
      }
      at += d->len;

      const int32_t cur_frame_dist = parent_frame_dist - esp_delta;

      if (d->kind == InsnKind::Ret) {
        std::free(buf);
        if (esp_delta != 0)
          return std::unexpected(X87JIT_UNSUPPORTED);
        return static_cast<uint16_t>(d->imm);
      }
      if (d->kind == InsnKind::Jmp || d->kind == InsnKind::Jcc) {
        std::free(buf);
        return std::unexpected(X87JIT_UNSUPPORTED);
      }

      if (d->kind == InsnKind::CallRel32) {
        emit_lea_esp(-4);
        auto cret = inline_straight_callee(reader, ctx, d->target,
                                           call_depth + 1, cur_frame_dist + 4);
        if (!cret) {
          std::free(buf);
          return cret;
        }
        emit_lea_esp(static_cast<int32_t>(4u + *cret));
        if (!update_esp_delta(esp_delta, static_cast<int64_t>(*cret))) {
          std::free(buf);
          return std::unexpected(X87JIT_UNSUPPORTED);
        }
        continue;
      }

      if (d->kind == InsnKind::X87) {
        DecodedInsn next_ins{};
        bool has_next = false;
        if (at < bytes.size()) {
          if (auto nd = decode_one(bytes, at, fn_addr); nd) {
            next_ins = *nd;
            has_next = true;
          }
        }
        bool consumed_next = false;
        if (!emit_x87(*d, call_depth, cur_frame_dist,
                      has_next ? &next_ins : nullptr, false, consumed_next)) {
          std::free(buf);
          return std::unexpected(X87JIT_UNSUPPORTED);
        }
        if (consumed_next)
          at += next_ins.len;
        continue;
      }

      if (!emit_non_x87(*d, call_depth, cur_frame_dist, esp_delta)) {
        std::free(buf);
        return std::unexpected(X87JIT_UNSUPPORTED);
      }
    }
    std::free(buf);
    return std::unexpected(X87JIT_UNSUPPORTED);
  }

  // Emit a non-branch, non-call, non-x87 integer instruction.
  bool emit_non_x87(const DecodedInsn &ins, unsigned call_depth,
                    int32_t frame_dist, int32_t &esp_delta) noexcept {
    ModRM m = ins.m;
    switch (ins.kind) {
    case InsnKind::Nop:
      return true;
    case InsnKind::PushReg:
      if (!update_esp_delta(esp_delta, -4))
        return false;
      emit8(ins.op);
      return true;
    case InsnKind::PopReg:
      if (!update_esp_delta(esp_delta, 4))
        return false;
      emit8(ins.op);
      return true;
    case InsnKind::MovRegImm32:
      emit8(ins.op);
      emit32(static_cast<uint32_t>(ins.imm));
      return true;
    case InsnKind::MovMemImm8:
      if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr))
        return false;
      emit8(ins.op);
      emit_modrm(m.reg, m);
      emit8(static_cast<uint8_t>(static_cast<int8_t>(ins.imm)));
      return true;
    case InsnKind::MovMemImm32:
      if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr))
        return false;
      emit8(ins.op);
      emit_modrm(m.reg, m);
      emit32(static_cast<uint32_t>(ins.imm));
      return true;
    case InsnKind::Grp81_83:
      if (m.mod == 3 && m.rm == 4) {
        const int64_t change = (m.reg == 0)
                                   ? static_cast<int64_t>(ins.imm)
                                   : -static_cast<int64_t>(ins.imm);
        if (!update_esp_delta(esp_delta, change))
          return false;
      } else if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr)) {
        return false;
      }
      emit8(ins.op);
      emit_modrm(m.reg, m);
      if (ins.op == 0x83)
        emit8(static_cast<uint8_t>(static_cast<int8_t>(ins.imm)));
      else
        emit32(static_cast<uint32_t>(ins.imm));
      return true;
    case InsnKind::ShiftC1:
      if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr))
        return false;
      emit8(ins.op);
      emit_modrm(m.reg, m);
      emit8(static_cast<uint8_t>(ins.imm));
      return true;
    case InsnKind::GprModRM:
      if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr))
        return false;
      emit8(ins.op);
      emit_modrm(m.reg, m);
      return true;
    case InsnKind::Gpr0FModRM:
      if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr))
        return false;
      emit8(0x0f);
      emit8(ins.op);
      emit_modrm(m.reg, m);
      return true;
    case InsnKind::IncDecReg:
      emit8(ins.op);
      return true;
    case InsnKind::AluEaxImm32:
      emit8(ins.op);
      emit32(static_cast<uint32_t>(ins.imm));
      return true;
    case InsnKind::ImulImm:
      if (!m.adjust_esp(call_depth, frame_dist, has_frame_ptr))
        return false;
      emit8(ins.op);
      emit_modrm(m.reg, m);
      if (ins.op == 0x6b)
        emit8(static_cast<uint8_t>(static_cast<int8_t>(ins.imm)));
      else
        emit32(static_cast<uint32_t>(ins.imm));
      return true;
    case InsnKind::TestAhImm8:
      emit8(0xf6);
      emit8(0xc4);
      emit8(static_cast<uint8_t>(ins.imm));
      return true;
    case InsnKind::Sahf:
      emit8(0x9e);
      return true;
    default:
      return false;
    }
  }

  // Advance abstract state across one decoded instruction (used in CFG Pass 1).
  static bool step_abstract_x87(const DecodedInsn &ins,
                                AbstractState &st) noexcept {
    const uint8_t op = ins.op;
    const ModRM &m = ins.m;
    auto push_slot = [&]() -> bool {
      if (st.x87_depth >= 8)
        return false;
      unsigned used = 0;
      for (unsigned i = 0; i < st.x87_depth; ++i)
        used |= 1u << st.x87_map[i];
      unsigned reg = 0;
      while (reg < 8 && (used & (1u << reg)))
        ++reg;
      for (unsigned i = st.x87_depth; i > 0; --i)
        st.x87_map[i] = st.x87_map[i - 1];
      st.x87_map[0] = reg;
      ++st.x87_depth;
      return true;
    };
    auto pop_slot = [&]() -> bool {
      if (st.x87_depth == 0)
        return false;
      --st.x87_depth;
      for (unsigned i = 0; i < st.x87_depth; ++i)
        st.x87_map[i] = st.x87_map[i + 1];
      return true;
    };

    if (m.mod < 3) {
      if ((op == 0xd9 || op == 0xdd) &&
          (m.reg == 0 || m.reg == 2 || m.reg == 3)) {
        if (m.reg == 0)
          return push_slot();
        if (st.x87_depth == 0)
          return false;
        return m.reg == 3 ? pop_slot() : true;
      }
      if (op == 0xdb && m.reg == 0)
        return push_slot();
      if ((op == 0xd8 || op == 0xdc) && (m.reg == 2 || m.reg == 3)) {
        if (st.x87_depth == 0)
          return false;
        return m.reg == 3 ? pop_slot() : true;
      }
      if ((op == 0xd8 || op == 0xdc) && kSseArithOpcode[m.reg] != 0)
        return st.x87_depth > 0;
      return false;
    }

    const unsigned idx = m.rm;
    if (op == 0xd9 && m.reg == 0)
      return idx < st.x87_depth && push_slot();
    if (op == 0xd9 && m.reg == 1) {
      if (idx >= st.x87_depth)
        return false;
      std::swap(st.x87_map[0], st.x87_map[idx]);
      return true;
    }
    if (op == 0xd9 && m.reg == 4 && (idx == 0 || idx == 1))
      return st.x87_depth > 0;
    if (op == 0xd9 && m.reg == 7 && idx == 2)
      return st.x87_depth > 0;
    if ((op == 0xd8 && (m.reg == 2 || m.reg == 3)) ||
        (op == 0xdd && (m.reg == 4 || m.reg == 5))) {
      if (idx >= st.x87_depth)
        return false;
      return ((op == 0xd8 && m.reg == 3) || (op == 0xdd && m.reg == 5))
                 ? pop_slot()
                 : true;
    }
    if ((op == 0xde && m.reg == 3 && idx == 1) ||
        (op == 0xda && m.reg == 5 && idx == 1))
      return st.x87_depth >= 2 && pop_slot() && pop_slot();
    if (op == 0xdf && m.reg == 4 && idx == 0)
      return true;
    if ((op == 0xdb || op == 0xdf) && (m.reg == 5 || m.reg == 6)) {
      if (idx >= st.x87_depth)
        return false;
      return op == 0xdf ? pop_slot() : true;
    }
    if (op == 0xd9 && m.reg == 5 && (idx == 0 || idx == 6))
      return push_slot();
    if (op == 0xdd && m.reg == 3)
      return idx < st.x87_depth && pop_slot();
    if ((op == 0xd8 || op == 0xdc || op == 0xde) &&
        kSseArithOpcode[m.reg] != 0) {
      if (idx >= st.x87_depth)
        return false;
      if (op == 0xde)
        return idx != 0 && pop_slot();
      return true;
    }
    return false;
  }

  // Top-level CFG-aware translator (call_depth == 0): supports internal
  // branches & bounded loops with static x87-stack/ESP-delta verification plus
  // recursive straight-line direct-call inlining.
  std::expected<uint16_t, x87jit_result>
  translate_top_cfg(x87jit_read_fn reader, void *ctx,
                    uint32_t fn_addr) noexcept {
    std::array<uint8_t, kMaxFnBytes> buf{};
    const size_t avail = read_fn_bytes(reader, ctx, fn_addr, buf);
    if (avail == 0)
      return std::unexpected(X87JIT_UNSUPPORTED);
    const std::span<const uint8_t> bytes{buf.data(), avail};

    // Detect standard `push ebp; mov ebp, esp` frame-pointer prologue.
    uint16_t entry_off = 0;
    if (avail >= 3 && bytes[0] == 0x55 &&
        ((bytes[1] == 0x8b && bytes[2] == 0xec) ||
         (bytes[1] == 0x89 && bytes[2] == 0xe5))) {
      has_frame_ptr = true;
      entry_off = 3;
    }

    // Pass 1: Worklist CFG discovery + abstract state verification.
    struct CfgWork {
      std::array<int16_t, kMaxFnBytes> off_to_idx{};
      std::array<bool, kMaxFnBytes> is_target{};
      std::array<DecodedInsn, kMaxInsnsPerFn> insns{};
      std::array<AbstractState, kMaxInsnsPerFn> in_state{};
      std::array<uint16_t, kMaxInsnsPerFn> queue{};
      std::array<size_t, kMaxInsnsPerFn> emit_pos{};
      std::array<BranchFixup, kMaxCfgBranches> fixups{};
      unsigned insn_count = 0;
      unsigned fixup_count = 0;
    };
    auto *cfg = static_cast<CfgWork *>(std::calloc(1, sizeof(CfgWork)));
    if (!cfg)
      return std::unexpected(X87JIT_NO_MEMORY);
    cfg->off_to_idx.fill(-1);

    unsigned qhead = 0, qtail = 0;
    auto enqueue = [&](uint16_t off, const AbstractState &st,
                       bool mark_target) -> bool {
      if (off < entry_off || off >= avail)
        return false;
      if (mark_target)
        cfg->is_target[off] = true;
      int16_t idx = cfg->off_to_idx[off];
      if (idx < 0) {
        if (cfg->insn_count >= kMaxInsnsPerFn)
          return false;
        auto d = decode_one(bytes, off, fn_addr, has_frame_ptr);
        if (!d)
          return false;
        idx = static_cast<int16_t>(cfg->insn_count++);
        cfg->off_to_idx[off] = idx;
        cfg->insns[static_cast<unsigned>(idx)] = *d;
        cfg->in_state[static_cast<unsigned>(idx)] = st;
        cfg->in_state[static_cast<unsigned>(idx)].valid = true;
        cfg->queue[qtail++] = static_cast<uint16_t>(idx);
        return true;
      }
      return cfg->in_state[static_cast<unsigned>(idx)].matches(st);
    };

    AbstractState entry_st{};
    entry_st.valid = true;
    if (!enqueue(entry_off, entry_st, false)) {
      std::free(cfg);
      return std::unexpected(X87JIT_UNSUPPORTED);
    }

    bool has_ret = false;
    uint16_t ret_imm = 0;
    uint8_t ret_depth = 0;
    unsigned ret_reg0 = 0;
    bool cfg_ok = true;

    while (qhead < qtail && cfg_ok) {
      const unsigned idx = cfg->queue[qhead++];
      const DecodedInsn &ins = cfg->insns[idx];
      AbstractState st = cfg->in_state[idx];

      switch (ins.kind) {
      case InsnKind::Ret: {
        const auto imm = static_cast<uint16_t>(ins.imm);
        const bool bad_ret =
            (!ins.resets_esp && st.esp_delta != 0) || st.x87_depth > 1 ||
            (has_ret && (ret_imm != imm || ret_depth != st.x87_depth ||
                         (ret_depth == 1 && ret_reg0 != st.x87_map[0])));
        if (bad_ret) {
          cfg_ok = false;
        } else if (!has_ret) {
          has_ret = true;
          ret_imm = imm;
          ret_depth = st.x87_depth;
          ret_reg0 = st.x87_depth ? st.x87_map[0] : 0;
        }
        break;
      }
      case InsnKind::Jmp:
        if (ins.target <= ins.guest_off)
          ++loop_edges;
        cfg_ok = enqueue(static_cast<uint16_t>(ins.target), st, true);
        break;
      case InsnKind::Jcc:
        if (ins.target <= ins.guest_off)
          ++loop_edges;
        cfg_ok = enqueue(static_cast<uint16_t>(ins.target), st, true) &&
                 enqueue(static_cast<uint16_t>(ins.guest_off + ins.len), st,
                         false);
        break;
      case InsnKind::CallRel32: {
        // Heap-allocate probe to avoid placing a 65 KB BlockEmitter on the stack.
        auto *probe = static_cast<BlockEmitter *>(
            std::calloc(1, sizeof(BlockEmitter)));
        if (!probe) {
          cfg_ok = false;
          break;
        }
        probe->x87_map = st.x87_map;
        probe->x87_depth = st.x87_depth;
        auto cret = probe->inline_straight_callee(reader, ctx, ins.target, 1,
                                                  -st.esp_delta + 4);
        if (!cret) {
          cfg_ok = false;
        } else {
          st.x87_map = probe->x87_map;
          st.x87_depth = static_cast<uint8_t>(probe->x87_depth);
          if (!update_esp_delta(st.esp_delta, static_cast<int64_t>(*cret)))
            cfg_ok = false;
          else
            cfg_ok = enqueue(static_cast<uint16_t>(ins.guest_off + ins.len), st,
                             false);
        }
        std::free(probe);
        break;
      }
      case InsnKind::PushReg:
        if (!update_esp_delta(st.esp_delta, -4))
          cfg_ok = false;
        else
          cfg_ok = enqueue(static_cast<uint16_t>(ins.guest_off + ins.len), st,
                           false);
        break;
      case InsnKind::PopReg:
        if (!update_esp_delta(st.esp_delta, 4))
          cfg_ok = false;
        else
          cfg_ok = enqueue(static_cast<uint16_t>(ins.guest_off + ins.len), st,
                           false);
        break;
      case InsnKind::Grp81_83:
        if (ins.m.mod == 3 && ins.m.rm == 4) {
          const int64_t change = (ins.m.reg == 0)
                                     ? static_cast<int64_t>(ins.imm)
                                     : -static_cast<int64_t>(ins.imm);
          if (!update_esp_delta(st.esp_delta, change)) {
            cfg_ok = false;
            break;
          }
        }
        cfg_ok =
            enqueue(static_cast<uint16_t>(ins.guest_off + ins.len), st, false);
        break;
      case InsnKind::X87:
        if (!step_abstract_x87(ins, st))
          cfg_ok = false;
        else
          cfg_ok = enqueue(static_cast<uint16_t>(ins.guest_off + ins.len), st,
                           false);
        break;
      default:
        cfg_ok =
            enqueue(static_cast<uint16_t>(ins.guest_off + ins.len), st, false);
        break;
      }
    }

    if (!cfg_ok || !has_ret) {
      std::free(cfg);
      return std::unexpected(X87JIT_UNSUPPORTED);
    }

    // Build ordered list of reachable guest instructions by guest_off.
    std::array<uint16_t, kMaxInsnsPerFn> order{};
    unsigned order_count = 0;
    for (size_t off = 0; off < avail; ++off) {
      if (cfg->off_to_idx[off] >= 0)
        order[order_count++] = static_cast<uint16_t>(cfg->off_to_idx[off]);
    }

    // Verify no overlapping instructions in the decoded set.
    for (unsigned k = 0; k + 1 < order_count; ++k) {
      const DecodedInsn &a = cfg->insns[order[k]];
      const DecodedInsn &b = cfg->insns[order[k + 1]];
      if (a.guest_off + a.len > b.guest_off) {
        std::free(cfg);
        return std::unexpected(X87JIT_UNSUPPORTED);
      }
    }

    // Compute clean >=5-byte entry prefix suitable for E9 rel32 trampoline
    // patching (no relative branches/calls, no internal branch targets inside
    // the stolen prefix, and total prefix <= 16 bytes).
    {
      unsigned prefix = entry_off;
      bool prefix_ok = true;
      for (unsigned k = 0; k < order_count && prefix < 5; ++k) {
        const DecodedInsn &ins = cfg->insns[order[k]];
        if (ins.guest_off != prefix || cfg->is_target[ins.guest_off] ||
            ins.kind == InsnKind::Jmp || ins.kind == InsnKind::Jcc ||
            ins.kind == InsnKind::CallRel32 || ins.kind == InsnKind::Ret) {
          prefix_ok = false;
          break;
        }
        prefix += ins.len;
      }
      if (prefix_ok && prefix >= 5 && prefix <= 16) {
        for (unsigned b = 0; b < prefix; ++b)
          if (cfg->is_target[b])
            prefix_ok = false;
        if (prefix_ok)
          stolen_bytes = static_cast<uint8_t>(prefix);
      }
    }

    // Pass 2: Emit native code in guest-offset order.
    bool skip_next = false;
    for (unsigned k = 0; k < order_count; ++k) {
      const unsigned idx = order[k];
      cfg->emit_pos[idx] = size;
      if (skip_next) {
        skip_next = false;
        continue;
      }
      const DecodedInsn &ins = cfg->insns[idx];
      const AbstractState &st = cfg->in_state[idx];
      x87_map = st.x87_map;
      x87_depth = st.x87_depth;
      int32_t esp_delta = st.esp_delta;

      if (++total_insns > kMaxTotalInsns || failed) {
        std::free(cfg);
        return std::unexpected(X87JIT_UNSUPPORTED);
      }

      switch (ins.kind) {
      case InsnKind::Ret:
        if (k + 1 < order_count) {
          if (cfg->fixup_count >= kMaxCfgBranches) {
            std::free(cfg);
            return std::unexpected(X87JIT_UNSUPPORTED);
          }
          emit8(0xe9);
          cfg->fixups[cfg->fixup_count++] =
              BranchFixup{size, 0, true};
          emit32(0);
        }
        break;
      case InsnKind::Jmp:
        if (cfg->fixup_count >= kMaxCfgBranches) {
          std::free(cfg);
          return std::unexpected(X87JIT_UNSUPPORTED);
        }
        emit8(0xe9);
        cfg->fixups[cfg->fixup_count++] =
            BranchFixup{size, static_cast<uint16_t>(ins.target), false};
        emit32(0);
        break;
      case InsnKind::Jcc:
        if (cfg->fixup_count >= kMaxCfgBranches) {
          std::free(cfg);
          return std::unexpected(X87JIT_UNSUPPORTED);
        }
        emit8(0x0f);
        emit8(0x80u | (ins.cc & 0xfu));
        cfg->fixups[cfg->fixup_count++] =
            BranchFixup{size, static_cast<uint16_t>(ins.target), false};
        emit32(0);
        break;
      case InsnKind::CallRel32: {
        emit_lea_esp(-4);
        auto cret = inline_straight_callee(reader, ctx, ins.target, 1,
                                           -esp_delta + 4);
        if (!cret) {
          std::free(cfg);
          return std::unexpected(cret.error());
        }
        emit_lea_esp(static_cast<int32_t>(4u + *cret));
        break;
      }
      case InsnKind::X87: {
        const DecodedInsn *next_ptr = nullptr;
        bool next_is_target = false;
        if (k + 1 < order_count) {
          const DecodedInsn &nxt = cfg->insns[order[k + 1]];
          if (nxt.guest_off == ins.guest_off + ins.len) {
            next_ptr = &nxt;
            next_is_target = cfg->is_target[nxt.guest_off];
          }
        }
        bool consumed_next = false;
        if (!emit_x87(ins, 0, -esp_delta, next_ptr, next_is_target,
                      consumed_next)) {
          std::free(cfg);
          return std::unexpected(X87JIT_UNSUPPORTED);
        }
        if (consumed_next)
          skip_next = true;
        break;
      }
      default:
        if (!emit_non_x87(ins, 0, -esp_delta, esp_delta)) {
          std::free(cfg);
          return std::unexpected(X87JIT_UNSUPPORTED);
        }
        break;
      }

      // If this instruction falls through to a non-adjacent next decoded
      // instruction (e.g. dead bytes in between), jump explicitly.
      if (ins.kind != InsnKind::Ret && ins.kind != InsnKind::Jmp &&
          !skip_next) {
        const uint16_t fall_off = static_cast<uint16_t>(ins.guest_off + ins.len);
        if (k + 1 >= order_count || cfg->insns[order[k + 1]].guest_off != fall_off) {
          if (cfg->fixup_count >= kMaxCfgBranches) {
            std::free(cfg);
            return std::unexpected(X87JIT_UNSUPPORTED);
          }
          emit8(0xe9);
          cfg->fixups[cfg->fixup_count++] = BranchFixup{size, fall_off, false};
          emit32(0);
        }
      }
    }

    const size_t epilogue_pos = size;
    for (unsigned i = 0; i < cfg->fixup_count; ++i) {
      const BranchFixup &fx = cfg->fixups[i];
      if (fx.to_epilogue) {
        patch_rel32(fx.patch_pos, epilogue_pos);
      } else {
        const int16_t tidx = cfg->off_to_idx[fx.target_guest_off];
        if (tidx < 0) {
          std::free(cfg);
          return std::unexpected(X87JIT_UNSUPPORTED);
        }
        patch_rel32(fx.patch_pos, cfg->emit_pos[static_cast<unsigned>(tidx)]);
      }
    }

    x87_depth = ret_depth;
    x87_map[0] = ret_reg0;
    std::free(cfg);
    return ret_imm;
  }
};

} // namespace
} // namespace x87jit

extern "C" enum x87jit_result
x87jit_build_block_ex(x87jit_read_fn reader, void *ctx,
                      uint32_t original_address, uint32_t fallback_address,
                      uint32_t fast_counter, uint32_t slow_counter,
                      void *output, size_t capacity,
                      struct x87jit_block_info *info) {
  if (info)
    std::memset(info, 0, sizeof(*info));
  if (!reader || !original_address ||
      (fast_counter != 0) != (slow_counter != 0) ||
      ((fast_counter | slow_counter) & 3u) != 0 ||
      (fast_counter != 0 && fast_counter == slow_counter))
    return X87JIT_UNSUPPORTED;
  const uint32_t slow_target =
      fallback_address ? fallback_address : original_address;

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

  const auto ret_imm = body->translate_top_cfg(reader, ctx, original_address);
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
    if (body->uses_cmp_ah) {
      out->emit8(0xc6);
      out->emit_ebp_mem(0, x87jit::kOffCmpAh);
      out->emit8(0x00);
    }

    // Restore original EAX before guest body
    out->emit8(0x8b);
    out->emit_ebp_mem(0, x87jit::kOffSaveEax);

    // Append translated body bytes (all internal branches are relative!)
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
    out->emit32(slow_target);
    out->emit8(0xc3);

    for (unsigned i = 0; i < out->fallback_count; ++i)
      out->patch_rel32(out->fallback_branches[i], slow);
  }

  ok = ok && !out->failed && (!output || out->size <= capacity);
  if (ok) {
    if (output)
      std::memcpy(output, out->code.data(), out->size);
    if (info) {
      info->code_bytes = out->size;
      info->x87_insns = body->x87_insns;
      info->total_insns = body->total_insns;
      info->loop_edges = body->loop_edges;
      info->stolen_bytes = body->stolen_bytes;
    }
  }
  std::free(body);
  std::free(out);
  return ok ? X87JIT_OK : X87JIT_UNSUPPORTED;
}

extern "C" enum x87jit_result
x87jit_build_block(x87jit_read_fn reader, void *ctx, uint32_t original_address,
                   uint32_t fast_counter, uint32_t slow_counter, void *output,
                   size_t capacity, size_t *written) {
  if (!written)
    return X87JIT_UNSUPPORTED;
  *written = 0;
  if (!output)
    return X87JIT_UNSUPPORTED;
  x87jit_block_info info{};
  const auto r = x87jit_build_block_ex(reader, ctx, original_address, 0,
                                       fast_counter, slow_counter, output,
                                       capacity, &info);
  if (r == X87JIT_OK)
    *written = info.code_bytes;
  return r;
}
