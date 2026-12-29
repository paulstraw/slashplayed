// Build with clang -O2 -Wall -Wextra -Werror fileheap.c ../system/spfileheap.c -o <temp-dir>/fileheap.
#include "../system/spfileheap.h"

#include <assert.h>
#include <errno.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const size_t worker_size = 5593904;
static const size_t impossible_size = SIZE_MAX - 4095;

static bool is_file_buffer(void *p) {
    assert(p);
    malloc_zone_t *zone = malloc_zone_from_ptr(p);
    const char *name = zone ? malloc_get_zone_name(zone) : NULL;
    return name && !strcmp(name, "Slashplayed file buffers");
}

static kern_return_t read_local(task_t task, vm_address_t address, vm_size_t size, void **out) {
    (void)task;
    (void)size;
    *out = (void *)address;
    return KERN_SUCCESS;
}

static void check_range(task_t task, void *expected, unsigned type, vm_range_t *ranges, unsigned count) {
    (void)task;
    assert(type == MALLOC_PTR_IN_USE_RANGE_TYPE && count == 1);
    assert(ranges[0].address == (vm_address_t)expected && ranges[0].size == worker_size);
}

static void *concurrent_worker(void *arg) {
    (void)arg;
    assert(pthread_setname_np("ThreadPool Low 13") == 0);
    unsigned char *p = sp_file_heap_malloc(worker_size, true);
    assert(is_file_buffer(p));
    p[0] = p[worker_size - 1] = 0xcc;
    return p;
}

int main(void) {
    assert(pthread_setname_np("ThreadPool Low 12") == 0);
    assert(!sp_file_heap_start("/dev/null", 8u << 20));
    void *p = sp_file_heap_malloc(worker_size, true);
    assert(!is_file_buffer(p));
    free(p);

    char directory[] = "/tmp/sp-test-fileheap.XXXXXX";
    assert(mkdtemp(directory));
    assert(sp_file_heap_start(directory, 24u << 20));
    p = sp_file_heap_malloc(worker_size, false);
    assert(!is_file_buffer(p));
    free(p);
    assert(pthread_setname_np("ThreadPool High 12") == 0);
    p = sp_file_heap_malloc(worker_size, true);
    assert(!is_file_buffer(p));
    free(p);
    assert(pthread_setname_np("ThreadPool Low 12 extra") == 0);
    p = sp_file_heap_malloc(worker_size, true);
    assert(!is_file_buffer(p));
    free(p);
    assert(pthread_setname_np("ThreadPool Low 12") == 0);
    p = sp_file_heap_malloc(6u << 20, true);
    assert(!is_file_buffer(p));
    free(p);

    unsigned char *mapped = sp_file_heap_malloc(worker_size, true);
    assert(is_file_buffer(mapped));
    malloc_zone_t *zone = malloc_zone_from_ptr(mapped);
    assert(malloc_size(mapped) == worker_size);
    malloc_statistics_t stats;
    malloc_zone_statistics(zone, &stats);
    assert(stats.blocks_in_use == 1 && stats.size_in_use == worker_size);
    assert(!zone->introspect->enumerator(mach_task_self(), mapped, MALLOC_PTR_IN_USE_RANGE_TYPE,
                                        (vm_address_t)zone, read_local, check_range));
    mapped[0] = 0x8e;
    mapped[worker_size - 1] = 0x3f;
    assert(!realloc(mapped, impossible_size));
    assert(malloc_size(mapped) == worker_size && mapped[worker_size - 1] == 0x3f);

    unsigned char *grown = realloc(mapped, worker_size * 2);
    assert(is_file_buffer(grown) && grown[0] == 0x8e && grown[worker_size - 1] == 0x3f);
    grown = malloc_zone_realloc(zone, grown, worker_size);
    assert(malloc_zone_from_ptr(grown) == zone && malloc_size(grown) == worker_size && grown[0] == 0x8e);
    free(grown);
    malloc_zone_statistics(zone, &stats);
    assert(stats.blocks_in_use == 0 && stats.size_in_use == 0);
    p = sp_file_heap_malloc(worker_size, true);
    assert(is_file_buffer(p));
    assert(!reallocf(p, impossible_size));
    malloc_zone_statistics(zone, &stats);
    assert(stats.blocks_in_use == 0);

    p = sp_file_heap_malloc(worker_size, true);
    assert(is_file_buffer(p));
    p = realloc(p, 0);
    free(p);
    malloc_zone_statistics(zone, &stats);
    assert(stats.blocks_in_use == 0);

    pthread_t workers[4];
    for (size_t i = 0; i < 4; ++i) assert(!pthread_create(&workers[i], NULL, concurrent_worker, NULL));
    void *blocks[4];
    for (size_t i = 0; i < 4; ++i) {
        assert(!pthread_join(workers[i], &blocks[i]));
        unsigned char *data = blocks[i];
        assert(data[0] == 0xcc && data[worker_size - 1] == 0xcc);
    }
    malloc_zone_statistics(zone, &stats);
    assert(stats.blocks_in_use == 4 && stats.size_in_use == 4 * worker_size);
    errno = EAGAIN;
    p = sp_file_heap_malloc(worker_size, true);
    assert(errno == EAGAIN && !is_file_buffer(p));
    free(p);
    for (size_t i = 0; i < 4; ++i) free(blocks[i]);
    malloc_zone_statistics(zone, &stats);
    assert(stats.blocks_in_use == 0 && stats.size_in_use == 0 && malloc_zone_check(zone));
    struct sp_file_heap_metrics metrics = sp_file_heap_get_metrics();
    assert(metrics.mapped == 7 && metrics.fallbacks == 1 && metrics.live_bytes == 0);
    assert(metrics.peak_bytes >= 4 * worker_size && metrics.peak_bytes <= (24u << 20));

    // The files were unlinked before mapping. A missing directory makes the next request fall back.
    assert(!rmdir(directory));
    p = sp_file_heap_malloc(worker_size, true);
    assert(!is_file_buffer(p));
    free(p);
    puts("A16 file heap tests passed");
    return 0;
}
