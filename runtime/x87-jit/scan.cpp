// C++26 automatic 32-bit PE x87 function scanner and in-process module
// accelerator, exporting pure C APIs (x87jit_scan_pe, x87jit_accelerate_module).
// Zero game-specific offsets, zero C++ runtime dependency (-fno-exceptions -fno-rtti).
#include "x87-jit.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <cstdlib>
#include <cstring>

#ifdef __i386__
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

namespace {

constexpr uint32_t kImageScnMemExecute = 0x20000000u;
constexpr uint32_t kImageScnMemWrite = 0x80000000u;
constexpr uint16_t kPe32Magic = 0x010bu;
constexpr size_t kMaxExecSectionBytes = size_t{32} * 1024u * 1024u;
constexpr size_t kHashSlots = 65536; // power of 2
constexpr size_t kHashMask = kHashSlots - 1;

[[nodiscard]] constexpr uint16_t rd16(const uint8_t *p) noexcept {
  return static_cast<uint16_t>(p[0] | (uint16_t{p[1]} << 8));
}

[[nodiscard]] constexpr uint32_t rd32(const uint8_t *p) noexcept {
  return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

struct TargetSlot {
  uint32_t addr = 0;
  uint32_t refs = 0;
};

[[nodiscard]] constexpr uint32_t hash32(uint32_t x) noexcept {
  x ^= x >> 16;
  x *= 0x7feb352du;
  x ^= x >> 15;
  x *= 0x846ca68bu;
  x ^= x >> 16;
  return x;
}

[[nodiscard]] bool has_x87_prefix_bytes(const uint8_t *p, size_t n) noexcept {
  const size_t limit = n < 256 ? n : 256;
  for (size_t i = 0; i < limit; ++i) {
    const uint8_t b = p[i];
    if (b == 0xd8 || b == 0xd9 || b == 0xdc || b == 0xdd || b == 0xde)
      return true;
  }
  return false;
}

[[nodiscard]] bool looks_like_fn_entry(const uint8_t *sec, size_t off,
                                       uint32_t va) noexcept {
  if ((va & 0xfu) == 0 || off == 0)
    return true;
  const uint8_t prev = sec[off - 1];
  if (prev == 0xcc || prev == 0x90 || prev == 0xc3)
    return true;
  return off >= 3 && sec[off - 3] == 0xc2 && sec[off - 1] == 0x00;
}

[[nodiscard]] constexpr uint64_t candidate_score(const x87jit_candidate &c) noexcept {
  return static_cast<uint64_t>(c.x87_insns) * (1u + 4u * c.loop_edges);
}

[[nodiscard]] constexpr bool candidate_better(const x87jit_candidate &a,
                                              const x87jit_candidate &b) noexcept {
  const uint64_t sa = candidate_score(a);
  const uint64_t sb = candidate_score(b);
  if (sa != sb)
    return sa > sb;
  return a.address < b.address;
}

} // namespace

extern "C" size_t x87jit_scan_pe(x87jit_read_fn reader, void *ctx,
                                 uint32_t image_base,
                                 const struct x87jit_scan_options *opts,
                                 struct x87jit_candidate *out,
                                 size_t max_out) {
  if (!reader || !image_base || !out || max_out == 0)
    return 0;

  const uint32_t min_straight =
      (opts && opts->min_x87_insns) ? opts->min_x87_insns : 6u;
  const uint32_t min_loop =
      (opts && opts->min_x87_insns) ? (opts->min_x87_insns + 1u) / 2u : 3u;
  const size_t cap =
      (opts && opts->max_candidates && opts->max_candidates < max_out)
          ? opts->max_candidates
          : max_out;

  std::array<uint8_t, 0x1000> hdr{};
  if (!reader(ctx, image_base, hdr.data(), 0x400))
    return 0;
  if (hdr[0] != 'M' || hdr[1] != 'Z')
    return 0;
  const uint32_t pe_off = rd32(hdr.data() + 0x3c);
  if (pe_off > 0x380)
    return 0;
  if (hdr[pe_off] != 'P' || hdr[pe_off + 1] != 'E' || hdr[pe_off + 2] != 0 ||
      hdr[pe_off + 3] != 0)
    return 0;

  const uint16_t num_secs = rd16(hdr.data() + pe_off + 6);
  const uint16_t opt_size = rd16(hdr.data() + pe_off + 20);
  if (opt_size < 0x60 || rd16(hdr.data() + pe_off + 24) != kPe32Magic)
    return 0;
  const uint32_t size_of_image = rd32(hdr.data() + pe_off + 24 + 56);

  const uint32_t sec_table_off = pe_off + 24u + opt_size;
  if (num_secs == 0 || num_secs > 64 ||
      sec_table_off + static_cast<uint32_t>(num_secs) * 40u > hdr.size())
    return 0;
  if (sec_table_off + static_cast<uint32_t>(num_secs) * 40u > 0x400) {
    if (!reader(ctx, image_base, hdr.data(),
                sec_table_off + static_cast<uint32_t>(num_secs) * 40u))
      return 0;
  }

  auto *table = static_cast<TargetSlot *>(
      std::calloc(kHashSlots, sizeof(TargetSlot)));
  if (!table)
    return 0;

  size_t found = 0;

  for (uint16_t s = 0; s < num_secs; ++s) {
    const uint8_t *sh = hdr.data() + sec_table_off + static_cast<size_t>(s) * 40u;
    const uint32_t vsize = rd32(sh + 8);
    const uint32_t rva = rd32(sh + 12);
    const uint32_t rsize = rd32(sh + 16);
    const uint32_t chars = rd32(sh + 36);
    // Skip non-executable or writable+executable sections (e.g. packed/UPX).
    if ((chars & kImageScnMemExecute) == 0 || (chars & kImageScnMemWrite) != 0)
      continue;

    const size_t sec_len =
        (vsize && rsize) ? (vsize < rsize ? vsize : rsize) : (vsize ? vsize : rsize);
    if (sec_len < 16 || sec_len > kMaxExecSectionBytes)
      continue;
    if (size_of_image != 0 &&
        static_cast<uint64_t>(rva) + sec_len > size_of_image)
      continue;
    if (static_cast<uint64_t>(image_base) + rva + sec_len > 0x100000000ull)
      continue;
    const uint32_t sec_va = image_base + rva;

    auto *sec_buf = static_cast<uint8_t *>(std::malloc(sec_len));
    if (!sec_buf)
      break;
    // Read section in 64KB chunks so partial reads still succeed cleanly.
    size_t read_ok = 0;
    while (read_ok < sec_len) {
      const size_t chunk = (sec_len - read_ok > 65536) ? 65536 : (sec_len - read_ok);
      if (!reader(ctx, sec_va + static_cast<uint32_t>(read_ok),
                  sec_buf + read_ok, chunk))
        break;
      read_ok += chunk;
    }
    if (read_ok < 16) {
      std::free(sec_buf);
      continue;
    }

    // Collect direct call rel32 targets within this executable section.
    std::memset(table, 0, kHashSlots * sizeof(TargetSlot));
    for (size_t i = 0; i + 5 <= read_ok; ++i) {
      if (sec_buf[i] != 0xe8)
        continue;
      const int32_t rel = std::bit_cast<int32_t>(rd32(sec_buf + i + 1));
      const int64_t tgt_off = static_cast<int64_t>(i + 5) + rel;
      if (tgt_off < 0 || static_cast<uint64_t>(tgt_off) + 8 > read_ok)
        continue;
      const uint32_t tgt_va = sec_va + static_cast<uint32_t>(tgt_off);
      if (!looks_like_fn_entry(sec_buf, static_cast<size_t>(tgt_off), tgt_va))
        continue;

      size_t slot = hash32(tgt_va) & kHashMask;
      for (unsigned probe = 0; probe < 32; ++probe) {
        if (table[slot].addr == 0) {
          table[slot].addr = tgt_va;
          table[slot].refs = 1;
          break;
        }
        if (table[slot].addr == tgt_va) {
          ++table[slot].refs;
          break;
        }
        slot = (slot + 1) & kHashMask;
      }
    }

    // Validate each unique target that contains x87 opcodes, keeping top-cap by score.
    for (size_t i = 0; i < kHashSlots; ++i) {
      if (table[i].addr == 0)
        continue;
      const uint32_t va = table[i].addr;
      const size_t off = va - sec_va;
      if (!has_x87_prefix_bytes(sec_buf + off, read_ok - off))
        continue;

      x87jit_block_info info{};
      if (x87jit_build_block_ex(reader, ctx, va, 0, 0, 0, nullptr, 0, &info) !=
          X87JIT_OK)
        continue;
      if (info.stolen_bytes < 5)
        continue;
      const bool meets_threshold =
          (info.x87_insns >= min_straight) ||
          (info.loop_edges > 0 && info.x87_insns >= min_loop);
      if (!meets_threshold)
        continue;

      const x87jit_candidate cand{
          .address = va,
          .x87_insns = info.x87_insns,
          .total_insns = info.total_insns,
          .loop_edges = info.loop_edges,
          .call_refs = table[i].refs,
          .stolen_bytes = info.stolen_bytes,
      };
      if (found < cap) {
        out[found++] = cand;
      } else {
        size_t worst = 0;
        for (size_t j = 1; j < cap; ++j) {
          if (candidate_better(out[worst], out[j]))
            worst = j;
        }
        if (candidate_better(cand, out[worst]))
          out[worst] = cand;
      }
    }

    std::free(sec_buf);
  }

  std::free(table);

  // Sort highest-value x87 candidates first (deterministic tie-break by address).
  std::sort(out, out + found, candidate_better);
  return found;
}

#ifdef __i386__
namespace {

bool is_readable_protect(DWORD prot) noexcept {
  if ((prot & (PAGE_GUARD | PAGE_NOACCESS)) != 0)
    return false;
  switch (prot & 0xffu) {
  case PAGE_READONLY:
  case PAGE_READWRITE:
  case PAGE_WRITECOPY:
  case PAGE_EXECUTE_READ:
  case PAGE_EXECUTE_READWRITE:
  case PAGE_EXECUTE_WRITECOPY:
    return true;
  default:
    return false;
  }
}

bool read_local_mem(void *, uint32_t addr, void *out, size_t size) noexcept {
  if (size == 0)
    return true;
  if (static_cast<uint64_t>(addr) + size > 0x100000000ull)
    return false;
  auto *dst = static_cast<uint8_t *>(out);
  uint32_t cur = addr;
  size_t rem = size;
  while (rem > 0) {
    MEMORY_BASIC_INFORMATION mbi{};
    if (VirtualQuery(reinterpret_cast<LPCVOID>(static_cast<uintptr_t>(cur)),
                     &mbi, sizeof(mbi)) != sizeof(mbi))
      return false;
    if (mbi.State != MEM_COMMIT || !is_readable_protect(mbi.Protect))
      return false;
    const uintptr_t region_end =
        reinterpret_cast<uintptr_t>(mbi.BaseAddress) + mbi.RegionSize;
    if (region_end <= static_cast<uintptr_t>(cur))
      return false;
    const size_t avail = region_end - static_cast<uintptr_t>(cur);
    const size_t chunk = rem < avail ? rem : avail;
    std::memcpy(dst, reinterpret_cast<const void *>(static_cast<uintptr_t>(cur)),
                chunk);
    cur += static_cast<uint32_t>(chunk);
    dst += chunk;
    rem -= chunk;
  }
  return true;
}

} // namespace

extern "C" enum x87jit_result
x87jit_accelerate_module(void *module_base,
                         const struct x87jit_scan_options *opts,
                         struct x87jit_module_stats *stats) {
  if (stats)
    std::memset(stats, 0, sizeof(*stats));
  if (!module_base)
    return X87JIT_UNSUPPORTED;

  constexpr size_t kMaxAuto = 512;
  auto *cands = static_cast<x87jit_candidate *>(
      std::calloc(kMaxAuto, sizeof(x87jit_candidate)));
  if (!cands)
    return X87JIT_NO_MEMORY;

  const uint32_t base_va =
      static_cast<uint32_t>(reinterpret_cast<uintptr_t>(module_base));
  const size_t n = x87jit_scan_pe(read_local_mem, nullptr, base_va, opts, cands,
                                  kMaxAuto);
  if (stats)
    stats->candidates_found = static_cast<uint32_t>(n);
  if (n == 0) {
    std::free(cands);
    return X87JIT_OK;
  }

  // Allocate a single W^X slab for all translated functions + fallback trampolines.
  constexpr size_t kSlabSize = 2u * 1024u * 1024u;
  auto *slab = static_cast<uint8_t *>(
      VirtualAlloc(nullptr, kSlabSize, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE));
  if (!slab) {
    std::free(cands);
    return X87JIT_NO_MEMORY;
  }

  struct PendingPatch {
    uint32_t orig_va;
    uint32_t jit_va;
    uint32_t stolen_bytes;
  };
  auto *patches = static_cast<PendingPatch *>(
      std::calloc(n, sizeof(PendingPatch)));
  if (!patches) {
    VirtualFree(slab, 0, MEM_RELEASE);
    std::free(cands);
    return X87JIT_NO_MEMORY;
  }

  size_t cursor = 0;
  size_t patch_count = 0;

  for (size_t i = 0; i < n; ++i) {
    const x87jit_candidate &c = cands[i];
    if (c.stolen_bytes < 5 || c.stolen_bytes > 16)
      continue;
    // Keep the 8-byte atomic entry patch within a single 4 KB page.
    if ((c.address & 0xfffu) > 0xff8u)
      continue;
    // Reject overlapping entry patches.
    bool overlaps = false;
    for (size_t p = 0; p < patch_count; ++p) {
      if (c.address < patches[p].orig_va + patches[p].stolen_bytes &&
          patches[p].orig_va < c.address + c.stolen_bytes) {
        overlaps = true;
        break;
      }
    }
    if (overlaps)
      continue;
    cursor = (cursor + 15u) & ~size_t{15u};
    if (cursor + 32u + 512u > kSlabSize)
      break;

    // 1. Build stolen-prefix fallback trampoline: [stolen bytes] + [E9 rel32]
    const size_t tramp_off = cursor;
    const uint32_t tramp_va =
        static_cast<uint32_t>(reinterpret_cast<uintptr_t>(slab + tramp_off));
    if (!read_local_mem(nullptr, c.address, slab + tramp_off, c.stolen_bytes))
      continue;
    slab[tramp_off + c.stolen_bytes] = 0xe9;
    const uint32_t resume_va = c.address + c.stolen_bytes;
    const uint32_t tramp_rel = resume_va - (tramp_va + c.stolen_bytes + 5u);
    std::memcpy(slab + tramp_off + c.stolen_bytes + 1u, &tramp_rel, 4);
    cursor = (tramp_off + c.stolen_bytes + 5u + 15u) & ~size_t{15u};

    // 2. Build translated block with fallback pointing to tramp_va
    x87jit_block_info info{};
    if (x87jit_build_block_ex(read_local_mem, nullptr, c.address, tramp_va, 0, 0,
                              slab + cursor, kSlabSize - cursor,
                              &info) != X87JIT_OK)
      continue;

    const uint32_t jit_va =
        static_cast<uint32_t>(reinterpret_cast<uintptr_t>(slab + cursor));
    cursor += info.code_bytes;
    patches[patch_count++] = PendingPatch{c.address, jit_va, c.stolen_bytes};
  }

  DWORD old = 0;
  if (patch_count == 0 ||
      !VirtualProtect(slab, kSlabSize, PAGE_EXECUTE_READ, &old) ||
      !FlushInstructionCache(GetCurrentProcess(), slab, cursor)) {
    std::free(patches);
    VirtualFree(slab, 0, MEM_RELEASE);
    std::free(cands);
    return patch_count == 0 ? X87JIT_OK : X87JIT_PUBLISH_FAILED;
  }

  uint32_t patched = 0;
  for (size_t i = 0; i < patch_count; ++i) {
    auto *entry = reinterpret_cast<uint8_t *>(
        static_cast<uintptr_t>(patches[i].orig_va));
    DWORD orig_prot = 0, ignored = 0;
    if (!VirtualProtect(entry, 8, PAGE_EXECUTE_READWRITE, &orig_prot))
      continue;
    uint64_t expected = 0;
    std::memcpy(&expected, entry, 8);
    uint8_t patched_bytes[8];
    std::memcpy(patched_bytes, &expected, 8);
    patched_bytes[0] = 0xe9;
    const uint32_t rel = patches[i].jit_va - (patches[i].orig_va + 5u);
    std::memcpy(patched_bytes + 1, &rel, 4);
    uint64_t desired = 0;
    std::memcpy(&desired, patched_bytes, 8);
    const bool ok =
        InterlockedCompareExchange64(
            reinterpret_cast<volatile LONG64 *>(entry),
            static_cast<LONG64>(desired),
            static_cast<LONG64>(expected)) == static_cast<LONG64>(expected);
    FlushInstructionCache(GetCurrentProcess(), entry, 8);
    VirtualProtect(entry, 8, orig_prot, &ignored);
    if (ok)
      ++patched;
  }

  if (stats) {
    stats->functions_patched = patched;
    stats->code_bytes_used = cursor;
  }
  std::free(patches);
  std::free(cands);
  return X87JIT_OK;
}
#endif
