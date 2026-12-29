#ifndef SP_FILE_HEAP_H
#define SP_FILE_HEAP_H

#include <stdbool.h>
#include <stddef.h>

enum {
    SP_FILE_HEAP_BASE_MIB = 2048,
    SP_FILE_HEAP_ARCHIVE_HEADROOM_MIB = 64,
    SP_FILE_HEAP_MAX_MIB = SP_FILE_HEAP_BASE_MIB + SP_FILE_HEAP_ARCHIVE_HEADROOM_MIB,
    SP_FILE_HEAP_QUEUE_RESERVE_MIB = 512,
    SP_FILE_HEAP_RESERVED_MIB = SP_FILE_HEAP_MAX_MIB + SP_FILE_HEAP_QUEUE_RESERVE_MIB,
    SP_FILE_HEAP_TACT_RESERVE_MIB = 160,
    SP_FILE_HEAP_TACT_PROFILE_MIB = SP_FILE_HEAP_RESERVED_MIB + SP_FILE_HEAP_TACT_RESERVE_MIB,
};

// Setup runs before the guest starts its threads. The backing store is process-local.
bool sp_file_heap_start(const char *directory, size_t limit);
size_t sp_file_heap_start_profile(const char *directory);
void *sp_file_heap_malloc(size_t size, bool guest);

struct sp_file_heap_metrics {
    size_t mapped, fallbacks, live_bytes, peak_bytes;
};
struct sp_file_heap_metrics sp_file_heap_get_metrics(void);

struct sp_file_archive_metrics {
    size_t queue_maps, queue_fallbacks;
    size_t archive_worker_maps, archive_worker_fallbacks;
    size_t charged_bytes;
    unsigned charged_blocks;
};
struct sp_file_archive_metrics sp_file_heap_get_archive_metrics(void);

struct sp_file_large_queue_metrics {
    size_t maps, fallbacks, charged_bytes, peak_charged_bytes;
    unsigned charged_blocks;
};
struct sp_file_large_queue_metrics sp_file_heap_get_large_queue_metrics(void);

#endif
