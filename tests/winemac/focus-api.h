/* Host-test substitutes for the Win32 calls used by the real focus handlers. */
#pragma once
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef void *HWND;
typedef unsigned DWORD;
typedef bool BOOL;
#define TRUE true
#define FALSE false
#define TRACE(...) ((void)0)
typedef struct {
    struct { uint64_t serial; } app_focus;
} macdrv_event;
void macdrv_UpdateClipboard(void);
BOOL can_window_become_foreground(HWND hwnd);
HWND NtUserGetForegroundWindow(void);
HWND NtUserGetDesktopWindow(void);
void NtUserSetForegroundWindowInternal(HWND hwnd);
void NtUserClipCursor(void *rect);
DWORD NtUserGetWindowThread(HWND hwnd, DWORD *pid);
DWORD GetCurrentProcessId(void);
void macdrv_app_activated(const macdrv_event *event);
void macdrv_app_deactivated(const macdrv_event *event);
#ifdef __cplusplus
}
#endif
