// Exercise real Darwin mappings without preallocating gigabytes on the test host.
#include <assert.h>
#include <fcntl.h>
#include <errno.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <time.h>
#include <unistd.h>

#define MIB (1u << 20)
static bool pause_next_mapping, mapping_paused;
static size_t test_available_mib;
static pthread_mutex_t pause_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pause_cond = PTHREAD_COND_INITIALIZER;

static int test_statfs(const char *path, struct statfs *status) {
    int result = statfs(path, status);
    if (!result) status->f_bavail = test_available_mib * MIB / status->f_bsize;
    return result;
}

static int test_fstatfs(int fd, struct statfs *status) {
    int result = fstatfs(fd, status);
    if (!result) status->f_bavail = test_available_mib * MIB / status->f_bsize;
    return result;
}

static int test_fcntl(int fd, int command, fstore_t *extent) {
    assert(fd >= 0 && command == F_PREALLOCATE && extent->fst_length > 0);
    pthread_mutex_lock(&pause_lock);
    if (!pause_next_mapping) {
        pthread_mutex_unlock(&pause_lock);
        return 0;
    }
    pause_next_mapping = false;
    mapping_paused = true;
    int cancel_state;
    assert(!pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancel_state));
    pthread_cond_broadcast(&pause_cond);
    while (mapping_paused) pthread_cond_wait(&pause_cond, &pause_lock);
    pthread_mutex_unlock(&pause_lock);
    assert(!pthread_setcancelstate(cancel_state, NULL));
    pthread_testcancel();
    errno = ENOSPC;
    return -1;
}

#define fcntl(...) test_fcntl(__VA_ARGS__)
#define statfs(...) test_statfs(__VA_ARGS__)
#define fstatfs(...) test_fstatfs(__VA_ARGS__)
#include "../system/spfileheap.c"
#undef fstatfs
#undef statfs
#undef fcntl

static bool mapped(void *ptr) {
    assert(ptr);
    return malloc_zone_from_ptr(ptr) == &sp_file_zone;
}

static void *allocate_queue_block(void *bytes) {
    assert(!pthread_setname_np("Disk Queue 1"));
    void *result = sp_file_heap_malloc(*(const size_t *)bytes, true);
    assert(!mapped(result));
    free(result);
    pthread_testcancel();
    return NULL;
}

int main(int argc, char **argv) {
    bool isolate = argc == 2 && !strcmp(argv[1], "isolate");
    bool legacy = argc == 2 && !strcmp(argv[1], "legacy");
    test_available_mib = isolate ? 4672 : legacy ? 4128 : 4300;
    const size_t old_limit = 2112u * MIB, extra_limit = 512u * MIB;
    const size_t archive_size = 24u * MIB + 592;
    const size_t block_size = 32u * MIB;
    char dir[] = "/tmp/sp-a16-queue-reserve-test.XXXXXX";
    assert(mkdtemp(dir));
    const size_t actual_mib = sp_file_heap_start_profile(dir);
    assert(actual_mib == (isolate ? 2624 : legacy ? 2048 : 2112));
    assert(sp_file_heap_start_profile(dir) == actual_mib);

    void *worker = malloc_zone_malloc(&sp_file_zone, 1856u*MIB);
    assert(mapped(worker));
    assert(!pthread_setname_np("Disk Queue 0"));
    void *archive = sp_file_heap_malloc(archive_size, true);
    assert(mapped(archive));
    assert(sp_file_heap_get_archive_metrics().charged_blocks==1);
    unsigned char *queue[16];
    unsigned file_count = 0;
    for (unsigned i = 0; i < 12; ++i) {
        queue[i] = sp_file_heap_malloc(block_size, true);
        if (mapped(queue[i])) ++file_count;
    }
    assert(file_count == (isolate ? 12 : legacy ? 5 : 7));
    if (isolate) {
        for (unsigned i = 12; i < 16; ++i) {
            queue[i] = sp_file_heap_malloc(block_size, true);
            assert(mapped(queue[i]));
        }
        void *overflow = sp_file_heap_malloc(block_size, true);
        assert(!mapped(overflow));
        free(overflow);
        const size_t archive_rounded = (archive_size+getpagesize()-1)&~((size_t)getpagesize()-1);
        void *remaining_worker = malloc_zone_malloc(&sp_file_zone, old_limit-1856u*MIB-archive_rounded);
        assert(mapped(remaining_worker));
        assert(!malloc_zone_malloc(&sp_file_zone, 1));
        assert(sp_file_heap_get_metrics().live_bytes == old_limit+extra_limit);
        assert(sp_file_heap_get_large_queue_metrics().charged_bytes == extra_limit);
        free(remaining_worker);

        // Even when ordinary capacity is free, resizing an isolated block must obey its class limit.
        queue[0][0]=42;
        assert(!pthread_setname_np("ThreadPool Low 0"));
        assert(!realloc(queue[0],34u*MIB) && queue[0][0]==42);
        free(queue[15]);
        free(queue[14]);
        queue[0]=realloc(queue[0],34u*MIB);
        assert(mapped(queue[0]) && queue[0][0]==42);
        sp_zone_reinit_lock(&sp_file_zone);
        assert(!pthread_setname_np("Disk Queue 0"));
        pthread_mutex_lock(&pause_lock);
        pause_next_mapping = true;
        pthread_mutex_unlock(&pause_lock);
        pthread_t attempt;
        assert(!pthread_create(&attempt, NULL, allocate_queue_block, (void *)&block_size));
        pthread_mutex_lock(&pause_lock);
        struct timespec deadline;
        assert(!clock_gettime(CLOCK_REALTIME, &deadline));
        deadline.tv_sec += 5;
        while (!mapping_paused) assert(!pthread_cond_timedwait(&pause_cond, &pause_lock, &deadline));
        pthread_mutex_unlock(&pause_lock);

        // The outstanding preallocation counts against the quota even before it maps.
        assert(sp_file_heap_get_large_queue_metrics().charged_bytes == 482u*MIB);
        void *concurrent = sp_file_heap_malloc(block_size,true);
        assert(!mapped(concurrent));
        free(concurrent);
        pthread_mutex_lock(&pause_lock);
        assert(!pthread_cancel(attempt));
        mapping_paused = false;
        pthread_cond_broadcast(&pause_cond);
        pthread_mutex_unlock(&pause_lock);
        void *failed;
        assert(!pthread_join(attempt, &failed));
        assert(failed == PTHREAD_CANCELED);
        assert(sp_file_heap_get_large_queue_metrics().charged_bytes == 450u*MIB);
        queue[14]=sp_file_heap_malloc(block_size,true);
        assert(mapped(queue[14]));
        queue[15]=NULL;
        assert(sp_zone_check(&sp_file_zone));
    }
    for (unsigned i=0;i<(isolate?16:12);++i) free(queue[i]);
    free(worker);
    free(archive);
    assert(sp_file_heap_get_metrics().live_bytes==0);
    assert(sp_file_heap_get_large_queue_metrics().charged_blocks==0);
    assert(sp_file_heap_get_archive_metrics().charged_blocks==0);
    assert(sp_zone_check(&sp_file_zone));
    if (isolate) {
        void *workers[384], *queued[32];
        for (unsigned i = 0; i < 384; ++i) {
            workers[i] = malloc_zone_malloc(&sp_file_zone, 1);
            assert(mapped(workers[i]));
        }
        assert(!malloc_zone_malloc(&sp_file_zone, 1));
        for (unsigned i = 0; i < 32; ++i) {
            queued[i] = sp_file_heap_malloc(16u*MIB, true);
            assert(mapped(queued[i]));
        }
        assert(sp_file_heap_get_large_queue_metrics().charged_blocks == 32);
        assert(sp_zone_check(&sp_file_zone));
        for (unsigned i = 0; i < 32; ++i) free(queued[i]);
        for (unsigned i = 0; i < 384; ++i) free(workers[i]);
        assert(sp_file_heap_get_metrics().live_bytes == 0);
    }
    assert(!rmdir(dir));
}
