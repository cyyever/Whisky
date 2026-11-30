/* Exercise CoreAudio workgroup cleanup on normal and forced Wine thread exit. */
#define COBJMACROS
#include <windows.h>
#include <initguid.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <tlhelp32.h>
#include <stdio.h>
#include <string.h>

static HANDLE ready;
static const char *mode;

static HANDLE find_audio_timer(void)
{
    typedef HRESULT (WINAPI *get_description_fn)(HANDLE, PWSTR *);
    get_description_fn get_description = (get_description_fn)GetProcAddress(
        GetModuleHandleW(L"kernel32.dll"), "GetThreadDescription");
    THREADENTRY32 entry = {.dwSize = sizeof(entry)};
    HANDLE snapshot, found = NULL;
    if (!get_description) return NULL;
    snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
    if (snapshot == INVALID_HANDLE_VALUE) return NULL;
    if (Thread32First(snapshot, &entry)) do
    {
        HANDLE thread;
        WCHAR *name = NULL;
        if (entry.th32OwnerProcessID != GetCurrentProcessId()) continue;
        thread = OpenThread(THREAD_QUERY_LIMITED_INFORMATION | THREAD_TERMINATE | SYNCHRONIZE,
                            FALSE, entry.th32ThreadID);
        if (!thread) continue;
        if (SUCCEEDED(get_description(thread, &name)) && name && !wcscmp(name, L"audio_client_timer"))
            found = thread;
        LocalFree(name);
        if (found) break;
        CloseHandle(thread);
    } while (Thread32Next(snapshot, &entry));
    CloseHandle(snapshot);
    return found;
}

static DWORD WINAPI render(void *unused)
{
    IMMDeviceEnumerator *enumerator = NULL;
    IMMDevice *device = NULL;
    IAudioClient *client = NULL;
    IAudioRenderClient *renderer = NULL;
    WAVEFORMATEX *format = NULL;
    HANDLE event = NULL;
    UINT32 capacity, padding;
    HRESULT hr;
    DWORD result = 1;

    (void)unused;

#define CHECK(call) do { \
    hr = (call); \
    if (FAILED(hr)) { \
        fprintf(stderr, "%s failed: %#lx\n", #call, (unsigned long)hr); \
        goto done; \
    } \
} while (0)

    CHECK(CoInitializeEx(NULL, COINIT_MULTITHREADED));
    CHECK(CoCreateInstance(&CLSID_MMDeviceEnumerator, NULL, CLSCTX_INPROC_SERVER,
        &IID_IMMDeviceEnumerator, (void **)&enumerator));
    CHECK(IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eConsole, &device));
    CHECK(IMMDevice_Activate(device, &IID_IAudioClient, CLSCTX_INPROC_SERVER, NULL, (void **)&client));
    CHECK(IAudioClient_GetMixFormat(client, &format));
    CHECK(IAudioClient_Initialize(client, AUDCLNT_SHAREMODE_SHARED,
        AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 300000, 0, format, NULL));
    event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!event) goto done;
    CHECK(IAudioClient_SetEventHandle(client, event));
    CHECK(IAudioClient_GetBufferSize(client, &capacity));
    CHECK(IAudioClient_GetService(client, &IID_IAudioRenderClient, (void **)&renderer));
    CHECK(IAudioClient_Start(client));

    /* Both timer and producer must run after Start, when the HAL workgroup exists. */
    for (unsigned int i = 0; i < 24; ++i)
    {
        BYTE *buffer;
        if (WaitForSingleObject(event, 2000) != WAIT_OBJECT_0)
        {
            fprintf(stderr, "audio event timed out\n");
            goto done;
        }
        CHECK(IAudioClient_GetCurrentPadding(client, &padding));
        if (padding == capacity) continue;
        CHECK(IAudioRenderClient_GetBuffer(renderer, capacity - padding, &buffer));
        CHECK(IAudioRenderClient_ReleaseBuffer(renderer, capacity - padding, AUDCLNT_BUFFERFLAGS_SILENT));
    }
    printf("AUDIO_READY mode=%s\n", mode);
    fflush(stdout);
    if (!strcmp(mode, "process-exit")) ExitProcess(37);
    if (!strcmp(mode, "terminate-thread"))
    {
        SetEvent(ready);
        Sleep(INFINITE);
    }
    if (!strcmp(mode, "terminate-timer"))
    {
        HANDLE timer = find_audio_timer();
        if (!timer) goto done;
        BOOL terminated = TerminateThread(timer, 0);
        DWORD wait = terminated ? WaitForSingleObject(timer, 2000) : WAIT_FAILED;
        CloseHandle(timer);
        if (wait != WAIT_OBJECT_0) goto done;
        /* Wine's handle signals before native pthread cleanup completes. Give
         * the host runner time to verify that the native timer really exited. */
        printf("TIMER_TERMINATED\n");
        fflush(stdout);
        Sleep(5000);
    }
    CHECK(IAudioClient_Stop(client));
    result = 0;

done:
    if (renderer) IAudioRenderClient_Release(renderer);
    if (client) IAudioClient_Release(client);
    if (event) CloseHandle(event);
    if (format) CoTaskMemFree(format);
    if (device) IMMDevice_Release(device);
    if (enumerator) IMMDeviceEnumerator_Release(enumerator);
    CoUninitialize();
    return result;
}

int main(int argc, char **argv)
{
    HANDLE thread;
    DWORD result;
    mode = argc > 1 ? argv[1] : "normal";
    if (strcmp(mode, "normal") && strcmp(mode, "process-exit") &&
        strcmp(mode, "terminate-thread") && strcmp(mode, "terminate-timer"))
        return 2;
    ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (!ready) return 1;
    thread = CreateThread(NULL, 0, render, NULL, 0, NULL);
    if (!thread) return 1;
    if (!strcmp(mode, "terminate-thread"))
    {
        HANDLE events[] = {ready, thread};
        if (WaitForMultipleObjects(2, events, FALSE, 10000) != WAIT_OBJECT_0) return 1;
        if (!TerminateThread(thread, 0)) return 1;
    }
    if (WaitForSingleObject(thread, 10000) != WAIT_OBJECT_0) return 1;
    if (!GetExitCodeThread(thread, &result)) return 1;
    CloseHandle(thread);
    CloseHandle(ready);
    if (!strcmp(mode, "terminate-thread")) ExitProcess(37);
    return result;
}
