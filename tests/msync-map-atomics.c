/* Exercise the production page-publication CAS under competing mappers. */
#include <assert.h>
#include <dispatch/dispatch.h>
#include <unistd.h>
#include "wine/msync_abi.h"

int main(void)
{
    char name[] = "/private/tmp/whisky-msync-map.XXXXXX";
    int fd = mkstemp(name);
    assert(fd >= 0);
    unlink(name);
    assert(!ftruncate(fd, (off_t)MSYNC_MAX_INDEX * MSYNC_SHM_SLOT_SIZE));
    struct msync_shm_map storage;
    struct msync_shm_map *map = &storage;
    assert(msync_shm_map_init(map, fd, getpagesize()));
    __block atomic_int winners = 0;
    alarm(60);
    dispatch_apply(256, dispatch_get_global_queue(0, 0), ^(size_t iteration) {
        struct msync_shm_map_info info;
        void *slot = msync_shm_slot(map, 1, &info);
        assert(slot && !info.mmap_failed);
        if (info.mapped) atomic_fetch_add(&winners, 1);
        assert(slot == (char *)atomic_load(&map->addrs[0]) + MSYNC_SHM_SLOT_SIZE);
        (void)iteration;
    });
    assert(atomic_load(&winners) == 1);
    struct msync_shm_map_info info;
    assert(!msync_shm_slot(map, MSYNC_MAX_INDEX, &info));
    for (int i = 0; i < map->addrs_size; ++i) {
        void *page = atomic_load(&map->addrs[i]);
        if (page) assert(!munmap(page, map->pagesize));
    }
    free(map->addrs);
    close(fd);
    puts("PASS: concurrent MSync page publication and bounds");
}
