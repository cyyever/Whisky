/* Controlled two-process / SSFIV experiment. No remote thread injection and no
 * disk patching. Stop guest threads while changing verified CALL sites; later
 * A/B switches change one aligned data pointer only. Allocations stay alive
 * until target exit, including after restore, so in-flight callers remain safe.
 * original.h is extracted locally and never checked into the repository.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include "original.h"
#include "x87-jit.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <tlhelp32.h>

struct state {
  uint32_t magic, pid, original, code, control, length, count;
  FILETIME created;
  uint32_t calls[3];
  uint8_t saved[3][5];
};
static HANDLE parked[256];
static DWORD parked_ids[256];
static unsigned parked_count;
static void thaw(void) {
  while (parked_count) {
    HANDLE h = parked[--parked_count];
    if (ResumeThread(h) == (DWORD)-1)
      fprintf(stderr, "ResumeThread failed: %lu\n", GetLastError());
    CloseHandle(h);
  }
}
static void fail(const char *what) {
  fprintf(stderr, "FAIL %s error=%lu\n", what, GetLastError());
  exit(2);
}
static void read_mem(HANDLE p, uint32_t addr, void *out, size_t size) {
  SIZE_T n = 0;
  if (!ReadProcessMemory(p, (void *)(uintptr_t)addr, out, size, &n) ||
      n != size)
    fail("ReadProcessMemory");
}
static bool write_mem(HANDLE p, uint32_t addr, const void *data, size_t size) {
  SIZE_T n = 0;
  return WriteProcessMemory(p, (void *)(uintptr_t)addr, data, size, &n) &&
         n == size;
}
static void freeze(DWORD pid, const struct state *s) {
  for (unsigned pass = 0; pass < 8; ++pass) {
    unsigned before = parked_count;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    if (snap == INVALID_HANDLE_VALUE)
      fail("thread snapshot");
    THREADENTRY32 t = {.dwSize = sizeof(t)};
    if (!Thread32First(snap, &t))
      fail("thread enumeration");
    do {
      if (t.th32OwnerProcessID != pid)
        continue;
      unsigned i = 0;
      while (i < parked_count && parked_ids[i] != t.th32ThreadID)
        ++i;
      if (i < parked_count)
        continue;
      if (parked_count == 256)
        fail("too many threads");
      HANDLE h = OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT |
                                THREAD_QUERY_INFORMATION,
                            FALSE, t.th32ThreadID);
      if (!h)
        fail("OpenThread");
      if (SuspendThread(h) == (DWORD)-1) {
        CloseHandle(h);
        fail("SuspendThread");
      }
      parked_ids[parked_count] = t.th32ThreadID;
      parked[parked_count++] = h;
      CONTEXT c = {.ContextFlags = CONTEXT_CONTROL};
      if (!GetThreadContext(h, &c))
        fail("GetThreadContext");
      for (unsigned k = 0; k < s->count; ++k)
        if (c.Eip > s->calls[k] && c.Eip < s->calls[k] + 5)
          fail("instruction pointer inside patch");
    } while (Thread32Next(snap, &t));
    CloseHandle(snap);
    if (parked_count && parked_count == before)
      return;
  }
  fail("thread set did not stabilize");
}
static bool write_code(HANDLE p, uint32_t addr, const uint8_t *bytes,
                       size_t size) {
  DWORD old = 0, ignored = 0;
  if (!VirtualProtectEx(p, (void *)(uintptr_t)addr, size,
                        PAGE_EXECUTE_READWRITE, &old))
    return false;
  bool ok = write_mem(p, addr, bytes, size) &&
            FlushInstructionCache(p, (void *)(uintptr_t)addr, size);
  if (!VirtualProtectEx(p, (void *)(uintptr_t)addr, size, old, &ignored))
    ok = false;
  return ok;
}
static void patch_calls(HANDLE p, struct state *s, bool install) {
  DWORD began = GetTickCount();
  freeze(s->pid, s);
  for (unsigned i = 0; i < s->count; ++i) {
    uint8_t current[5], hook[5] = {0xe8};
    uint32_t delta = s->code - (s->calls[i] + 5);
    memcpy(hook + 1, &delta, 4);
    read_mem(p, s->calls[i], current, 5);
    if (memcmp(current, install ? s->saved[i] : hook, 5))
      fail("callsite changed before patch");
  }
  bool ok = true;
  for (unsigned i = 0; i < s->count && ok; ++i) {
    uint8_t hook[5] = {0xe8};
    uint32_t delta = s->code - (s->calls[i] + 5);
    memcpy(hook + 1, &delta, 4);
    ok = write_code(p, s->calls[i], install ? hook : s->saved[i], 5);
  }
  if (!ok) {
    bool restored = true;
    for (unsigned i = 0; i < s->count; ++i)
      if (!write_code(p, s->calls[i], s->saved[i], 5))
        restored = false;
    if (!restored) {
      fprintf(stderr, "Cannot restore test target; terminating it before "
                      "resuming modified code\n");
      TerminateProcess(p, 2);
    }
    fail("patch transaction rolled back");
  }
  unsigned count = parked_count;
  thaw();
  printf("%s calls=%u threads=%u pause_ms=%lu\n",
         install ? "installed" : "restored", s->count, count,
         GetTickCount() - began);
}
static HANDLE open_target(struct state *s, bool check_created) {
  HANDLE p = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ |
                             PROCESS_VM_WRITE | PROCESS_VM_OPERATION |
                             PROCESS_TERMINATE | SYNCHRONIZE,
                         FALSE, s->pid);
  if (!p)
    fail("OpenProcess");
  DWORD status;
  if (!GetExitCodeProcess(p, &status) || status != STILL_ACTIVE)
    fail("target has exited");
  FILETIME created, exit, kernel, user;
  if (!GetProcessTimes(p, &created, &exit, &kernel, &user))
    fail("GetProcessTimes");
  if (check_created && CompareFileTime(&created, &s->created))
    fail("PID was reused");
  s->created = created;
  return p;
}
extern const uint8_t transparent_start[], transparent_end[],
    transparent_address[];
static void install_image(HANDLE p, struct state *s, const uint8_t *source,
                          size_t bytes, size_t object_bytes) {
  s->control = (uintptr_t)VirtualAllocEx(
      p, NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  if (!s->control)
    fail("allocate counters");
  uint8_t image[X87JIT_MAX_CODE_BYTES + 512] = {0};
  size_t size = 0;
  if (x87jit_build_image(source, bytes, object_bytes, s->original,
                         s->control + 4, s->control + 8, image + 512,
                         sizeof(image) - 512, &size) != X87JIT_OK)
    fail("build image");
  s->length = (uint32_t)size + 512;
  s->code = (uintptr_t)VirtualAllocEx(p, NULL, s->length,
                                      MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  if (!s->code)
    fail("allocate code");
  /* Dispatch: jmp [active]. Baseline preserves flags and ALL integer registers.
   */
  image[0] = 0xff;
  image[1] = 0x25;
  memcpy(image + 2, &s->control, 4);
  image[16] = 0x9c;
  image[17] = 0xf0;
  image[18] = 0xff;
  image[19] = 0x05;
  uint32_t counter = s->control + 12;
  memcpy(image + 20, &counter, 4);
  image[24] = 0x9d;
  image[25] = 0xe9;
  uint32_t delta = s->original - (s->code + 30);
  memcpy(image + 26, &delta, 4);
  size_t wrapper_size = (size_t)(transparent_end - transparent_start);
  if (wrapper_size > 448)
    fail("transparent adapter size");
  memcpy(image + 64, transparent_start, wrapper_size);
  uint32_t pointer = s->control + 16, target = s->code + 512;
  memcpy(image + 64 + (transparent_address - transparent_start), &pointer, 4);
  if (!write_mem(p, s->control + 16, &target, 4))
    fail("publish target pointer");
  uint32_t active = s->code + 16;
  if (!write_mem(p, s->control, &active, 4) ||
      !write_mem(p, s->code, image, s->length))
    fail("publish image bytes");
  DWORD old;
  if (!VirtualProtectEx(p, (void *)(uintptr_t)s->code, s->length,
                        PAGE_EXECUTE_READ, &old) ||
      !FlushInstructionCache(p, (void *)(uintptr_t)s->code, s->length))
    fail("publish executable image");
  patch_calls(p, s, true);
}
static void set_mode(HANDLE p, const struct state *s, bool enabled) {
  uint32_t address = s->code + (enabled ? 64 : 16);
  if (!write_mem(p, s->control, &address, 4))
    fail("set mode");
  printf("mode=%s\n", enabled ? "jit" : "original");
}
static void status(HANDLE p, const struct state *s) {
  uint32_t values[4];
  read_mem(p, s->control, values, sizeof(values));
  printf("tick=%lu pid=%u mode=%s fast=%u fallback=%u original=%u code=%08x\n",
         GetTickCount(), s->pid, values[0] == s->code + 64 ? "jit" : "original",
         values[1], values[2], values[3], s->code);
}
static void save(const char *path, const struct state *s) {
  FILE *f = fopen(path, "wb");
  if (!f)
    fail("open state output");
  bool ok = fwrite(s, sizeof(*s), 1, f) == 1;
  if (fclose(f) || !ok)
    fail("write state");
}
static struct state load(const char *path) {
  struct state s;
  FILE *f = fopen(path, "rb");
  if (!f)
    fail("open state input");
  bool ok = fread(&s, sizeof(s), 1, f) == 1 && fgetc(f) == EOF;
  fclose(f);
  if (!ok || s.magic != 0x87323031 || !s.count || s.count > 3)
    fail("invalid state");
  return s;
}
static void find_game(struct state *s) {
  PROCESSENTRY32 e = {.dwSize = sizeof(e)};
  HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
  if (snap == INVALID_HANDLE_VALUE || !Process32First(snap, &e))
    fail("process snapshot");
  do {
    if (stricmp(e.szExeFile, "SSFIV.exe"))
      continue;
    if (s->pid)
      fail("more than one SSFIV process");
    s->pid = e.th32ProcessID;
  } while (Process32Next(snap, &e));
  CloseHandle(snap);
  if (!s->pid)
    fail("SSFIV is not running");
  MODULEENTRY32 m = {.dwSize = sizeof(m)};
  snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE, s->pid);
  if (snap == INVALID_HANDLE_VALUE || !Module32First(snap, &m))
    fail("module snapshot");
  uint32_t base = 0;
  do {
    if (!stricmp(m.szModule, "SSFIV.exe"))
      base = (uintptr_t)m.modBaseAddr;
  } while (Module32Next(snap, &m));
  CloseHandle(snap);
  if (!base)
    fail("SSFIV module not found");
  s->original = base + 0x3485d0;
  const uint32_t rvas[] = {0x348a60, 0x3492a7, 0x36520b};
  s->count = 3;
  for (unsigned i = 0; i < 3; ++i)
    s->calls[i] = base + rvas[i];
}
static void game_install(const char *path) {
  struct state s = {.magic = 0x87323031};
  find_game(&s);
  HANDLE p = open_target(&s, false);
  uint8_t bytes[sizeof(original_code)];
  read_mem(p, s.original, bytes, sizeof(bytes));
  if (memcmp(bytes, original_code, sizeof(bytes)))
    fail("game filter version mismatch");
  for (unsigned i = 0; i < s.count; ++i) {
    read_mem(p, s.calls[i], s.saved[i], 5);
    int32_t delta;
    memcpy(&delta, s.saved[i] + 1, 4);
    if (s.saved[i][0] != 0xe8 || s.calls[i] + 5 + (uint32_t)delta != s.original)
      fail("game callsite version mismatch");
  }
  install_image(p, &s, bytes, sizeof(bytes), 128);
  save(path, &s);
  status(p, &s);
  CloseHandle(p);
}

static bool io(HANDLE h, void *buffer, DWORD n, bool writing) {
  DWORD actual = 0;
  return (writing ? WriteFile(h, buffer, n, &actual, NULL)
                  : ReadFile(h, buffer, n, &actual, NULL)) &&
         actual == n;
}
extern const uint8_t pattern_memory[], pattern_memory_end[];
struct full_state {
  uint32_t eax, ecx, edx, flags, xmm[32];
  float value;
};
extern void capture_full(x87jit_fn, void *, float, struct full_state *);
static int child(void) {
  HANDLE in = GetStdHandle(STD_INPUT_HANDLE),
         out = GetStdHandle(STD_OUTPUT_HANDLE);
  uint8_t *code =
      VirtualAlloc(NULL, 4096, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
  if (!code)
    return 2;
  size_t size = (size_t)(pattern_memory_end - pattern_memory);
  memcpy(code, pattern_memory, size);
  const uint8_t wrapper[] = {0xff, 0x74, 0x24, 4, 0xe8, 0, 0, 0, 0, 0xc2, 4, 0};
  memcpy(code + 256, wrapper, sizeof(wrapper));
  int32_t delta = (int32_t)((uintptr_t)code - ((uintptr_t)code + 256 + 9));
  memcpy(code + 256 + 5, &delta, 4);
  DWORD old;
  if (!VirtualProtect(code, 4096, PAGE_EXECUTE_READ, &old) ||
      !FlushInstructionCache(GetCurrentProcess(), code, 4096))
    return 3;
  uint32_t addr = (uintptr_t)code;
  if (!io(out, &addr, 4, true))
    return 4;
  uint8_t command;
  while (io(in, &command, 1, false) && command) {
    unsigned bad = 0;
    uint16_t cw = 0x7f;
    __asm__ volatile("fninit; fldcw %0" ::"m"(cw));
    for (unsigned i = 0; i < 10000; ++i) {
      float data[4] = {2, .25f, .125f, 0};
      float value;
      if (!i) {
        struct full_state state;
        capture_full((x87jit_fn)(code + 256), data, .25f, &state);
        if (state.eax != 0x11223344 || state.edx != 0x55667788 ||
            state.ecx != (uintptr_t)data || !(state.flags & 1))
          ++bad;
        for (unsigned j = 0; j < 32; ++j)
          if (state.xmm[j] != 0xffffffff)
            ++bad;
        value = state.value;
      } else
        value = ((x87jit_fn)(code + 256))(data, .25f);
      if (value != .625f)
        ++bad;
    }
    if (!io(out, &bad, 4, true))
      return 5;
  }
  return 0;
}
static void selftest(void) {
  SECURITY_ATTRIBUTES sa = {sizeof(sa), NULL, TRUE};
  HANDLE input, send, receive, output;
  if (!CreatePipe(&input, &send, &sa, 0) ||
      !CreatePipe(&receive, &output, &sa, 0))
    fail("pipes");
  SetHandleInformation(send, HANDLE_FLAG_INHERIT, 0);
  SetHandleInformation(receive, HANDLE_FLAG_INHERIT, 0);
  char exe[MAX_PATH], cmd[MAX_PATH + 32];
  GetModuleFileNameA(NULL, exe, sizeof(exe));
  snprintf(cmd, sizeof(cmd), "\"%s\" --child", exe);
  STARTUPINFOA si = {.cb = sizeof(si),
                     .dwFlags = STARTF_USESTDHANDLES,
                     .hStdInput = input,
                     .hStdOutput = output,
                     .hStdError = GetStdHandle(STD_ERROR_HANDLE)};
  PROCESS_INFORMATION pi;
  if (!CreateProcessA(NULL, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi))
    fail("create child");
  CloseHandle(input);
  CloseHandle(output);
  struct state s = {.magic = 0x87323031, .pid = pi.dwProcessId, .count = 1};
  if (!io(receive, &s.original, 4, false))
    fail("child startup");
  s.calls[0] = s.original + 256 + 4;
  read_mem(pi.hProcess, s.calls[0], s.saved[0], 5);
  HANDLE p = open_target(&s, false);
  install_image(p, &s, pattern_memory,
                (size_t)(pattern_memory_end - pattern_memory), 16);
  for (unsigned i = 0; i < 3; ++i) {
    set_mode(p, &s, i == 1);
    uint8_t command = 1;
    unsigned bad = 0;
    if (!io(send, &command, 1, true) || !io(receive, &bad, 4, false) || bad)
      fail("remote numerical parity");
    status(p, &s);
  }
  uint32_t values[4];
  read_mem(p, s.control, values, sizeof(values));
  if (values[1] != 10000 || values[2] || values[3] != 20000)
    fail("remote mode counters");
  patch_calls(p, &s, false);
  uint8_t command = 1;
  unsigned bad = 0;
  if (!io(send, &command, 1, true) || !io(receive, &bad, 4, false) || bad)
    fail("restored calls");
  command = 0;
  io(send, &command, 1, true);
  if (WaitForSingleObject(pi.hProcess, 10000) != WAIT_OBJECT_0)
    fail("child exit");
  DWORD exit_code;
  GetExitCodeProcess(pi.hProcess, &exit_code);
  if (exit_code)
    fail("child exit status");
  CloseHandle(p);
  CloseHandle(pi.hProcess);
  CloseHandle(pi.hThread);
  CloseHandle(send);
  CloseHandle(receive);
  puts("PASS remote publication, suspended patching, A/B switching, numerical "
       "parity and restore");
}
int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IONBF, 0);
  atexit(thaw);
  if (argc == 2 && !strcmp(argv[1], "--child"))
    return child();
  if (argc == 2 && !strcmp(argv[1], "--selftest")) {
    selftest();
    return 0;
  }
  if (argc != 3) {
    fprintf(stderr, "Usage: live-test --selftest | "
                    "install|on|off|status|restore state-file\n");
    return 2;
  }
  if (!strcmp(argv[1], "install")) {
    game_install(argv[2]);
    return 0;
  }
  struct state s = load(argv[2]);
  HANDLE p = open_target(&s, true);
  if (!strcmp(argv[1], "on") || !strcmp(argv[1], "off"))
    set_mode(p, &s, !strcmp(argv[1], "on"));
  else if (!strcmp(argv[1], "restore")) {
    set_mode(p, &s, false);
    patch_calls(p, &s, false);
  } else if (strcmp(argv[1], "status"))
    fail("unknown command");
  status(p, &s);
  CloseHandle(p);
  return 0;
}
