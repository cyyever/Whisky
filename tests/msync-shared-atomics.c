/* Native cross-process smoke test for the production shared-slot helpers.
 * Run outside TSan: independent processes do not share its race-detector state. */
#include <assert.h>
#include <sys/wait.h>
#include <unistd.h>
#include "wine/msync_abi.h"

int main(void)
{
    atomic_int *slot = mmap(NULL, MSYNC_SHM_SLOT_SIZE, PROT_READ | PROT_WRITE,
                            MAP_SHARED | MAP_ANON, -1, 0);
    assert(slot != MAP_FAILED);
    for (int i = 0; i < 4; ++i) atomic_init(&slot[i], 0);
    assert((char *)msync_shm_alive(slot) - (char *)slot == 8);
    assert((char *)msync_shm_regcount(slot) - (char *)slot == 12);
    assert(atomic_is_lock_free(&slot[0]));
    alarm(30);
    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid) {
        for (int i = 0; i < 100000; ++i)
            atomic_fetch_add_explicit(msync_shm_regcount(slot), 1, memory_order_relaxed);
        atomic_store_explicit(&slot[0], 42, memory_order_relaxed);
        atomic_store_explicit(msync_shm_alive(slot), 1, memory_order_release);
        _exit(0);
    }
    for (int i = 0; i < 100000; ++i)
        atomic_fetch_add_explicit(msync_shm_regcount(slot), 1, memory_order_relaxed);
    while (!atomic_load_explicit(msync_shm_alive(slot), memory_order_acquire)) {}
    assert(atomic_load_explicit(&slot[0], memory_order_relaxed) == 42);
    int status;
    assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    assert(atomic_load(msync_shm_regcount(slot)) == 200000);
    assert(!munmap(slot, MSYNC_SHM_SLOT_SIZE));
    puts("PASS: cross-process atomic publication, count and 16-byte slot layout");
}
