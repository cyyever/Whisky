// Native unit test: real C23 focus handlers, stubbed Win32 calls. Blocking
// points use acknowledgements, never sleeps. This does not run Wine or a game.
#include "focus-api.h"
#include <atomic>
#include <cassert>
#include <condition_variable>
#include <cstdio>
#include <mutex>
#include <thread>
#include <vector>
#include <unistd.h>

static int game, game2, desktop, other;
static std::atomic<HWND> foreground{&game};
static std::atomic<uint64_t> serial{0};
static std::atomic<int> rejected_focus_calls{0};
static bool eligible = true;
static HWND pause_target;
static std::mutex gate_mutex;
static std::condition_variable gate_cv;
static bool reached, released, reenter;

static void notify(bool active, uint64_t sequence = 0)
{
    macdrv_event event{};
    event.app_focus.serial = sequence ? sequence : ++serial;
    if (active) macdrv_app_activated(&event);
    else macdrv_app_deactivated(&event);
}

static void notify_lost_focus(HWND hwnd, uint64_t sequence = 0)
{
    macdrv_event event{};
    event.window = hwnd;
    event.window_lost_focus.serial = sequence ? sequence : ++serial;
    macdrv_window_lost_focus(hwnd, &event);
}

static void notify_got_focus(HWND hwnd, uint64_t sequence = 0)
{
    macdrv_event event{};
    event.window = hwnd;
    event.window_got_focus.focus_serial = sequence ? sequence : ++serial;
    macdrv_window_got_focus(hwnd, &event);
}

extern "C" {
void macdrv_UpdateClipboard(void) {}
void macdrv_window_rejected_focus(const macdrv_event *) { ++rejected_focus_calls; }
unsigned int NtUserGetWindowLongW(HWND, int) { return 0; }
intptr_t send_message(HWND, UINT, WPARAM, LPARAM) { return 0; }
BOOL can_window_become_foreground(HWND hwnd) { return eligible && (hwnd == &game || hwnd == &game2); }
HWND NtUserGetForegroundWindow(void) { return foreground.load(); }
HWND NtUserGetDesktopWindow(void) { return &desktop; }
void NtUserClipCursor(void *) {}
DWORD GetCurrentProcessId(void) { return 42; }
DWORD NtUserGetWindowThread(HWND hwnd, DWORD *pid)
{
    *pid = (hwnd == &game || hwnd == &game2) ? 42 : 99;
    return 1;
}
void NtUserSetForegroundWindowInternal(HWND hwnd)
{
    if (reenter && hwnd == &desktop) {
        reenter = false;
        notify(true);
    }
    if (hwnd == pause_target) {
        std::unique_lock lock(gate_mutex);
        reached = true;
        gate_cv.notify_all();
        gate_cv.wait(lock, [] { return released; });
    }
    foreground = hwnd;
}
}

static void overlap(bool initial_active, bool final_active, bool coalesce)
{
    pause_target = initial_active ? &game : &desktop;
    reached = released = false;
    std::thread owner([=] { notify(initial_active); });
    {
        std::unique_lock lock(gate_mutex);
        gate_cv.wait(lock, [] { return reached; });
    }
    // Must return while the owner is blocked inside a Win32 call, since that
    // call may itself need this thread to pump messages.
    notify(!initial_active);
    if (coalesce) notify(final_active);
    {
        std::lock_guard lock(gate_mutex);
        released = true;
        gate_cv.notify_all();
    }
    owner.join();
    pause_target = nullptr;
    assert(foreground == (final_active ? &game : &desktop));
}

int main()
{
    alarm(60); // A lock held across a Win32 callback must fail, not hang CI.
    notify(false);
    assert(foreground == &desktop);
    notify(true);
    assert(foreground == &game);
    puts("PASS: serial deactivate/activate");

    overlap(false, true, false);
    puts("PASS: activation overtakes a blocked deactivation");
    notify(false);
    overlap(true, false, false);
    puts("PASS: deactivation overtakes a blocked activation");
    notify(true);
    overlap(false, false, true);
    notify(true);
    puts("PASS: rapid changes converge to the newest request");

    uint64_t delayed = ++serial;
    notify(true);
    notify(false, delayed);
    assert(foreground == &game);
    // Duplicates must also be ignored.
    notify(false, serial.load());
    assert(foreground == &game);
    puts("PASS: late handler entry and duplicate serials");

    reenter = true;
    notify(false);
    assert(!reenter && foreground == &game);
    puts("PASS: reentrant activation during deactivation");

    notify(false);
    foreground = &other;
    notify(true);
    assert(foreground == &other);
    notify(false);
    assert(foreground == &other);
    foreground = &game;
    notify(false);
    eligible = false;
    notify(true);
    assert(foreground == &desktop);
    eligible = true;
    foreground = &game;
    puts("PASS: preserve another process's foreground and reject invalid targets");

    std::vector<std::thread> threads;
    for (unsigned i = 0; i < 4; ++i)
        threads.emplace_back([i] {
            for (unsigned j = 0; j < 2000; ++j) {
                switch ((i + j) & 3) {
                case 0: notify_lost_focus(&game); break;
                case 1: notify_got_focus(&game); break;
                case 2: notify(false); break;
                default: notify(true); break;
                }
            }
        });
    for (auto& thread : threads) thread.join();
    notify_got_focus(&game);
    assert(foreground == &game);
    puts("PASS: concurrent 4-event focus ownership under sanitizers");

    // Repro 1: AppKit delivers windowDidResignKey (WINDOW_LOST_FOCUS) BEFORE
    // applicationDidResignActive (APP_DEACTIVATED). Switching back via
    // APP_ACTIVATED must still restore the game window as foreground.
    foreground = &game;
    notify_lost_focus(&game);
    notify(false);
    assert(foreground == &desktop);
    notify(true);
    assert(foreground == &game);
    puts("PASS: WINDOW_LOST_FOCUS before APP_DEACTIVATED preserves restore target");

    // Repro 2: Stale WINDOW_LOST_FOCUS queued before switch-back must not
    // steal foreground back to desktop after APP_ACTIVATED has restored it.
    foreground = &game;
    uint64_t stale_lost = ++serial;
    notify(false);
    notify(true);
    assert(foreground == &game);
    notify_lost_focus(&game, stale_lost);
    assert(foreground == &game);
    puts("PASS: stale WINDOW_LOST_FOCUS after APP_ACTIVATED is ignored");

    // Repro 3: Stale WINDOW_GOT_FOCUS queued before switch-away must not
    // steal foreground back after APP_DEACTIVATED.
    foreground = &game;
    uint64_t stale_got = ++serial;
    notify(false);
    assert(foreground == &desktop);
    notify_got_focus(&game, stale_got);
    assert(foreground == &desktop);
    notify(true);
    assert(foreground == &game);
    puts("PASS: stale WINDOW_GOT_FOCUS after APP_DEACTIVATED is ignored");

    // Repro 4: Intra-process two-window switch (game -> game2):
    // WINDOW_LOST_FOCUS(game) arriving after WINDOW_GOT_FOCUS(game2) must not
    // clear game2's foreground.
    foreground = &game;
    notify_got_focus(&game2);
    assert(foreground == &game2);
    notify_lost_focus(&game);
    assert(foreground == &game2);
    puts("PASS: intra-process W1 -> W2 switch preserves W2 foreground");
}
