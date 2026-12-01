/* Production cache functions with handle/mapping substitutes. One writer
 * represents the existing fd_cache_mutex contract; readers run concurrently. */
#include <assert.h>
#include <dispatch/dispatch.h>
#include <unistd.h>
#include "wine/msync_abi.h"
typedef uintptr_t UINT_PTR, ULONG_PTR;
typedef uint32_t ULONG;
typedef void *HANDLE;
typedef int NTSTATUS;
#define STATUS_SUCCESS 0
#define STATUS_INVALID_HANDLE 1
#define TRACE(...) ((void)0)
#define FIXME(...) ((void)0)
#define wine_server_obj_handle(h) ((uintptr_t)(h))
#define anon_mmap_alloc(n, p) mmap(NULL, n, p, MAP_PRIVATE | MAP_ANON, -1, 0)
struct msync { void *shm; enum msync_type type; unsigned shm_idx, access; };
static void *msync_get_shm(unsigned index) { return (void *)(uintptr_t)(index + 1); }
#include "msync-cache.inc"

int main(void)
{
    alarm(60);
    HANDLE handle = (HANDLE)(uintptr_t)((MSYNC_LIST_BLOCK_SIZE + 1) * 4);
    dispatch_apply(5, dispatch_get_global_queue(0, 0), ^(size_t worker) {
        for (int i = 0; i < 20000; ++i) {
            if (!worker) {
                add_to_list(handle, MSYNC_AUTO_EVENT, 13, 0x1234);
                add_to_list(handle, MSYNC_MUTEX, 27, 0x5678);
                assert(msync_close(handle) == STATUS_SUCCESS);
            } else {
                struct msync obj;
                if (get_cached_object(handle, &obj))
                    assert((obj.type == MSYNC_AUTO_EVENT && obj.shm_idx == 13 && obj.access == 0x1234) ||
                           (obj.type == MSYNC_MUTEX && obj.shm_idx == 27 && obj.access == 0x5678));
            }
        }
    });
    struct msync obj;
    assert(!get_cached_object(handle, &obj));
    assert(msync_close(handle) == STATUS_INVALID_HANDLE);
    add_to_list((HANDLE)4, MSYNC_SEMAPHORE, 1, 7);
    assert(get_cached_object((HANDLE)4, &obj) && obj.access == 7);
    assert(msync_close((HANDLE)4) == STATUS_SUCCESS);
    for (unsigned i = 1; i < MSYNC_LIST_ENTRIES; ++i) {
        void *block = atomic_load(&msync_list[i]);
        if (block) munmap(block, MSYNC_LIST_BLOCK_SIZE * sizeof(msync_list_initial_block[0]));
    }
    puts("PASS: MSync cache publication, coherent entries and close/reuse");
}
