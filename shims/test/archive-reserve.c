// Build on macOS with -O1 -fsanitize=undefined. Use sparse files to exercise the real mappings.
#include "../system/spfileheap.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <malloc/malloc.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <time.h>
#include <unistd.h>

#define MIB (1u << 20)
static const size_t archive_size = 24 * MIB + 592;
static const size_t worker_size = 5593904;
static pthread_mutex_t pause_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pause_cond = PTHREAD_COND_INITIALIZER;
static bool pause_next, map_waiting;
static size_t test_available_mib;

static int sp_test_statfs(const char *path, struct statfs *fs) {
    int result = statfs(path, fs);
    if (result == 0) fs->f_bavail = test_available_mib * MIB / fs->f_bsize;
    return result;
}

static int sp_test_fstatfs(int fd, struct statfs *fs) {
    int result = fstatfs(fd, fs);
    if (result == 0) fs->f_bavail = test_available_mib * MIB / fs->f_bsize;
    return result;
}

static int sp_test_fcntl(int fd, int command, fstore_t *extent) {
    assert(fd >= 0 && command == F_PREALLOCATE && extent->fst_length > 0);
    return 0;
}

static int sp_test_mkostemp(char *path, int flags) {
    pthread_mutex_lock(&pause_lock);
    if (!pause_next) {
        pthread_mutex_unlock(&pause_lock);
        return mkostemp(path, flags);
    }
    pause_next = false;
    map_waiting = true;
    pthread_cond_broadcast(&pause_cond);
    while (map_waiting) pthread_cond_wait(&pause_cond, &pause_lock);
    pthread_mutex_unlock(&pause_lock);
    errno = ENOSPC;
    return -1;
}

#define mkostemp sp_test_mkostemp
#define statfs(...) sp_test_statfs(__VA_ARGS__)
#define fstatfs(...) sp_test_fstatfs(__VA_ARGS__)
#define fcntl(...) sp_test_fcntl(__VA_ARGS__)
#include "../system/spfileheap.c"
#undef fcntl
#undef fstatfs
#undef statfs
#undef mkostemp

static bool is_file_buffer(void *ptr) {
    assert(ptr);
    malloc_zone_t *zone = malloc_zone_from_ptr(ptr);
    const char *name = zone ? malloc_get_zone_name(zone) : NULL;
    return name && !strcmp(name, "Slashplayed file buffers");
}

static void *allocate_archive(void *arg) {
    assert(!pthread_setname_np("TACT Task Thread"));
    return sp_file_heap_malloc(*(const size_t *)arg, true);
}

static void check_observed_burst(bool expanded) {
    void *blocks[15];
    assert(!pthread_setname_np("TACT Task Thread"));
    for (unsigned i = 0; i < 12; ++i) blocks[i] = sp_file_heap_malloc(archive_size, true);
    blocks[12] = sp_file_heap_malloc(16 * MIB + 592, true);
    assert(!pthread_setname_np("ThreadPool High 0"));
    blocks[13] = sp_file_heap_malloc(3 * MIB + 592, true);
    for (unsigned i = 0; i < 14; ++i) assert(is_file_buffer(blocks[i]));
    assert(sp_file_heap_get_archive_metrics().charged_bytes >> 20 == 307);
    assert(!pthread_setname_np("Disk Queue 0"));
    blocks[14] = sp_file_heap_malloc(archive_size, true);
    assert(is_file_buffer(blocks[14]) == expanded);
    for (unsigned i = 0; i < 15; ++i) free(blocks[i]);
}

static void check_bytes(bool expanded) {
    // At 320 MiB, 13 requests fit. At 384 MiB, 15 fit due to page rounding.
    unsigned requests = expanded ? 16 : 14;
    pthread_t workers[16];
    for (unsigned i = 0; i < requests; ++i)
        assert(!pthread_create(&workers[i], NULL, allocate_archive, (void *)&archive_size));
    unsigned char *mapped[16], *native[16];
    unsigned files = 0, usual = 0;
    for (unsigned i = 0; i < requests; ++i) {
        void *ptr = NULL;
        assert(!pthread_join(workers[i], &ptr));
        if (is_file_buffer(ptr)) mapped[files++] = ptr;
        else native[usual++] = ptr;
    }
    assert(files == requests - 1 && usual == 1 && "archive requests exhausted protected capacity");
    free(native[0]);

    // Allocation and resize on this different thread must preserve the original block's class.
    assert(!pthread_setname_np("ThreadPool Low 0"));
    void *worker[22];
    for (unsigned i = 0; i < 22; ++i) {
        worker[i] = sp_file_heap_malloc(worker_size, true);
        assert(is_file_buffer(worker[i]));
    }
    mapped[0][0] = 17;
    mapped[0][archive_size - 1] = 29;
    assert(!realloc(mapped[0], archive_size + 65536) && errno == ENOMEM);
    assert(mapped[0][0] == 17 && mapped[0][archive_size - 1] == 29);
    free(mapped[1]);
    mapped[0] = realloc(mapped[0], archive_size + 65536);
    struct sp_file_archive_metrics grown = sp_file_heap_get_archive_metrics();
    assert(grown.charged_blocks == files - 1);
    assert(grown.charged_bytes > (files - 1) * archive_size + 65536);
    assert(is_file_buffer(mapped[0]) && mapped[0][0] == 17 && mapped[0][archive_size - 1] == 29);
    free(mapped[0]);
    for (unsigned i = 2; i < files; ++i) free(mapped[i]);
    for (unsigned i = 0; i < 22; ++i) free(worker[i]);
}

static void *allocate_queue(void *unused) {
    (void)unused;
    assert(!pthread_setname_np("Disk Queue 1"));
    return sp_file_heap_malloc(6 * MIB + 592, true);
}

static void check_slots(void) {
    assert(!pthread_setname_np("ThreadPool High 0"));
    unsigned char *mapped[47];
    for (unsigned i = 0; i < 47; ++i) {
        mapped[i] = sp_file_heap_malloc(3 * MIB + 592, true);
        assert(is_file_buffer(mapped[i]));
    }
    assert(sp_file_heap_get_archive_metrics().charged_blocks == 47);
    pthread_mutex_lock(&pause_lock);
    pause_next = true;
    pthread_mutex_unlock(&pause_lock);
    pthread_t queue;
    assert(!pthread_create(&queue, NULL, allocate_queue, NULL));
    pthread_mutex_lock(&pause_lock);
    struct timespec deadline;
    assert(clock_gettime(CLOCK_REALTIME, &deadline) == 0);
    deadline.tv_sec += 5;
    while (!map_waiting) assert(pthread_cond_timedwait(&pause_cond, &pause_lock, &deadline) == 0);
    pthread_mutex_unlock(&pause_lock);

    assert(sp_file_heap_get_archive_metrics().charged_blocks == 48);
    assert(!pthread_setname_np("Disk Queue 0"));
    void *extra = sp_file_heap_malloc(6 * MIB + 592, true);
    assert(!is_file_buffer(extra));
    free(extra);
    assert(!pthread_setname_np("ThreadPool Low 0"));
    void *worker = sp_file_heap_malloc(worker_size, true);
    assert(is_file_buffer(worker));
    free(worker);

    pthread_mutex_lock(&pause_lock);
    map_waiting = false;
    pthread_cond_broadcast(&pause_cond);
    pthread_mutex_unlock(&pause_lock);
    assert(!pthread_join(queue, &extra));
    assert(!is_file_buffer(extra));
    free(extra);
    assert(sp_file_heap_get_archive_metrics().charged_blocks == 47);

    assert(!pthread_setname_np("Disk Queue 0"));
    extra = sp_file_heap_malloc(6 * MIB + 592, true);
    assert(is_file_buffer(extra));
    free(extra);
    for (unsigned i = 0; i < 47; ++i) free(mapped[i]);
}

int main(int argc, char **argv) {
    bool expanded = argc == 2 && !strcmp(argv[1], "expanded");
    bool restricted_space = argc == 2 && !strcmp(argv[1], "low-space");
    test_available_mib = restricted_space ? 4128 : 8192;
    char directory[] = "/tmp/sp-a16-reserve-test.XXXXXX";
    assert(mkdtemp(directory));
    if (restricted_space) assert(!sp_file_heap_start(directory, (size_t)SP_FILE_HEAP_MAX_MIB * MIB));
    unsigned limit_mib = expanded ? SP_FILE_HEAP_MAX_MIB : restricted_space ? SP_FILE_HEAP_BASE_MIB : 512;
    assert(sp_file_heap_start(directory, (size_t)limit_mib * MIB));
    check_observed_burst(expanded);
    check_bytes(expanded);
    check_slots();
    struct sp_file_archive_metrics after = sp_file_heap_get_archive_metrics();
    assert(after.charged_blocks == 0 && after.charged_bytes == 0);
    assert(rmdir(directory) == 0);
    puts("A16 archive byte and slot limits passed");
}
