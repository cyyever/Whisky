// Compile selected production method bodies with recording API doubles.
// The host never blocks on a Win32 timeout or needs a physical monitor.
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <utility>
#include <windows.h>
#include <d3d8.h>

static unsigned failures;
static void check(bool ok, const char* name) {
  std::printf("%s: %s\n", ok ? "PASS" : "FAIL", name);
  failures += !ok;
}

namespace dxvk { using mutex = std::mutex; }
struct Clock : std::chrono::steady_clock {
  static std::chrono::time_point<Clock> now() { return {}; }
};
struct Wait {
  long long requested = 0;
  template<class... A> auto wait_for(std::unique_lock<std::mutex>&, Clock::duration d, A...) {
    requested = std::chrono::duration_cast<std::chrono::milliseconds>(d).count();
    if constexpr (sizeof...(A)) return false;
    else return std::cv_status::timeout;
  }
#include "wait.inc"
};
static int seeks;
static bool SetFilePointerEx(HANDLE h, LARGE_INTEGER, void*, DWORD) {
  ++seeks;
  return h != INVALID_HANDLE_VALUE;
}
struct File {
  HANDLE m_file;
#include "seek.inc"
};

// EDID fixture: one successful device-set acquisition and no interfaces.
using HDEVINFO = void*;
using WsiEdidData = std::string;
using HKEY = void*;
struct SP_DEVICE_INTERFACE_DATA { size_t cbSize; };
using SP_DEVINFO_DATA = SP_DEVICE_INTERFACE_DATA;
struct SP_DEVICE_INTERFACE_DETAIL_DATA_W { size_t cbSize; wchar_t DevicePath[8]; };
struct DxvkDeviceInterfaceDetail { SP_DEVICE_INTERFACE_DETAIL_DATA_W base; };
enum { DIGCF_DEVICEINTERFACE, DICS_FLAG_GLOBAL, DIREG_DEV, KEY_READ };
struct Logger { static void err(const char*) {} };
static int deviceSet, acquired, destroyed;
static std::wstring getMonitorDevicePath(HMONITOR) { return L"monitor"; }
static HDEVINFO SetupDiGetClassDevsW(const GUID*, void*, void*, int) { ++acquired; return &deviceSet; }
static bool SetupDiDestroyDeviceInfoList(HDEVINFO h) { destroyed += h == &deviceSet; return true; }
static bool SetupDiEnumDeviceInterfaces(HDEVINFO, void*, const GUID*, DWORD, SP_DEVICE_INTERFACE_DATA*) { return false; }
static bool SetupDiGetDeviceInterfaceDetailW(HDEVINFO, SP_DEVICE_INTERFACE_DATA*, SP_DEVICE_INTERFACE_DETAIL_DATA_W*, size_t, void*, SP_DEVINFO_DATA*) { return false; }
static HKEY SetupDiOpenDevRegKey(HDEVINFO, SP_DEVINFO_DATA*, int,int,int,int) { return INVALID_HANDLE_VALUE; }
static WsiEdidData readMonitorEdidFromKey(HKEY) { return {}; }
static void RegCloseKey(HKEY) {}
#define _wcsicmp wcscasecmp
static WsiEdidData
#include "edid.inc"

static DWORD scalar(DWORD token) {
#include "swizzle.inc"
  return token;
}

struct D3D9SwvpShaderArgs { float viewportX, viewportY, viewportW, viewportH; };
struct Device {
  struct { struct { unsigned X,Y,Width,Height; } viewport; } m_state;
  int GetInstanceCount() { return 1; }
  struct Buffer { template<int> int GetBufferSlice(int,int) { return 0; } };
  auto submit() {
    int elements{}, VertexCount{}, SrcStartIndex{}, dstSliceOffset{}, dstSliceLength{};
    constexpr int D3D9_COMMON_BUFFER_TYPE_REAL = 0;
    Buffer buffer, *dst = &buffer;
    return
#include "capture.inc"
    () mutable {
#include "args.inc"
      return args;
    };
  }
};

int main() {
  Wait cv;
  std::mutex mutex;
  std::unique_lock lock(mutex);
  auto time = Clock::now() + std::chrono::milliseconds(25);
  cv.wait_until(lock,time);
  std::printf("wait duration: %lld ms\n",cv.requested);
  check(cv.requested == 25, "future deadline, plain overload");
  cv.requested = 0;
  cv.wait_until(lock,time,[]{return false;});
  check(cv.requested == 25, "future deadline, predicate overload");
  File f{INVALID_HANDLE_VALUE};
  check(!f.seek(0,0), "invalid file seek reports failure");
  check(!seeks, "invalid file seek avoids Win32 call");
  getMonitorEdid({});
  check(acquired == 1 && destroyed == 1, "EDID enumeration releases device set on empty result");
  bool legal = scalar(D3DVS_NOSWIZZLE) == DWORD(D3DVS_SWIZZLE_MASK);
  unsigned changed = 0;
  for (DWORD s=0; s<256; ++s) {
    DWORD input = s << D3DVS_SWIZZLE_SHIFT;
    if (s % 85 == 0) legal &= scalar(input) == input;
    if (input != D3DVS_NOSWIZZLE && scalar(input) != input) ++changed;
  }
  check(legal, "identity and all four scalar replicate swizzles");
  std::printf("Other nonidentity encodings changed: %u\n", changed);
  Device device{{{1,2,100,80}}};
  auto command = device.submit();
  device.m_state.viewport = {10,20,200,160};
  auto args = command();
  std::printf("Submitted width 100, executed width %.0f\n", args.viewportW);
  check(args.viewportX == 1 && args.viewportY == 82 && args.viewportW == 100 && args.viewportH == -80,
    "ProcessVertices command uses submission viewport");
  return failures != 0;
}
