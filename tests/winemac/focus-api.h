/* Host-test substitutes for the Win32 calls used by the real focus handlers. */
#pragma once
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef void *HWND;
typedef unsigned DWORD;
typedef unsigned UINT;
typedef uintptr_t WPARAM;
typedef intptr_t LPARAM;
typedef bool BOOL;
#define TRUE true
#define FALSE false
#define WM_CANCELMODE 0x001f
#define GWL_STYLE (-16)
#define WS_MINIMIZE 0x20000000u
#define TRACE(...) ((void)0)
typedef struct {
    void *window;
    union {
        struct { uint64_t serial; } app_focus;
        struct { uint64_t serial; } window_lost_focus;
        struct {
            unsigned long serial;
            uint64_t focus_serial;
            void *tried_windows;
        } window_got_focus;
    };
} macdrv_event;
void macdrv_UpdateClipboard(void);
void macdrv_window_rejected_focus(const macdrv_event *event);
BOOL can_window_become_foreground(HWND hwnd);
HWND NtUserGetForegroundWindow(void);
HWND NtUserGetDesktopWindow(void);
void NtUserSetForegroundWindowInternal(HWND hwnd);
void NtUserClipCursor(void *rect);
DWORD NtUserGetWindowThread(HWND hwnd, DWORD *pid);
DWORD GetCurrentProcessId(void);
unsigned int NtUserGetWindowLongW(HWND hwnd, int index);
intptr_t send_message(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam);
void macdrv_window_got_focus(HWND hwnd, const macdrv_event *event);
void macdrv_window_lost_focus(HWND hwnd, const macdrv_event *event);
void macdrv_app_activated(const macdrv_event *event);
void macdrv_app_deactivated(const macdrv_event *event);
#ifdef __cplusplus
}
#endif
