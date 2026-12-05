/*
 * macos-window-occlusion-test.c — Regression test for macOS window occlusion
 * propagation (winemac.drv + dwmapi DWMWA_CLOAKED + EVENT_OBJECT_CLOAKED/UNCLOAKED)
 * and Mullion DXGI/D3D11 occluded swapchain handling + minimize/restore safety.
 */
#define COBJMACROS
#include <windows.h>
#include <dwmapi.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <stdio.h>

#ifndef EVENT_OBJECT_CLOAKED
#define EVENT_OBJECT_CLOAKED 0x8017
#endif
#ifndef EVENT_OBJECT_UNCLOAKED
#define EVENT_OBJECT_UNCLOAKED 0x8018
#endif
#ifndef DWM_CLOAKED_SHELL
#define DWM_CLOAKED_SHELL 0x00000002
#endif

static HWND g_target_hwnd = NULL;
static volatile int g_cloaked_count = 0;
static volatile int g_uncloaked_count = 0;

static void CALLBACK
on_win_event(
    HWINEVENTHOOK hook, DWORD event, HWND hwnd, LONG id_object, LONG id_child,
    DWORD event_thread, DWORD event_time)
{
    (void)hook;
    (void)id_object;
    (void)id_child;
    (void)event_thread;
    (void)event_time;
    if (hwnd != g_target_hwnd)
        return;
    if (event == EVENT_OBJECT_CLOAKED)
        g_cloaked_count++;
    else if (event == EVENT_OBJECT_UNCLOAKED)
        g_uncloaked_count++;
}

static LRESULT CALLBACK
test_wnd_proc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp)
{
    if (msg == WM_PAINT) {
        PAINTSTRUCT ps = {};
        HDC dc = BeginPaint(hwnd, &ps);
        RECT r = {};
        GetClientRect(hwnd, &r);
        FillRect(dc, &r, (HBRUSH)GetStockObject(BLACK_BRUSH));
        EndPaint(hwnd, &ps);
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static void
pump_messages_once(void)
{
    MSG msg = {};
    while (PeekMessageW(&msg, NULL, 0, 0, PM_REMOVE)) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
}

static BOOL
wait_for_cloaked_state(HWND hwnd, BOOL expect_cloaked, DWORD timeout_ms, DWORD *out_cloaked)
{
    ULONGLONG start = GetTickCount64();
    for (;;) {
        pump_messages_once();
        DWORD cloaked = 0;
        HRESULT hr = DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, &cloaked, sizeof(cloaked));
        if (out_cloaked)
            *out_cloaked = cloaked;
        if (SUCCEEDED(hr) && ((cloaked != 0) == (expect_cloaked != FALSE)))
            return TRUE;
        if (GetTickCount64() - start >= timeout_ms)
            return FALSE;
        Sleep(10);
    }
}

int
main(void)
{
    WNDCLASSW wc = {};
    wc.lpfnWndProc = test_wnd_proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
    wc.lpszClassName = L"FlagonOcclusionRegTest";
    if (!RegisterClassW(&wc)) {
        fprintf(stderr, "FAIL: RegisterClassW err=%lu\n", GetLastError());
        return 1;
    }

    HWINEVENTHOOK hook = SetWinEventHook(
        EVENT_OBJECT_CLOAKED, EVENT_OBJECT_UNCLOAKED,
        NULL, on_win_event, GetCurrentProcessId(), 0, WINEVENT_OUTOFCONTEXT);
    if (!hook) {
        fprintf(stderr, "FAIL: SetWinEventHook err=%lu\n", GetLastError());
        return 1;
    }

    /* Topmost target window so desktop windows behind the test runner never interfere. */
    HWND hwnd_target = CreateWindowExW(
        WS_EX_TOPMOST, wc.lpszClassName, L"Flagon Occlusion Target",
        WS_POPUP | WS_VISIBLE,
        240, 240, 300, 200, NULL, NULL, wc.hInstance, NULL);
    HWND hwnd_blt = CreateWindowExW(
        WS_EX_TOPMOST, wc.lpszClassName, L"Flagon Occlusion BitBlt Target",
        WS_POPUP | WS_VISIBLE,
        260, 260, 260, 160, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd_target || !hwnd_blt) {
        fprintf(stderr, "FAIL: CreateWindowExW failed\n");
        return 1;
    }
    g_target_hwnd = hwnd_target;
    ShowWindow(hwnd_target, SW_SHOW);
    ShowWindow(hwnd_blt, SW_SHOW);
    UpdateWindow(hwnd_target);
    UpdateWindow(hwnd_blt);

    ID3D11Device *dev = NULL;
    ID3D11DeviceContext *ctx = NULL;
    D3D_FEATURE_LEVEL fl = D3D_FEATURE_LEVEL_11_0;
    HRESULT hr = D3D11CreateDevice(
        NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, NULL, 0,
        D3D11_SDK_VERSION, &dev, &fl, &ctx);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: D3D11CreateDevice hr=0x%08lx\n", hr);
        return 1;
    }

    IDXGIDevice *dxgi_dev = NULL;
    IDXGIAdapter *adapter = NULL;
    IDXGIFactory2 *factory = NULL;
    IDXGISwapChain1 *sc_flip = NULL;
    IDXGISwapChain1 *sc_blt = NULL;
    ID3D11Device_QueryInterface(dev, &IID_IDXGIDevice, (void **)&dxgi_dev);
    IDXGIDevice_GetAdapter(dxgi_dev, &adapter);
    IDXGIAdapter_GetParent(adapter, &IID_IDXGIFactory2, (void **)&factory);

    HANDLE occ_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    DWORD occ_cookie = 0;
    hr = IDXGIFactory2_RegisterOcclusionStatusEvent(factory, occ_event, &occ_cookie);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: RegisterOcclusionStatusEvent hr=0x%08lx\n", hr);
        return 1;
    }

    DXGI_SWAP_CHAIN_DESC1 flip_desc = {};
    flip_desc.Width = 300;
    flip_desc.Height = 200;
    flip_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    flip_desc.SampleDesc.Count = 1;
    flip_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    flip_desc.BufferCount = 2;
    flip_desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    hr = IDXGIFactory2_CreateSwapChainForHwnd(
        factory, (IUnknown *)dev, hwnd_target, &flip_desc, NULL, NULL, &sc_flip);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: CreateSwapChainForHwnd(flip) hr=0x%08lx\n", hr);
        return 1;
    }

    DXGI_SWAP_CHAIN_DESC1 blt_desc = {};
    blt_desc.Width = 260;
    blt_desc.Height = 160;
    blt_desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    blt_desc.SampleDesc.Count = 1;
    blt_desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    blt_desc.BufferCount = 1;
    blt_desc.SwapEffect = DXGI_SWAP_EFFECT_SEQUENTIAL;
    hr = IDXGIFactory2_CreateSwapChainForHwnd(
        factory, (IUnknown *)dev, hwnd_blt, &blt_desc, NULL, NULL, &sc_blt);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: CreateSwapChainForHwnd(blt) hr=0x%08lx\n", hr);
        return 1;
    }

    /* Warm up so MullionPlace attaches both Metal views on the main thread. */
    hr = IDXGISwapChain1_Present(sc_flip, 1, 0);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: initial flip Present hr=0x%08lx\n", hr);
        return 1;
    }
    hr = IDXGISwapChain1_Present(sc_blt, 1, 0);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: initial blt Present hr=0x%08lx\n", hr);
        return 1;
    }

    DWORD cloaked = 99;
    if (!wait_for_cloaked_state(hwnd_target, FALSE, 1500, &cloaked) || cloaked != 0) {
        fprintf(stderr, "FAIL: visible target reported DWMWA_CLOAKED=%lu\n", cloaked);
        return 1;
    }
    hr = IDXGISwapChain1_Present(sc_blt, 0, DXGI_PRESENT_TEST);
    if (hr != S_OK) {
        fprintf(stderr, "FAIL: visible blt DXGI_PRESENT_TEST returned 0x%08lx (expected S_OK)\n", hr);
        return 1;
    }

    /* 1. Cover both targets completely with a larger opaque topmost window. */
    ResetEvent(occ_event);
    HWND hwnd_occluder = CreateWindowExW(
        WS_EX_TOPMOST, wc.lpszClassName, L"Flagon Occluder",
        WS_POPUP | WS_VISIBLE,
        140, 140, 620, 520, NULL, NULL, wc.hInstance, NULL);
    if (!hwnd_occluder) {
        fprintf(stderr, "FAIL: CreateWindowExW(occluder) failed\n");
        return 1;
    }
    SetWindowPos(hwnd_occluder, HWND_TOPMOST, 140, 140, 620, 520, SWP_SHOWWINDOW);
    UpdateWindow(hwnd_occluder);

    if (!wait_for_cloaked_state(hwnd_target, TRUE, 2000, &cloaked) || cloaked != DWM_CLOAKED_SHELL) {
        fprintf(stderr, "FAIL: occluded target DWMWA_CLOAKED=%lu (expected %u)\n",
                cloaked, (unsigned)DWM_CLOAKED_SHELL);
        return 1;
    }
    if (!wait_for_cloaked_state(hwnd_blt, TRUE, 1000, &cloaked)) {
        fprintf(stderr, "FAIL: occluded blt window not marked cloaked\n");
        return 1;
    }
    if (g_cloaked_count < 1) {
        fprintf(stderr, "FAIL: expected EVENT_OBJECT_CLOAKED, got count=%d\n", g_cloaked_count);
        return 1;
    }
    if (WaitForSingleObject(occ_event, 500) != WAIT_OBJECT_0) {
        fprintf(stderr, "FAIL: DXGI RegisterOcclusionStatusEvent was not signaled on occlusion\n");
        return 1;
    }

    /* BitBlt swapchain must report DXGI_STATUS_OCCLUDED; Flip swapchain returns S_OK and paces. */
    hr = IDXGISwapChain1_Present(sc_blt, 0, DXGI_PRESENT_TEST);
    if (hr != DXGI_STATUS_OCCLUDED) {
        fprintf(stderr, "FAIL: occluded blt DXGI_PRESENT_TEST returned 0x%08lx (expected DXGI_STATUS_OCCLUDED)\n", hr);
        return 1;
    }

    ULONGLONG t0 = GetTickCount64();
    for (int i = 0; i < 4; i++) {
        hr = IDXGISwapChain1_Present(sc_flip, 1, 0);
        if (hr != S_OK) {
            fprintf(stderr, "FAIL: occluded flip Present[%d] returned 0x%08lx (expected S_OK)\n", i, hr);
            return 1;
        }
    }
    ULONGLONG occluded_ms = GetTickCount64() - t0;
    printf("occluded 4x flip Present(1,0) elapsed=%llums\n", occluded_ms);
    if (occluded_ms < 250 || occluded_ms > 2000) {
        fprintf(stderr, "FAIL: occluded flip pacing out of expected range (250..2000ms): %llums\n", occluded_ms);
        return 1;
    }

    /* 2. Remove occluder -> targets must uncloak and resume normal presentation. */
    ResetEvent(occ_event);
    DestroyWindow(hwnd_occluder);
    SetWindowPos(hwnd_target, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
    SetWindowPos(hwnd_blt, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);

    if (!wait_for_cloaked_state(hwnd_target, FALSE, 2000, &cloaked) || cloaked != 0) {
        fprintf(stderr, "FAIL: uncovered target still cloaked=%lu\n", cloaked);
        return 1;
    }
    if (!wait_for_cloaked_state(hwnd_blt, FALSE, 1000, &cloaked)) {
        fprintf(stderr, "FAIL: uncovered blt window still cloaked\n");
        return 1;
    }
    if (g_uncloaked_count < 1) {
        fprintf(stderr, "FAIL: expected EVENT_OBJECT_UNCLOAKED, got count=%d\n", g_uncloaked_count);
        return 1;
    }
    if (WaitForSingleObject(occ_event, 500) != WAIT_OBJECT_0) {
        fprintf(stderr, "FAIL: DXGI RegisterOcclusionStatusEvent was not signaled on uncloak\n");
        return 1;
    }
    hr = IDXGISwapChain1_Present(sc_blt, 0, DXGI_PRESENT_TEST);
    if (hr != S_OK) {
        fprintf(stderr, "FAIL: uncovered blt DXGI_PRESENT_TEST returned 0x%08lx (expected S_OK)\n", hr);
        return 1;
    }

    t0 = GetTickCount64();
    for (int i = 0; i < 4; i++) {
        hr = IDXGISwapChain1_Present(sc_flip, 1, 0);
        if (hr != S_OK) {
            fprintf(stderr, "FAIL: uncovered flip Present[%d] returned 0x%08lx\n", i, hr);
            return 1;
        }
    }
    ULONGLONG visible_ms = GetTickCount64() - t0;
    printf("uncovered 4x flip Present(1,0) elapsed=%llums\n", visible_ms);
    if (visible_ms >= occluded_ms) {
        fprintf(stderr, "FAIL: uncovered flip Present (%llums) was not faster than occluded (%llums)\n",
                visible_ms, occluded_ms);
        return 1;
    }

    /* 3. Minimize + Present + Restore must stay healthy with valid client dimensions. */
    ShowWindow(hwnd_target, SW_MINIMIZE);
    pump_messages_once();
    Sleep(100);
    hr = IDXGISwapChain1_Present(sc_flip, 1, 0);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: minimized flip Present returned 0x%08lx\n", hr);
        return 1;
    }
    ShowWindow(hwnd_target, SW_RESTORE);
    pump_messages_once();
    Sleep(100);
    hr = IDXGISwapChain1_Present(sc_flip, 1, 0);
    if (FAILED(hr)) {
        fprintf(stderr, "FAIL: restored flip Present returned 0x%08lx\n", hr);
        return 1;
    }
    RECT restored_rect = {};
    GetClientRect(hwnd_target, &restored_rect);
    if (restored_rect.right != 300 || restored_rect.bottom != 200) {
        fprintf(stderr, "FAIL: restored client rect=%ldx%ld (expected 300x200)\n",
                restored_rect.right, restored_rect.bottom);
        return 1;
    }

    IDXGIFactory2_UnregisterOcclusionStatus(factory, occ_cookie);
    CloseHandle(occ_event);
    IDXGISwapChain1_Release(sc_blt);
    IDXGISwapChain1_Release(sc_flip);
    IDXGIFactory2_Release(factory);
    IDXGIAdapter_Release(adapter);
    IDXGIDevice_Release(dxgi_dev);
    ID3D11DeviceContext_Release(ctx);
    ID3D11Device_Release(dev);
    UnhookWinEvent(hook);
    DestroyWindow(hwnd_blt);
    DestroyWindow(hwnd_target);

    printf("PASS: macOS occlusion propagation, DXGI notifications, pacing, and restore verified\n");
    return 0;
}
