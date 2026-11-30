// Host-side regression tests for DXVK src/util/ headers.
//
// DXVK upstream has no unit tests and its CI only builds with GCC/MSVC, so
// several latent bugs only show up under Clang + sanitizers on a weakly
// ordered CPU (Apple Silicon). Each check below names the header it guards.
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <memory>
#include <stdexcept>
#include <thread>
#include <vector>

#include "util/util_bit.h"
#include "util/util_lazy.h"
#include "util/util_math.h"
#include "util/util_small_vector.h"

static int g_failures = 0;

#define CHECK(cond, msg)                                              \
  do {                                                                \
    if (!(cond)) {                                                    \
      std::fprintf(stderr, "FAIL: %s  [%s:%d]\n", msg, __FILE__, __LINE__); \
      g_failures++;                                                   \
    }                                                                 \
  } while (0)

// util_bit.h: bitvector::set() hard-coded dword=0/bit=idx, so any index >= 32
// shifted by >= 32 (UB) and wrote into dword 0 instead of dword idx/32.
static void test_bitvector() {
  dxvk::bit::bitvector v;
  v.set(40, true);
  CHECK(v.get(40), "bitvector: bit 40 set");
  CHECK(!v.get(8), "bitvector: bit 8 (40 mod 32) must NOT be set by set(40)");
  CHECK(!v.get(0), "bitvector: bit 0 must stay clear");
  v.set(40, false);
  CHECK(!v.get(40), "bitvector: bit 40 cleared");

  v.set(63, true);
  CHECK(v.get(63) && !v.get(31), "bitvector: bit 63 set, bit 31 untouched");
}

// util_math.h: ~(to - 1) was evaluated in U (uint32_t) and zero-extended,
// wiping bits 32..63 of a 64-bit `what`.
static void test_align() {
  const uint64_t big = (uint64_t(3) << 32) + 5;
  const uint64_t r = dxvk::align(big, 256u);
  CHECK(r == (uint64_t(3) << 32) + 256, "align: 64-bit value keeps high bits with 32-bit alignment");
  CHECK(dxvk::align(uint64_t(5), 256u) == 256, "align: small value");
  CHECK(dxvk::align(uint32_t(257), 256u) == 512, "align: 32-bit value");
}

// util_lazy.h: double-checked locking on a plain unique_ptr is a data race,
// and on ARM64 a reader can see the pointer before the object's contents.
struct Payload {
  Payload() { for (auto& x : data) x = 0x5a5a5a5a; }
  uint32_t data[64];
};

static void test_lazy() {
  for (int iter = 0; iter < 200; iter++) {
    dxvk::Lazy<Payload> lazy;
    std::atomic<bool> go{false};
    std::atomic<int> bad{0};
    std::vector<std::thread> ts;
    for (int t = 0; t < 4; t++) {
      ts.emplace_back([&] {
        while (!go.load()) { }
        Payload& p = lazy.get();
        for (uint32_t x : p.data) if (x != 0x5a5a5a5a) bad++;
      });
    }
    go = true;
    for (auto& t : ts) t.join();
    if (bad) { CHECK(false, "Lazy: reader observed partially-constructed object"); return; }
  }
}

// Lazy must retry after a throwing constructor and forward move-only arguments.
struct RetryPayload {
  explicit RetryPayload(std::unique_ptr<int> value) : value(std::move(value)) {
    if (!this->value) throw std::runtime_error("retry");
  }
  std::unique_ptr<int> value;
};

static void test_lazy_retry() {
  dxvk::Lazy<RetryPayload> lazy;
  bool threw = false;
  try { lazy.get(std::unique_ptr<int>{}); }
  catch (const std::runtime_error&) { threw = true; }
  CHECK(threw, "Lazy: constructor exception propagated");
  auto& object = lazy.get(std::make_unique<int>(42));
  CHECK(*object.value == 42, "Lazy: retry initializes object");
  auto unused = std::make_unique<int>(7);
  CHECK(&lazy.get(std::move(unused)) == &object && unused,
    "Lazy: initialized object does not consume arguments");
}

template<typename T>
static void test_bitmask() {
  unsigned count = 0;
  for ([[maybe_unused]] auto bit : dxvk::bit::BitMask<T>(T(0))) count++;
  CHECK(count == 0, "BitMask: empty mask has no entries");
  const T highest = T(1) << (sizeof(T) * 8 - 1);
  for (auto bit : dxvk::bit::BitMask<T>(T(highest | 1))) {
    CHECK(bit == (count ? sizeof(T) * 8 - 1 : 0), "BitMask: lowest and highest bits");
    count++;
  }
  CHECK(count == 2, "BitMask: visits each set bit once");
}

static void test_small_vector_storage() {
  struct alignas(64) Item {
    std::unique_ptr<int> value;
    explicit Item(int n) : value(std::make_unique<int>(n)) { }
  };
  dxvk::small_vector<Item, 2> values;
  for (int i = 0; i < 5; i++) {
    values.emplace_back(i);
    for (int j = 0; j <= i; j++) {
      CHECK(reinterpret_cast<uintptr_t>(&values[j]) % alignof(Item) == 0,
        "small_vector: inline and heap storage preserve alignment");
      CHECK(*values[j].value == j, "small_vector: growth preserves nontrivial objects");
    }
  }
}

int main() {
  test_bitvector();
  test_align();
  test_lazy();
  test_lazy_retry();
  test_bitmask<uint32_t>();
  test_bitmask<uint64_t>();
  test_small_vector_storage();
  if (g_failures) { std::fprintf(stderr, "%d check(s) failed\n", g_failures); return 1; }
  std::puts("dxvk util regression: all checks passed");
  return 0;
}
