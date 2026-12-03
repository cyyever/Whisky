/* Single-step through real QPC calls in a debugged child, without changing
 * any executable or patching instructions. Bound the test to avoid hangs. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <string.h>

static int child(void)
{
    LARGE_INTEGER before, value, after;
    LONG (WINAPI *ntqpc)(LARGE_INTEGER *, LARGE_INTEGER *);
    ntqpc = (void *)GetProcAddress(GetModuleHandleA("ntdll"), "NtQueryPerformanceCounter");
    if (!ntqpc || ntqpc(&before, NULL)) return 2;
    QueryPerformanceCounter(&value); /* resolve imports before stepping */
    for (unsigned i = 0; i < 10; ++i)
    {
        DebugBreak();
        if (!QueryPerformanceCounter(&value) || value.QuadPart < before.QuadPart) return 3;
        DebugBreak();
        before = value;
    }
    if (ntqpc(&after, NULL) || value.QuadPart > after.QuadPart) return 4;
    return 0;
}

int main(int argc, char **argv)
{
    char exe[MAX_PATH], cmd[MAX_PATH + 32];
    STARTUPINFOA startup = {.cb = sizeof(startup)};
    PROCESS_INFORMATION process;
    DEBUG_EVENT event;
    DWORD breakpoints = 0, steps = 0, status;
    BOOL stepping = FALSE, failed = FALSE, exited = FALSE;
    ULONGLONG deadline;

    if (argc == 2 && !strcmp(argv[1], "--child")) return child();
    GetModuleFileNameA(NULL, exe, sizeof(exe));
    snprintf(cmd, sizeof(cmd), "\"%s\" --child", exe);
    if (!CreateProcessA(NULL, cmd, NULL, NULL, FALSE, DEBUG_ONLY_THIS_PROCESS,
                        NULL, NULL, &startup, &process))
    {
        printf("FAIL: CreateProcess error=%lu\n", GetLastError());
        return 1;
    }
    deadline = GetTickCount64() + 30000;
    while (!failed && !exited && GetTickCount64() < deadline)
    {
        if (!WaitForDebugEvent(&event, 1000))
        {
            if (GetLastError() == ERROR_SEM_TIMEOUT) continue;
            printf("FAIL: WaitForDebugEvent error=%lu\n", GetLastError());
            failed = TRUE;
            break;
        }
        status = DBG_CONTINUE;
        switch (event.dwDebugEventCode)
        {
        case CREATE_PROCESS_DEBUG_EVENT:
            if (event.u.CreateProcessInfo.hFile) CloseHandle(event.u.CreateProcessInfo.hFile);
            break;
        case CREATE_THREAD_DEBUG_EVENT:
            CloseHandle(event.u.CreateThread.hThread);
            break;
        case LOAD_DLL_DEBUG_EVENT:
            if (event.u.LoadDll.hFile) CloseHandle(event.u.LoadDll.hFile);
            break;
        case EXCEPTION_DEBUG_EVENT:
        {
            DWORD code = event.u.Exception.ExceptionRecord.ExceptionCode;
            CONTEXT context = {.ContextFlags = CONTEXT_CONTROL};
            if (code == EXCEPTION_BREAKPOINT)
            {
                ++breakpoints;
                if (breakpoints == 1) break; /* loader breakpoint */
                stepping = !(breakpoints % 2);
            }
            else if (code == EXCEPTION_SINGLE_STEP && stepping)
            {
                if (++steps > 20000) failed = TRUE;
            }
            else
            {
                printf("FAIL: unexpected exception=%08lx address=%p first_chance=%lu\n",
                       code, event.u.Exception.ExceptionRecord.ExceptionAddress,
                       event.u.Exception.dwFirstChance);
                failed = TRUE;
                status = DBG_EXCEPTION_NOT_HANDLED;
                break;
            }
            if (event.dwThreadId != process.dwThreadId ||
                !GetThreadContext(process.hThread, &context))
            {
                printf("FAIL: GetThreadContext error=%lu\n", GetLastError());
                failed = TRUE;
                break;
            }
            if (stepping) context.EFlags |= 0x100;
            else context.EFlags &= ~0x100;
            if (!SetThreadContext(process.hThread, &context))
            {
                printf("FAIL: SetThreadContext error=%lu\n", GetLastError());
                failed = TRUE;
            }
            break;
        }
        case EXIT_PROCESS_DEBUG_EVENT:
            printf("child_exit=%lu breakpoints=%lu steps=%lu\n",
                   event.u.ExitProcess.dwExitCode, breakpoints, steps);
            failed |= event.u.ExitProcess.dwExitCode != 0 || breakpoints != 21 || steps < 10 || stepping;
            exited = TRUE;
            break;
        }
        if (!ContinueDebugEvent(event.dwProcessId, event.dwThreadId, status))
        {
            printf("FAIL: ContinueDebugEvent error=%lu\n", GetLastError());
            failed = TRUE;
        }
    }
    if (!exited)
    {
        printf("FAIL: debug session incomplete, breakpoints=%lu steps=%lu\n", breakpoints, steps);
        failed = TRUE;
        TerminateProcess(process.hProcess, 1);
    }
    CloseHandle(process.hThread);
    CloseHandle(process.hProcess);
    printf("debugger=%s bits=%zu\n", failed ? "FAIL" : "PASS", sizeof(void *) * 8);
    return failed ? 1 : 0;
}
