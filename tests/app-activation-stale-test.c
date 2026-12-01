/* A delayed GUI thread must not replay deactivation after focus has returned.
 * Run under Wine, focus the window, switch to a native app, then focus it again.
 * The worker deliberately stops pumping during that round trip. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>

static HANDLE pause_worker, resume_worker, worker_paused, worker_drained, stop_worker;
static HANDLE activation_changed;
static int armed, lost, restored;
static HWND main_window;

static LRESULT CALLBACK wndproc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
    if (message == WM_ACTIVATEAPP)
        printf("WM_ACTIVATEAPP thread=%lu active=%u armed=%d\n",
               GetCurrentThreadId(), (unsigned int)wparam, window == main_window && armed);
    if (window == main_window && message == WM_ACTIVATEAPP && armed)
    {
        if (!wparam)
        {
            lost = 1;
            puts("DEACTIVATED");
        }
        else if (lost)
        {
            restored = 1;
            puts("ACTIVATED");
        }
    }
    /* A sent activation message may run inside MsgWaitForMultipleObjectsEx
     * without leaving a queued message to wake that wait. Signal explicitly
     * so the outer loop rechecks the foreground and worker handshake. */
    if (window == main_window && message == WM_ACTIVATEAPP && activation_changed)
        SetEvent(activation_changed);
    return DefWindowProcA(window, message, wparam, lparam);
}

static DWORD WINAPI worker(void *unused)
{
    HANDLE events[2] = {stop_worker, pause_worker};
    (void)unused;
    HWND window = CreateWindowExA(0, "staleactivation", "hidden-worker", WS_OVERLAPPEDWINDOW,
                                 0, 0, 100, 100, NULL, NULL, GetModuleHandleA(NULL), NULL);
    if (!window) return 1;
    for (;;)
    {
        MSG message;
        DWORD wait = MsgWaitForMultipleObjectsEx(2, events, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (wait == WAIT_OBJECT_0) break;
        if (wait == WAIT_OBJECT_0 + 1)
        {
            HANDLE resume[2] = {stop_worker, resume_worker};
            SetEvent(worker_paused);
            /* Do not pump GUI messages until the main thread has observed
             * activation and explicitly releases this queue. */
            if (WaitForMultipleObjects(2, resume, FALSE, INFINITE) != WAIT_OBJECT_0 + 1) break;
            puts("WORKER_RESUMED");
            while (PeekMessageA(&message, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&message);
            puts("WORKER_DRAINED");
            SetEvent(worker_drained);
        }
        else if (wait == WAIT_OBJECT_0 + 2)
        {
            while (PeekMessageA(&message, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&message);
        }
        else return 2;
    }
    DestroyWindow(window);
    return 0;
}

int main(void)
{
    WNDCLASSA wc = {0};
    HANDLE thread;
    DWORD start;
    int result = 2, paused = 0, resumed = 0;
    setvbuf(stdout, NULL, _IONBF, 0);
    puts("START");
    wc.lpfnWndProc = wndproc;
    wc.hInstance = GetModuleHandleA(NULL);
    wc.lpszClassName = "staleactivation";
    wc.hCursor = LoadCursorA(NULL, (LPCSTR)IDC_ARROW);
    if (!RegisterClassA(&wc)) return 2;
    pause_worker = CreateEventA(NULL, FALSE, FALSE, NULL);
    resume_worker = CreateEventA(NULL, TRUE, FALSE, NULL);
    worker_paused = CreateEventA(NULL, TRUE, FALSE, NULL);
    worker_drained = CreateEventA(NULL, TRUE, FALSE, NULL);
    stop_worker = CreateEventA(NULL, TRUE, FALSE, NULL);
    activation_changed = CreateEventA(NULL, FALSE, FALSE, NULL);
    if (!pause_worker || !resume_worker || !worker_paused || !worker_drained || !stop_worker ||
        !activation_changed) return 2;
    main_window = CreateWindowExA(0, wc.lpszClassName, "activation-stale-event",
                                 WS_OVERLAPPEDWINDOW | WS_VISIBLE, 120, 100, 480, 240,
                                 NULL, NULL, wc.hInstance, NULL);
    if (!main_window) return 2;
    thread = CreateThread(NULL, 0, worker, NULL, 0, NULL);
    if (!thread) return 2;
    puts("READY");
    start = GetTickCount();
    while (GetTickCount() - start < 45000)
    {
        HANDLE pending[2] = {activation_changed};
        DWORD count = 1, elapsed;
        MSG message;
        while (PeekMessageA(&message, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&message);
        if (!paused && GetForegroundWindow() == main_window)
        {
            SetEvent(pause_worker);
            paused = 1;
        }
        if (!armed && WaitForSingleObject(worker_paused, 0) == WAIT_OBJECT_0)
        {
            armed = 1;
            puts("ARMED");
        }
        if (armed && lost && restored && !resumed && GetForegroundWindow() == main_window)
        {
            resumed = 1;
            puts("FOCUS_RESTORED");
            SetEvent(resume_worker);
        }
        /* Observe the foreground after the worker's queue has drained. Checking
         * before the acknowledgement could race with the stale event handler. */
        if (resumed && WaitForSingleObject(worker_drained, 0) == WAIT_OBJECT_0)
        {
            HWND foreground = GetForegroundWindow();
            if (foreground != main_window)
            {
                printf("FAIL stale deactivation stole focus: foreground=%p expected=%p\n",
                       foreground, main_window);
                result = 1;
            }
            else
            {
                puts("PASS delayed GUI thread did not undo activation");
                result = 0;
            }
            break;
        }
        /* Time limits only diagnose an incomplete test. Progress is driven by
         * WM_ACTIVATEAPP and the worker's acknowledgements, never by a delay. */
        if (!armed) pending[count++] = worker_paused;
        else if (resumed) pending[count++] = worker_drained;
        elapsed = GetTickCount() - start;
        if (elapsed >= 45000) break;
        if (MsgWaitForMultipleObjectsEx(count, pending, 45000 - elapsed,
                                        QS_ALLINPUT, MWMO_INPUTAVAILABLE) == WAIT_FAILED)
            break;
    }
    if (result == 2) puts("INCOMPLETE focus round trip was not observed");
    SetEvent(stop_worker);
    start = GetTickCount();
    while (WaitForSingleObject(thread, 0) == WAIT_TIMEOUT && GetTickCount() - start < 3000)
    {
        MSG message;
        while (PeekMessageA(&message, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&message);
        DWORD elapsed = GetTickCount() - start;
        if (elapsed >= 3000) break;
        MsgWaitForMultipleObjectsEx(1, &thread, 3000 - elapsed, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    }
    if (WaitForSingleObject(thread, 0) != WAIT_OBJECT_0)
    {
        puts("INCOMPLETE worker did not exit");
        return 2;
    }
    DestroyWindow(main_window);
    CloseHandle(thread);
    CloseHandle(pause_worker);
    CloseHandle(resume_worker);
    CloseHandle(worker_paused);
    CloseHandle(worker_drained);
    CloseHandle(stop_worker);
    CloseHandle(activation_changed);
    return result;
}
