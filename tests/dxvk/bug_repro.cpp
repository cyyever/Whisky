// Exercise DXVK production headers and expressions extracted from production
// sources. No graphics device is needed; this is not a rendering integration test.
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <future>
#include <memory>
#include <optional>
#include <string>
#include <thread>
#include <type_traits>
#include <vector>
#include "util/thread.h"
#include "util/util_bit.h"
#include "util/util_lazy.h"
#include "util/util_math.h"
#include "util/sync/sync_scoped.h"
#include "d3d8/d3d8_util.h"
#include <vulkan/vulkan_core.h>
#include "production_expressions.h"

#define CHECK(c, msg) do { if (!(c)) { std::fprintf(stderr, "FAIL: %s\n", msg); std::_Exit(1); } } while (0)
using namespace std::chrono_literals;

static void bitvector() {
  dxvk::bit::bitvector bits;
  for (uint32_t n : {31u, 32u, 40u, 63u, 64u, 95u}) {
    bits.set(n, true);
    CHECK(bits.get(n), "bitvector lost a bit at a dword boundary");
  }
  CHECK(!bits.get(8), "bitvector aliased bit 40 onto bit 8");
  bits.set(40, false);
  CHECK(!bits.get(40) && bits.get(32) && bits.get(63), "bitvector clear damaged neighbors");
}

static void alignment() {
  const uint64_t value = (uint64_t(3) << 32) + 5;
  CHECK(dxvk::align(value, 256u) == (uint64_t(3) << 32) + 256,
    "align truncated high 32 bits");
}

struct Payload {
  Payload() { for (auto& n : data) n = 42; }
  int data[64];
};
static void lazy() {
  for (int i = 0; i < 100; i++) {
    dxvk::Lazy<Payload> object;
    std::atomic<bool> start = false;
    std::vector<std::thread> readers;
    for (int j = 0; j < 4; j++) readers.emplace_back([&] {
      while (!start.load(std::memory_order_acquire)) std::this_thread::yield();
      for (int n : object.get().data) CHECK(n == 42, "Lazy published incomplete object");
    });
    start.store(true, std::memory_order_release);
    for (auto& reader : readers) reader.join();
  }
}

static void guard(bool selfMove) {
  dxvk::sync::ScopedDeviceLock lock(true);
  std::optional<dxvk::sync::ScopedDeviceGuard> owner;
  {
    auto source = lock.acquire();
    owner.emplace(std::move(source));
  } // The moved-from guard must not unlock the transferred lock.
  if (selfMove) {
    auto* alias = &*owner;
    *owner = std::move(*alias);
  }
  std::promise<void> started, acquired;
  auto ready = started.get_future();
  auto entered = acquired.get_future();
  std::thread contender([&] {
    started.set_value();
    auto held = lock.acquire();
    acquired.set_value();
  });
  ready.wait();
  CHECK(entered.wait_for(100ms) == std::future_status::timeout,
    "moved/self-moved guard released lock early");
  owner.reset();
  CHECK(entered.wait_for(2s) == std::future_status::ready,
    "moved guard lost ownership: lock never released");
  contender.join();
}

// Accept the old enum return type so historical sources still compile. An enum
// has no empty state: this deliberately rejects the old out-of-range sentinel.
template<typename T> static bool present(const T& value) {
  if constexpr (std::is_enum_v<T>) return true;
  else return value.has_value();
}
template<typename T> static auto state(const T& value) {
  if constexpr (std::is_enum_v<T>) return value;
  else return *value;
}
static void sampler() {
  const std::pair<D3DTEXTURESTAGESTATETYPE, d3d9::D3DSAMPLERSTATETYPE> mappings[] = {
    {D3DTSS_ADDRESSU, d3d9::D3DSAMP_ADDRESSU}, {D3DTSS_ADDRESSV, d3d9::D3DSAMP_ADDRESSV},
    {D3DTSS_ADDRESSW, d3d9::D3DSAMP_ADDRESSW}, {D3DTSS_BORDERCOLOR, d3d9::D3DSAMP_BORDERCOLOR},
    {D3DTSS_MAGFILTER, d3d9::D3DSAMP_MAGFILTER}, {D3DTSS_MINFILTER, d3d9::D3DSAMP_MINFILTER},
    {D3DTSS_MIPFILTER, d3d9::D3DSAMP_MIPFILTER}, {D3DTSS_MIPMAPLODBIAS, d3d9::D3DSAMP_MIPMAPLODBIAS},
    {D3DTSS_MAXMIPLEVEL, d3d9::D3DSAMP_MAXMIPLEVEL}, {D3DTSS_MAXANISOTROPY, d3d9::D3DSAMP_MAXANISOTROPY},
  };
  for (auto [from, to] : mappings) {
    auto result = dxvk::GetSamplerStateType9(from);
    CHECK(present(result) && state(result) == to, "incorrect sampler mapping");
  }
  for (auto input : {D3DTSS_COLOROP, D3DTSS_ALPHAOP, D3DTSS_TEXCOORDINDEX, D3DTSS_TEXTURETRANSFORMFLAGS})
    CHECK(!present(dxvk::GetSamplerStateType9(input)), "unmapped stage must be empty, not an invalid enum");
}

static void rendering() {
  const VkRenderingFlags local = VK_RENDERING_LOCAL_READ_CONCURRENT_ACCESS_CONTROL_BIT_KHR;
  const VkRenderingFlags secondary = VK_RENDERING_CONTENTS_SECONDARY_COMMAND_BUFFERS_BIT;
  CHECK(productionRenderingFlags(false, false) == 0, "unexpected default flags");
  CHECK(productionRenderingFlags(true, false) == local, "lost local-read flag");
  CHECK(productionRenderingFlags(false, true) == secondary, "lost secondary flag");
  CHECK(productionRenderingFlags(true, true) == (local | secondary), "secondary flag overwrote local-read flag");
}
static void swvp() {
  for (uint32_t n : {0u, 1u, 6u, 7u, 31u, 127u})
    CHECK(productionUnusedName(n) == "unused" + std::to_string(n), "SWVP unused name is not concatenated");
}
int main(int argc, char** argv) {
  CHECK(argc == 2, "select one reproducer");
  const std::string name = argv[1];
  if (name == "bitvector") bitvector();
  else if (name == "align") alignment();
  else if (name == "lazy") lazy();
  else if (name == "guard-move") guard(false);
  else if (name == "guard-self-move") guard(true);
  else if (name == "sampler") sampler();
  else if (name == "rendering") rendering();
  else if (name == "swvp") swvp();
  else CHECK(false, "unknown reproducer");
  std::printf("PASS: %s\n", argv[1]);
}
