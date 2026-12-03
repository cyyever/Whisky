/* Validate QPC against the unchanged NT syscall, including concurrent signal
 * delivery. Timing results are diagnostic, never pass/fail thresholds. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <xmmintrin.h>

static LONG (WINAPI *ntqpc)(LARGE_INTEGER *, LARGE_INTEGER *);
static BOOL (WINAPI *rtlqpc)(LARGE_INTEGER *);
static LONG failures, stopping, apcs;
static DWORD tls_index;
static LARGE_INTEGER frequency;

#define CHECK(c, ...) do { if (!(c)) { \
    if (InterlockedIncrement(&failures) < 10) { printf(__VA_ARGS__); puts(""); } \
} } while (0)

static unsigned short get_cw(void)
{
    unsigned short value;
    __asm__ volatile("fnstcw %0" : "=m"(value));
    return value;
}

static void set_cw(unsigned short value)
{
    __asm__ volatile("fldcw %0" : : "m"(value));
}

static void CALLBACK timer_apc(ULONG_PTR value)
{
    LARGE_INTEGER before, now, after;
    ntqpc(&before, NULL);
    CHECK(QueryPerformanceCounter(&now), "APC QPC failed");
    ntqpc(&after, NULL);
    CHECK(before.QuadPart <= now.QuadPart && now.QuadPart <= after.QuadPart,
          "APC clock disagrees with NT clock");
    CHECK((ULONG_PTR)TlsGetValue(tls_index) == value, "APC TLS corrupted");
    InterlockedIncrement(&apcs);
}

static DWORD WINAPI worker(void *arg)
{
    LARGE_INTEGER before, value, after, prev = {0};
    unsigned short cw = get_cw(), requested_cw = (cw & ~0x0c00) | 0x0800;
    unsigned mxcsr = _mm_getcsr(), requested_mxcsr = (mxcsr & ~0x6000) | 0x4000;
    uint64_t calls = 0;
    CHECK(TlsSetValue(tls_index, arg), "TlsSetValue failed");
    set_cw(requested_cw);
    _mm_setcsr(requested_mxcsr);
    while (!InterlockedCompareExchange(&stopping, 0, 0))
    {
        ntqpc(&before, NULL);
        for (unsigned i = 0; i < 32; ++i)
        {
            SetLastError(0x1234abcd);
            CHECK(QueryPerformanceCounter(&value), "QPC failed");
            CHECK(GetLastError() == 0x1234abcd, "QPC changed last error");
            CHECK(value.QuadPart >= prev.QuadPart, "QPC went backwards");
            CHECK(value.QuadPart >= before.QuadPart, "QPC precedes NT clock");
            prev = value;
            ++calls;
        }
        ntqpc(&after, NULL);
        CHECK(value.QuadPart <= after.QuadPart, "QPC exceeds NT clock");
        CHECK(get_cw() == requested_cw, "QPC changed x87 control word");
        CHECK((_mm_getcsr() & ~0x3f) == (requested_mxcsr & ~0x3f), "QPC changed MXCSR control");
        CHECK(TlsGetValue(tls_index) == arg, "QPC corrupted TLS");
        SleepEx(0, TRUE);
    }
    set_cw(cw);
    _mm_setcsr(mxcsr);
    printf("worker=%llu calls=%llu\n", (unsigned long long)(ULONG_PTR)arg,
           (unsigned long long)calls);
    CHECK(calls > 0, "worker made no calls");
    return 0;
}

static void benchmark(void)
{
    LARGE_INTEGER start, end, value;
    uint64_t checksum = 0;
    for (unsigned round = 0; round < 3; ++round)
        for (unsigned mode = 0; mode < 3; ++mode)
        {
            ntqpc(&start, NULL);
            for (unsigned i = 0; i < 1000000; ++i)
            {
                if (!mode) QueryPerformanceCounter(&value);
                else if (mode == 1) rtlqpc(&value);
                else ntqpc(&value, NULL);
                checksum += value.QuadPart;
            }
            ntqpc(&end, NULL);
            printf("round=%u %s ns=%.2f checksum=%llu\n", round,
                   mode == 0 ? "QPC" : mode == 1 ? "RtlQPC" : "NtQPC",
                   (end.QuadPart - start.QuadPart) * 1000.0 / frequency.QuadPart,
                   (unsigned long long)checksum);
        }
}

struct shared_clock { LARGE_INTEGER counter, frequency; };

static int child(const char *base)
{
    char name[100];
    HANDLE mapping = OpenFileMappingA(FILE_MAP_ALL_ACCESS, FALSE, base);
    struct shared_clock *clock;
    HANDLE ready, done;
    if (!mapping) return 2;
    clock = MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(*clock));
    snprintf(name, sizeof(name), "%s-ready", base);
    ready = OpenEventA(SYNCHRONIZE, FALSE, name);
    snprintf(name, sizeof(name), "%s-done", base);
    done = OpenEventA(EVENT_MODIFY_STATE, FALSE, name);
    if (!clock || !ready || !done) return 2;
    for (unsigned i = 0; i < 256; ++i)
    {
        if (WaitForSingleObject(ready, 10000) != WAIT_OBJECT_0) return 2;
        if (!QueryPerformanceFrequency(&clock->frequency) ||
            !QueryPerformanceCounter(&clock->counter) || !SetEvent(done)) return 2;
    }
    UnmapViewOfFile(clock);
    CloseHandle(mapping);
    CloseHandle(ready);
    CloseHandle(done);
    return 0;
}

static void cross_process(void)
{
    char base[64], name[100], exe[MAX_PATH], cmd[MAX_PATH + 100];
    HANDLE mapping, ready, done;
    struct shared_clock *clock;
    STARTUPINFOA startup = {.cb = sizeof(startup)};
    PROCESS_INFORMATION process;
    DWORD exit_code;
    LARGE_INTEGER before, after;
    snprintf(base, sizeof(base), "whisky-qpc-%lu", GetCurrentProcessId());
    mapping = CreateFileMappingA(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0,
                                sizeof(*clock), base);
    CHECK(mapping != NULL, "CreateFileMapping failed");
    if (!mapping) return;
    clock = MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(*clock));
    snprintf(name, sizeof(name), "%s-ready", base);
    ready = CreateEventA(NULL, FALSE, FALSE, name);
    snprintf(name, sizeof(name), "%s-done", base);
    done = CreateEventA(NULL, FALSE, FALSE, name);
    CHECK(clock && ready && done, "cross-process setup failed");
    if (!clock || !ready || !done) ExitProcess(2);
    GetModuleFileNameA(NULL, exe, sizeof(exe));
    snprintf(cmd, sizeof(cmd), "\"%s\" --child %s", exe, base);
    if (!CreateProcessA(NULL, cmd, NULL, NULL, FALSE, 0, NULL, NULL, &startup, &process))
    {
        CHECK(FALSE, "CreateProcess failed: %lu", GetLastError());
        goto cleanup;
    }
    for (unsigned i = 0; i < 256; ++i)
    {
        ntqpc(&before, NULL);
        CHECK(SetEvent(ready), "SetEvent failed");
        DWORD wait = WaitForSingleObject(done, 10000);
        CHECK(wait == WAIT_OBJECT_0, "child response timed out");
        if (wait != WAIT_OBJECT_0) break;
        ntqpc(&after, NULL);
        CHECK(before.QuadPart <= clock->counter.QuadPart && clock->counter.QuadPart <= after.QuadPart,
              "child clock disagrees with parent's NT clock");
        CHECK(clock->frequency.QuadPart == frequency.QuadPart, "child frequency differs");
    }
    if (WaitForSingleObject(process.hProcess, 10000) != WAIT_OBJECT_0)
    {
        CHECK(FALSE, "child did not exit");
        TerminateProcess(process.hProcess, 2);
    }
    CHECK(GetExitCodeProcess(process.hProcess, &exit_code) && !exit_code, "child failed");
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
cleanup:
    UnmapViewOfFile(clock);
    CloseHandle(mapping);
    CloseHandle(ready);
    CloseHandle(done);
}

int main(int argc, char **argv)
{
    HMODULE ntdll = GetModuleHandleA("ntdll");
    const BOOL *fast_enabled = (void *)GetProcAddress(ntdll, "__wine_qpc_fast");
    HANDLE threads[4];
    LARGE_INTEGER nt_frequency, before, after;
    ntqpc = (void *)GetProcAddress(ntdll, "NtQueryPerformanceCounter");
    rtlqpc = (void *)GetProcAddress(ntdll, "RtlQueryPerformanceCounter");
    if (!ntqpc || !rtlqpc) return 2;
    if (argc == 3 && !strcmp(argv[1], "--child")) return child(argv[2]);
    CHECK(QueryPerformanceFrequency(&frequency) && frequency.QuadPart > 0, "invalid QPF");
    CHECK(!ntqpc(&before, &nt_frequency), "NtQPC failed");
    CHECK(frequency.QuadPart == nt_frequency.QuadPart, "QPF differs from NtQPC frequency");
    printf("bits=%zu frequency=%lld\n", sizeof(void *) * 8, frequency.QuadPart);
    printf("fast_path=%s\n", !fast_enabled ? "unavailable" : *fast_enabled ? "enabled" : "disabled");
    benchmark();
    cross_process();
    tls_index = TlsAlloc();
    CHECK(tls_index != TLS_OUT_OF_INDEXES, "TlsAlloc failed");
    for (ULONG_PTR i = 0; i < 4; ++i)
    {
        threads[i] = CreateThread(NULL, 0, worker, (void *)(i + 1), 0, NULL);
        CHECK(threads[i] != NULL, "CreateThread failed");
        if (!threads[i]) ExitProcess(2);
    }
    for (unsigned i = 0; i < 1000; ++i)
    {
        CONTEXT context = {.ContextFlags = CONTEXT_FULL};
        HANDLE thread = threads[i % 4];
        CHECK(QueueUserAPC(timer_apc, thread, i % 4 + 1), "QueueUserAPC failed");
        if (SuspendThread(thread) == (DWORD)-1) CHECK(FALSE, "SuspendThread failed");
        else
        {
            BOOL result = GetThreadContext(thread, &context);
            DWORD resumed = ResumeThread(thread);
            CHECK(result, "GetThreadContext failed");
            CHECK(resumed != (DWORD)-1, "ResumeThread failed");
        }
        Sleep(1);
    }
    /* Allow the last queued APC to be serviced before ending the workers. */
    for (unsigned i = 0; i < 1000 && InterlockedCompareExchange(&apcs, 0, 0) < 1000; ++i)
        Sleep(1);
    InterlockedExchange(&stopping, 1);
    CHECK(WaitForMultipleObjects(4, threads, TRUE, 10000) == WAIT_OBJECT_0, "workers hung");
    CHECK(apcs == 1000, "APCs lost: %ld/1000", apcs);
    for (unsigned i = 0; i < 4; ++i) CloseHandle(threads[i]);
    TlsFree(tls_index);
    QueryPerformanceCounter(&before);
    Sleep(250);
    QueryPerformanceCounter(&after);
    CHECK(after.QuadPart - before.QuadPart >= frequency.QuadPart * 24 / 100,
          "QPC failed to include Sleep interval");
    printf("failures=%ld apcs=%ld suspend/context/resume=1000 cross-process=256\n", failures, apcs);
    return failures ? 1 : 0;
}
