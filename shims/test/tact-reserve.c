// Build on macOS with clang -O1 -fsanitize=undefined tact-reserve.c -o /tmp/tact-reserve.
// Example: /tmp/tact-reserve 4832 2784. Supply available MiB and the expected cap.
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mount.h>
#include <time.h>
#include <unistd.h>

#define MIB (1u << 20)
static const size_t small_tact_request = 52u * MIB + 16;
static const size_t large_tact_request = 80u * MIB + 16;
static size_t test_available_mib;
static pthread_mutex_t pause_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pause_cond = PTHREAD_COND_INITIALIZER;
static bool hold_preallocation, preallocation_started;
static unsigned mapping_attempts;
static _Atomic bool cancelled_thread_received_mapping;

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

static int observe_backing_file(char *name, int flags) {
    int fd = mkostemp(name, flags);
    pthread_mutex_lock(&pause_lock);
    ++mapping_attempts;
    pthread_cond_broadcast(&pause_cond);
    pthread_mutex_unlock(&pause_lock);
    return fd;
}

static int sparse_preallocation(int fd, int command, fstore_t *extent) {
    assert(fd >= 0 && command == F_PREALLOCATE && extent->fst_length > 0);
    pthread_mutex_lock(&pause_lock);
    if (hold_preallocation) {
        preallocation_started = true;
        pthread_cond_broadcast(&pause_cond);
        while (hold_preallocation) pthread_cond_wait(&pause_cond, &pause_lock);
    }
    pthread_mutex_unlock(&pause_lock);

    return 0;
}
#define fcntl(...) sparse_preallocation(__VA_ARGS__)
#define statfs(...) test_statfs(__VA_ARGS__)
#define fstatfs(...) test_fstatfs(__VA_ARGS__)
#define mkostemp(...) observe_backing_file(__VA_ARGS__)
#include "../system/spfileheap.c"
#undef statfs
#undef fstatfs
#undef mkostemp
#undef fcntl

static bool mapped(void *ptr) {
    assert(ptr);
    return malloc_zone_from_ptr(ptr) == &sp_file_zone;
}

static void *cancelled_tact_request(void *unused) {
    (void)unused;
    assert(!pthread_setname_np("TACT Task Thread"));
    void *result = sp_file_heap_malloc(small_tact_request, true);
    assert(mapped(result));
    pthread_cleanup_push(free, result);
    atomic_store(&cancelled_thread_received_mapping, true);
    pthread_testcancel();
    pthread_cleanup_pop(1);
    return NULL;
}

static void check_deferred_cancellation(void) {
    pthread_mutex_lock(&pause_lock);
    hold_preallocation = true;
    pthread_mutex_unlock(&pause_lock);
    pthread_t caller;
    assert(!pthread_create(&caller, NULL, cancelled_tact_request, NULL));

    pthread_mutex_lock(&pause_lock);
    struct timespec deadline;
    assert(!clock_gettime(CLOCK_REALTIME, &deadline));
    deadline.tv_sec += 5;
    while (!preallocation_started)
        assert(!pthread_cond_timedwait(&pause_cond, &pause_lock, &deadline));
    assert(!pthread_cancel(caller));
    hold_preallocation = false;
    pthread_cond_broadcast(&pause_cond);
    pthread_mutex_unlock(&pause_lock);

    void *exit_value;
    assert(!pthread_join(caller, &exit_value) && exit_value == PTHREAD_CANCELED);
    assert(atomic_load(&cancelled_thread_received_mapping));
    assert(!sp_file_heap_get_metrics().live_bytes && sp_zone_check(&sp_file_zone));
}

struct pending_request {
    void *result;
    bool returned;
};

static void *request_while_mapping(void *ctx) {
    struct pending_request *request = ctx;
    assert(!pthread_setname_np("TACT Task Thread"));
    void *result = sp_file_heap_malloc(48u * MIB + 16, true);
    pthread_mutex_lock(&pause_lock);
    request->result = result;
    request->returned = true;
    pthread_cond_broadcast(&pause_cond);
    pthread_mutex_unlock(&pause_lock);
    return NULL;
}

static void check_pending_slots(void) {
    struct pending_request calls[3] = {0};
    pthread_t workers[3];
    pthread_mutex_lock(&pause_lock);
    unsigned before = mapping_attempts;
    hold_preallocation = true;
    pthread_mutex_unlock(&pause_lock);

    assert(!pthread_create(&workers[0], NULL, request_while_mapping, &calls[0]));
    assert(!pthread_create(&workers[1], NULL, request_while_mapping, &calls[1]));
    pthread_mutex_lock(&pause_lock);
    struct timespec deadline;
    assert(!clock_gettime(CLOCK_REALTIME, &deadline));
    deadline.tv_sec += 5;
    while (mapping_attempts != before + 2)
        assert(!pthread_cond_timedwait(&pause_cond, &pause_lock, &deadline));
    pthread_mutex_unlock(&pause_lock);

    // All three requests would fit by bytes. Two reservations are already in flight.
    assert(!pthread_create(&workers[2], NULL, request_while_mapping, &calls[2]));
    pthread_mutex_lock(&pause_lock);
    while (!calls[2].returned && mapping_attempts == before + 2)
        assert(!pthread_cond_timedwait(&pause_cond, &pause_lock, &deadline));
    hold_preallocation = false;
    pthread_cond_broadcast(&pause_cond);
    pthread_mutex_unlock(&pause_lock);
    for (unsigned i = 0; i < 3; ++i) assert(!pthread_join(workers[i], NULL));
    assert(mapped(calls[0].result) && mapped(calls[1].result) && !mapped(calls[2].result));
    for (unsigned i = 0; i < 3; ++i) free(calls[i].result);
    assert(!sp_file_heap_get_metrics().live_bytes && sp_zone_check(&sp_file_zone));
}

static void check_runtime_disk_floor(void) {
    size_t saved = test_available_mib;
    test_available_mib = 2048;
    assert(!pthread_setname_np("TACT Task Thread"));
    void *first = sp_file_heap_malloc(small_tact_request, true);
    assert(!mapped(first));
    assert(!sp_file_heap_get_metrics().live_bytes);
    free(first);
    test_available_mib = saved;
    void *retry = sp_file_heap_malloc(small_tact_request, true);
    assert(mapped(retry));
    free(retry);
}

struct cancelled_resize {
    unsigned char *buffer;
    bool returned;
};

static void release_resize_buffer(void *context) {
    struct cancelled_resize *call = context;
    free(call->buffer);
}

static void *resize_with_pending_cancellation(void *context) {
    struct cancelled_resize *call = context;
    pthread_cleanup_push(release_resize_buffer, call);
    assert(!pthread_cancel(pthread_self()));
    unsigned char *grown = realloc(call->buffer, 54u * MIB);
    assert(mapped(grown) && grown[0] == 61);
    call->buffer = grown;
    call->returned = true;
    pthread_testcancel();
    pthread_cleanup_pop(1);
    return NULL;
}

static void check_resize_cancellation(void) {
    assert(!pthread_setname_np("TACT Task Thread"));
    unsigned char *old = sp_file_heap_malloc(small_tact_request, true);
    assert(mapped(old));
    void *peer = sp_file_heap_malloc(large_tact_request, true);
    assert(mapped(peer));
    old[0] = 61;
    unsigned char *shrunk = realloc(old, 64);
    assert(mapped(shrunk) && shrunk[0] == 61);

    struct cancelled_resize call = {.buffer = shrunk};
    pthread_t caller;
    assert(!pthread_create(&caller, NULL, resize_with_pending_cancellation, &call));
    void *exit_value;
    assert(!pthread_join(caller, &exit_value) && exit_value == PTHREAD_CANCELED);
    assert(call.returned && sp_tact_charge.blocks == 1);
    free(peer);
    assert(!sp_file_heap_get_metrics().live_bytes && sp_zone_check(&sp_file_zone));
}

int main(int argc, char **argv) {
    assert(argc == 3);
    test_available_mib = strtoul(argv[1], NULL, 10);
    size_t expected_cap = strtoul(argv[2], NULL, 10);
    char directory[] = "/tmp/sp-a16-tact-partition.XXXXXX";
    assert(mkdtemp(directory));
    size_t cap = sp_file_heap_start_profile(directory);
    assert(cap == expected_cap);
    if (cap == 2784) {
        void *shared = malloc_zone_malloc(&sp_file_zone, 2112u * MIB);
        assert(mapped(shared));
        assert(!pthread_setname_np("Disk Queue 0"));
        void *queue[16];
        for (size_t i = 0; i < 16; ++i) {
            queue[i] = sp_file_heap_malloc(32u * MIB, true);
            assert(mapped(queue[i]));
        }

        // A vacant TACT partition cannot be consumed by either of the original sections.
        assert(!malloc_zone_malloc(&sp_file_zone, 1));
        void *queue_overflow = sp_file_heap_malloc(32u * MIB, true);
        assert(!mapped(queue_overflow));
        free(queue_overflow);

        // Two retain requests must still be file-backed with the original pool sections full.
        assert(!pthread_setname_np("TACT Task Thread"));
        unsigned char *tact[2] = {
            sp_file_heap_malloc(large_tact_request, true),
            sp_file_heap_malloc(small_tact_request, true),
        };
        if (!mapped(tact[0]) || !mapped(tact[1])) {
            fprintf(stderr, "TACT lost file backing after filling the original shared and queue sections (profile %zu MiB)\n", cap);
            return 1;
        }
        void *overflow = sp_file_heap_malloc(small_tact_request, true);
        assert(!mapped(overflow));
        free(overflow);
        tact[1][0] = 42;
        errno = 0;
        assert(!realloc(tact[1], 56u * MIB) && errno == ENOMEM && tact[1][0] == 42);
        for (size_t i = 0; i < 2; ++i) free(tact[i]);

        // Three of these requests fit in 160 MiB, so rejection tests the slot cap alone.
        void *slot_a = sp_file_heap_malloc(48u * MIB + 16, true);
        void *slot_b = sp_file_heap_malloc(48u * MIB + 16, true);
        sp_zone_reinit_lock(&sp_file_zone);
        void *slot_c = sp_file_heap_malloc(48u * MIB + 16, true);
        assert(mapped(slot_a) && mapped(slot_b) && !mapped(slot_c));
        free(slot_c);

        // A replacement cannot use a third TACT slot, even when it fits by bytes.
        free(shared);
        unsigned char *old = slot_a;
        old[0] = 37;
        old[48u * MIB + 15] = 73;
        assert(!realloc(old, 100u * MIB) && mapped(old) && old[0] == 37);
        unsigned char *grown = malloc_zone_realloc(&sp_file_zone, old, 50u * MIB);
        assert(grown && mapped(grown) && grown[0] == 37 && grown[48u * MIB + 15] == 73);
        assert(sp_tact_charge.blocks == 1 && sp_zone_check(&sp_file_zone));
        errno = 0;
        assert(!realloc(grown, 120u * MIB) && errno == ENOMEM && grown[0] == 37);
        grown = malloc_zone_realloc(&sp_file_zone, grown, 54u * MIB);
        assert(mapped(grown) && grown[48u * MIB + 15] == 73 && sp_tact_charge.blocks == 2);
        malloc_zone_free(&sp_file_zone, grown);

        // Growth still prefers the TACT reserve when a slot is free.
        unsigned char *peer = slot_b;
        peer[0] = 47;
        grown = realloc(peer, 50u * MIB);
        assert(mapped(grown) && grown[0] == 47 && sp_tact_charge.blocks == 1);
        free(grown);

        for (size_t i = 0; i < 16; ++i) free(queue[i]);
        check_deferred_cancellation();
        check_pending_slots();
        check_runtime_disk_floor();
        check_resize_cancellation();
    } else {
        assert(!pthread_setname_np("TACT Task Thread"));
        void *old = sp_file_heap_malloc(large_tact_request, true);
        assert(!mapped(old));
        free(old);
    }
    assert(sp_zone_check(&sp_file_zone));
    assert(!sp_file_heap_get_metrics().live_bytes && !rmdir(directory));
    printf("capacity %zu MiB: fixture passed\n", cap);
}
