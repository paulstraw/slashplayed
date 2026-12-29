#include "spfileheap.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <unistd.h>

enum {
    SP_SHARED_BLOCKS = 384, SP_ARCHIVE_BLOCKS = 48, SP_LARGE_QUEUE_BLOCKS = 32,
    SP_TACT_BLOCKS = 2,
    SP_FILE_BLOCKS = SP_SHARED_BLOCKS + SP_LARGE_QUEUE_BLOCKS + SP_TACT_BLOCKS,
};
enum sp_buffer_class {
    SP_BUFFER_WORKER, SP_BUFFER_ARCHIVE, SP_BUFFER_LARGE_QUEUE, SP_BUFFER_TACT,
    SP_BUFFER_TACT_SHARED, // charged to the shared pool, with TACT resize rules
};
struct sp_file_charge {
    size_t bytes;
    unsigned blocks;
};
static const size_t sp_disk_floor = (size_t)2 << 30;
static const size_t sp_tact_max_size = 96u << 20;

struct sp_file_block {
    void *base;
    size_t size;
    size_t mapped;
    enum sp_buffer_class kind;
};

static malloc_zone_t sp_file_zone;
static os_unfair_lock sp_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock sp_disk_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool sp_ready;
static char sp_directory[PATH_MAX];
static size_t sp_page, sp_limit;
static size_t sp_archive_limit, sp_large_queue_limit, sp_tact_limit;
static size_t sp_pending_bytes;
static unsigned sp_pending_blocks;
// Charge counters include live mappings and reservations in flight.
static struct sp_file_charge sp_archive_charge, sp_large_queue_charge, sp_tact_charge;
static bool sp_destroyed;
// Bounded by the quotas below. A scan avoids allocating memory inside the zone.
static struct sp_file_block sp_blocks[SP_FILE_BLOCKS];
static malloc_statistics_t sp_stats;
static struct sp_file_heap_metrics sp_metrics;
static struct sp_file_archive_metrics sp_archive_metrics;
static struct sp_file_large_queue_metrics sp_large_queue_metrics;

static bool sp_has_space(const struct statfs *fs, size_t needed) {
    return fs->f_bsize && fs->f_bavail >= (needed + fs->f_bsize - 1) / fs->f_bsize;
}

static void sp_file_report_failure(const char *reason, size_t wanted, size_t in_use, int error) {
    static _Atomic unsigned reports;
    if (atomic_fetch_add_explicit(&reports, 1, memory_order_relaxed) >= 20) return;
    char line[180];
    int n = snprintf(line, sizeof line, "[sp:System] file heap rejection: %s bytes=%zu reserved_mib=%zu errno=%d\n",
                     reason, wanted, in_use >> 20, error);
    if (n > 0 && (size_t)n < sizeof line) write(STDERR_FILENO, line, (size_t)n);
}

static void *sp_map_buffer(size_t length) {
    char name[PATH_MAX];
    int count = snprintf(name, sizeof name, "%s/sp-fileheap.XXXXXX", sp_directory);
    if (count < 0 || (size_t)count >= sizeof name) return MAP_FAILED;
    int fd = mkostemp(name, O_CLOEXEC);
    if (fd < 0) {
        sp_file_report_failure("mkostemp", length, 0, errno);
        return MAP_FAILED;
    }

    struct statfs fs;
    fstore_t extent = {.fst_flags = F_ALLOCATEALL, .fst_posmode = F_PEOFPOSMODE, .fst_length = (off_t)length};
    void *p = MAP_FAILED;
    // Reserve real disk blocks before returning writable pages. A sparse file could run out of
    // storage on a later write, where the allocator can no longer fall back.
    int unlinked;
    do { unlinked = unlink(name); } while (unlinked && errno == EINTR);
    // Keep this check and preallocation together across callers of the file heap.
    os_unfair_lock_lock(&sp_disk_lock);
    const char *reason = NULL;
    if (unlinked) reason = "unlink";
    else if (fstatfs(fd, &fs)) reason = "fstatfs";
    else if (!sp_has_space(&fs, sp_disk_floor + length)) { errno = ENOSPC; reason = "free-space-floor"; }
    else if (fcntl(fd, F_PREALLOCATE, &extent)) reason = "F_PREALLOCATE";
    os_unfair_lock_unlock(&sp_disk_lock);
    if (!reason) {
        if (ftruncate(fd, (off_t)length)) reason = "ftruncate";
        else {
            p = mmap(NULL, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (p == MAP_FAILED) reason = "mmap";
        }
    }
    int error = errno;
    close(fd);
    if (unlinked) unlink(name);
    if (reason) sp_file_report_failure(reason, length, 0, error);
    return p;
}

static void sp_charge_buffer(enum sp_buffer_class kind, size_t length, bool add) {
    struct sp_file_charge *charge;
    if (kind == SP_BUFFER_ARCHIVE) charge = &sp_archive_charge;
    else if (kind == SP_BUFFER_LARGE_QUEUE) charge = &sp_large_queue_charge;
    else if (kind == SP_BUFFER_TACT) charge = &sp_tact_charge;
    else return;
    if (add) {
        ++charge->blocks;
        charge->bytes += length;
        if (kind == SP_BUFFER_LARGE_QUEUE && charge->bytes > sp_large_queue_metrics.peak_charged_bytes)
            sp_large_queue_metrics.peak_charged_bytes = charge->bytes;
    } else {
        --charge->blocks;
        charge->bytes -= length;
    }
}

static void *sp_file_allocate(size_t size, enum sp_buffer_class kind) {
    if (size > sp_limit) { errno = ENOMEM; return NULL; }
    size_t length = ((size ? size : 1) + sp_page - 1) & ~(sp_page - 1);
    os_unfair_lock_lock(&sp_lock);
    size_t used = sp_stats.size_allocated + sp_pending_bytes;
    unsigned blocks = sp_stats.blocks_in_use + sp_pending_blocks;
    bool archive_full = kind == SP_BUFFER_ARCHIVE && (sp_archive_charge.blocks >= SP_ARCHIVE_BLOCKS ||
                        length > sp_archive_limit - sp_archive_charge.bytes);
    bool full;
    if (!sp_large_queue_limit) {
        full = blocks >= SP_SHARED_BLOCKS || length > sp_limit - used;
    } else if (kind == SP_BUFFER_LARGE_QUEUE) {
        full = sp_large_queue_charge.blocks >= SP_LARGE_QUEUE_BLOCKS ||
               length > sp_large_queue_limit - sp_large_queue_charge.bytes;
    } else if (kind == SP_BUFFER_TACT) {
        full = sp_tact_charge.blocks >= SP_TACT_BLOCKS || length > sp_tact_limit - sp_tact_charge.bytes;
    } else {
        size_t shared_limit = sp_limit - sp_large_queue_limit - sp_tact_limit;
        size_t shared_used = used - sp_large_queue_charge.bytes - sp_tact_charge.bytes;
        unsigned shared_blocks = blocks - sp_large_queue_charge.blocks - sp_tact_charge.blocks;
        full = shared_blocks >= SP_SHARED_BLOCKS || length > shared_limit - shared_used;
    }
    // Rejection logging and backing syscalls can be cancellation points inside malloc.
    int cancel_state;
    pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancel_state);
    if (sp_destroyed || full || archive_full) {
        const char *reason = archive_full ? "archive-quota-or-slots" : "quota-or-slots";
        if (!archive_full && sp_large_queue_limit && kind == SP_BUFFER_LARGE_QUEUE)
            reason = "large-queue-quota-or-slots";
        if (kind == SP_BUFFER_TACT) reason = "tact-quota-or-slots";
        os_unfair_lock_unlock(&sp_lock);
        sp_file_report_failure(reason, length, used, ENOMEM);
        pthread_setcancelstate(cancel_state, NULL);
        errno = ENOMEM;
        return NULL;
    }
    ++sp_pending_blocks;
    sp_pending_bytes += length;
    sp_charge_buffer(kind, length, true);
    os_unfair_lock_unlock(&sp_lock);

    void *p = sp_map_buffer(length);

    os_unfair_lock_lock(&sp_lock);
    --sp_pending_blocks;
    sp_pending_bytes -= length;
    if (p != MAP_FAILED && sp_destroyed) {
        munmap(p, length);
        p = MAP_FAILED;
    }
    if (p != MAP_FAILED) {
        unsigned i = 0;
        while (sp_blocks[i].base) ++i; // the reservation guarantees an empty slot
        sp_blocks[i] = (struct sp_file_block){p, size ? size : 1, length, kind};
        ++sp_stats.blocks_in_use;
        sp_stats.size_allocated += length;
        if (sp_metrics.peak_bytes < sp_stats.size_allocated) sp_metrics.peak_bytes = sp_stats.size_allocated;
        sp_stats.size_in_use += sp_blocks[i].size;
        if (sp_stats.max_size_in_use < sp_stats.size_in_use) sp_stats.max_size_in_use = sp_stats.size_in_use;
    } else {
        sp_charge_buffer(kind, length, false);
    }
    os_unfair_lock_unlock(&sp_lock);
    pthread_setcancelstate(cancel_state, NULL);
    if (p != MAP_FAILED) return p;
    errno = ENOMEM;
    return NULL;
}

static void *sp_zone_malloc(malloc_zone_t *zone, size_t size) {
    (void)zone;
    return sp_file_allocate(size, SP_BUFFER_WORKER);
}

static struct sp_file_block *sp_find_block(const void *p) {
    for (unsigned i = 0; i < SP_FILE_BLOCKS; ++i)
        if (sp_blocks[i].base == p) return &sp_blocks[i];
    return NULL;
}

static size_t sp_zone_size(malloc_zone_t *zone, const void *p) {
    (void)zone;
    if (!p || ((uintptr_t)p & (sp_page - 1))) return 0;
    os_unfair_lock_lock(&sp_lock);
    struct sp_file_block *block = sp_find_block(p);
    size_t size = block ? block->size : 0;
    os_unfair_lock_unlock(&sp_lock);
    return size;
}

static boolean_t sp_zone_claimed(malloc_zone_t *zone, void *p) {
    (void)zone;
    bool claimed = false;
    os_unfair_lock_lock(&sp_lock);
    for (unsigned i = 0; i < SP_FILE_BLOCKS && !claimed; ++i)
        claimed = (uintptr_t)p - (uintptr_t)sp_blocks[i].base < sp_blocks[i].mapped;
    os_unfair_lock_unlock(&sp_lock);
    return claimed;
}

static bool sp_unmap_block(struct sp_file_block *block) {
    // Keep ownership and the disk charge if munmap fails.
    if (munmap(block->base, block->mapped)) return false;
    --sp_stats.blocks_in_use;
    sp_stats.size_in_use -= block->size;
    sp_stats.size_allocated -= block->mapped;
    sp_charge_buffer(block->kind, block->mapped, false);
    *block = (struct sp_file_block){0};
    return true;
}

static bool sp_release(void *p) {
    os_unfair_lock_lock(&sp_lock);
    struct sp_file_block *block = sp_find_block(p);
    bool released = block && sp_unmap_block(block);
    os_unfair_lock_unlock(&sp_lock);
    return released;
}

static void sp_zone_free(malloc_zone_t *zone, void *p) {
    (void)zone;
    if (!p) return;
    int saved = errno;
    sp_release(p);
    errno = saved;
}

static void *sp_zone_realloc(malloc_zone_t *zone, void *old, size_t size) {
    if (!old) return sp_zone_malloc(zone, size);
    size_t requested = size ? size : 1;
    os_unfair_lock_lock(&sp_lock);
    struct sp_file_block *block = sp_find_block(old);
    if (!block) {
        os_unfair_lock_unlock(&sp_lock);
        errno = EINVAL;
        return NULL;
    }
    size_t old_size = block->size;
    enum sp_buffer_class kind = block->kind;
    if (requested <= block->mapped) {
        sp_stats.size_in_use = sp_stats.size_in_use - old_size + requested;
        block->size = requested;
        if (sp_stats.max_size_in_use < sp_stats.size_in_use) sp_stats.max_size_in_use = sp_stats.size_in_use;
        os_unfair_lock_unlock(&sp_lock);
        return old;
    }
    os_unfair_lock_unlock(&sp_lock);
    bool tact = kind == SP_BUFFER_TACT || kind == SP_BUFFER_TACT_SHARED;
    int saved = errno, cancel_state;
    // Keep cancellation deferred until the replacement and old mapping have settled.
    if (tact) pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancel_state);
    void *p = sp_file_allocate(size, tact ? SP_BUFFER_TACT : kind);
    // The old TACT mapping takes a slot until the copy completes. The shared quota can serve its replacement.
    if (!p && tact && requested <= sp_tact_max_size)
        p = sp_file_allocate(size, SP_BUFFER_TACT_SHARED);
    if (p) {
        memcpy(p, old, old_size);
        if (!sp_release(old)) {
            sp_zone_free(zone, p);
            p = NULL;
            errno = ENOMEM;
        }
    }
    if (tact) {
        pthread_setcancelstate(cancel_state, NULL);
        if (p) errno = saved;
    }
    return p;
}

static void *sp_zone_calloc(malloc_zone_t *zone, size_t count, size_t size) {
    size_t total;
    if (__builtin_mul_overflow(count, size, &total)) { errno = ENOMEM; return NULL; }
    return sp_zone_malloc(zone, total);
}

static void sp_zone_destroy(malloc_zone_t *zone) {
    (void)zone;
    atomic_store(&sp_ready, false);
    os_unfair_lock_lock(&sp_lock);
    sp_destroyed = true;
    for (unsigned i = 0; i < SP_FILE_BLOCKS; ++i)
        if (sp_blocks[i].base) sp_unmap_block(&sp_blocks[i]);
    os_unfair_lock_unlock(&sp_lock);
}

static kern_return_t sp_zone_enumerate(task_t task, void *context, unsigned mask, vm_address_t zone_address,
                                       memory_reader_t reader, vm_range_recorder_t recorder) {
    vm_range_t used[SP_FILE_BLOCKS], regions[SP_FILE_BLOCKS];
    struct sp_file_block *blocks = sp_blocks;
    unsigned n = 0;
    bool local = !reader || (task == mach_task_self() && zone_address == (vm_address_t)&sp_file_zone);
    if (local) {
        os_unfair_lock_lock(&sp_lock);
    } else {
        void *copy;
        kern_return_t result = reader(task, zone_address + ((uintptr_t)sp_blocks - (uintptr_t)&sp_file_zone),
                                      sizeof sp_blocks, &copy);
        if (result != KERN_SUCCESS) return result;
        blocks = copy;
    }
    for (unsigned i = 0; i < SP_FILE_BLOCKS; ++i) {
        if (!blocks[i].base) continue;
        used[n] = (vm_range_t){(vm_address_t)blocks[i].base, blocks[i].size};
        regions[n++] = (vm_range_t){(vm_address_t)blocks[i].base, blocks[i].mapped};
    }
    if (local) os_unfair_lock_unlock(&sp_lock);
    if (n && (mask & MALLOC_PTR_IN_USE_RANGE_TYPE)) recorder(task, context, MALLOC_PTR_IN_USE_RANGE_TYPE, used, n);
    if (n && (mask & MALLOC_PTR_REGION_RANGE_TYPE)) recorder(task, context, MALLOC_PTR_REGION_RANGE_TYPE, regions, n);
    return KERN_SUCCESS;
}

static size_t sp_zone_good_size(malloc_zone_t *zone, size_t size) { (void)zone; return size ? size : 1; }
static void sp_zone_log(malloc_zone_t *zone, void *p) { (void)zone; (void)p; }
static void sp_zone_lock(malloc_zone_t *zone) { (void)zone; os_unfair_lock_lock(&sp_lock); }
static void sp_zone_unlock(malloc_zone_t *zone) { (void)zone; os_unfair_lock_unlock(&sp_lock); }
static void sp_zone_reinit_lock(malloc_zone_t *zone) {
    (void)zone;
    sp_lock = OS_UNFAIR_LOCK_INIT;
    sp_disk_lock = OS_UNFAIR_LOCK_INIT;
    sp_pending_blocks = 0;
    sp_pending_bytes = 0;
    sp_archive_charge = (struct sp_file_charge){0};
    sp_large_queue_charge = (struct sp_file_charge){0};
    sp_tact_charge = (struct sp_file_charge){0};
    for (unsigned i = 0; i < SP_FILE_BLOCKS; ++i)
        if (sp_blocks[i].base) sp_charge_buffer(sp_blocks[i].kind, sp_blocks[i].mapped, true);
}

static void sp_zone_statistics(malloc_zone_t *zone, malloc_statistics_t *out) {
    sp_zone_lock(zone);
    *out = sp_stats;
    sp_zone_unlock(zone);
}

static boolean_t sp_zone_check(malloc_zone_t *zone) {
    unsigned count = 0;
    size_t mapped = 0, used = 0;
    sp_zone_lock(zone);
    for (unsigned i = 0; i < SP_FILE_BLOCKS; ++i) {
        if (!sp_blocks[i].base) continue;
        ++count;
        mapped += sp_blocks[i].mapped;
        used += sp_blocks[i].size;
    }
    bool ok = count == sp_stats.blocks_in_use && mapped == sp_stats.size_allocated && used == sp_stats.size_in_use;
    sp_zone_unlock(zone);
    return ok;
}

static void sp_zone_print(malloc_zone_t *zone, boolean_t verbose) {
    (void)verbose;
    malloc_statistics_t stats;
    sp_zone_statistics(zone, &stats);
    malloc_printf("Slashplayed file buffers: %d live, %d KiB mapped\n",
                  (int)stats.blocks_in_use, (int)(stats.size_allocated >> 10));
}

static malloc_introspection_t sp_introspection = {
    .enumerator = sp_zone_enumerate, .good_size = sp_zone_good_size, .check = sp_zone_check,
    .print = sp_zone_print, .log = sp_zone_log, .force_lock = sp_zone_lock,
    .force_unlock = sp_zone_unlock, .statistics = sp_zone_statistics, .reinit_lock = sp_zone_reinit_lock,
};

static malloc_zone_t sp_file_zone = {
    .size = sp_zone_size, .malloc = sp_zone_malloc, .calloc = sp_zone_calloc, .valloc = sp_zone_malloc,
    .free = sp_zone_free, .realloc = sp_zone_realloc, .destroy = sp_zone_destroy,
    .zone_name = "Slashplayed file buffers", .introspect = &sp_introspection, .version = 10,
    .claimed_address = sp_zone_claimed,
};

bool sp_file_heap_start(const char *directory, size_t limit) {
    if (atomic_load(&sp_ready)) return true;
    struct statfs fs;
    size_t page = (size_t)getpagesize();
    const size_t shared_limit = (size_t)SP_FILE_HEAP_MAX_MIB << 20;
    const size_t max_limit = (size_t)SP_FILE_HEAP_TACT_PROFILE_MIB << 20;
    bool tact_profile = limit == max_limit;
    if (sp_destroyed || !directory || !*directory || limit < page ||
        (!tact_profile && limit > ((size_t)SP_FILE_HEAP_RESERVED_MIB << 20)) ||
        statfs(directory, &fs) || !sp_has_space(&fs, sp_disk_floor + limit))
        return false;
    if (strlcpy(sp_directory, directory, sizeof sp_directory) >= sizeof sp_directory) return false;
    sp_page = page;
    sp_limit = limit & ~(page - 1);
    const size_t base_limit = (size_t)SP_FILE_HEAP_BASE_MIB << 20;
    // Keep the worker and archive pool whole. A larger profile gives Disk Queue its own capacity.
    sp_tact_limit = tact_profile ? (size_t)SP_FILE_HEAP_TACT_RESERVE_MIB << 20 : 0;
    sp_large_queue_limit = sp_limit > shared_limit ? sp_limit - shared_limit - sp_tact_limit : 0;
    size_t shared = sp_limit - sp_large_queue_limit - sp_tact_limit;
    sp_archive_limit = (320u << 20) + (shared > base_limit ? shared - base_limit : 0);
    // Test the storage and the native owner lookup before handing any pointers to the guest.
    void *probe = sp_zone_malloc(&sp_file_zone, 1);
    if (!probe) return false;
    malloc_zone_register(&sp_file_zone);
    bool registered = malloc_zone_from_ptr(probe) == &sp_file_zone;
    sp_zone_free(&sp_file_zone, probe);
    if (!registered) {
        malloc_zone_unregister(&sp_file_zone);
        sp_zone_destroy(&sp_file_zone);
        return false;
    }
    atomic_store(&sp_ready, true);
    return true;
}

size_t sp_file_heap_start_profile(const char *directory) {
    if (sp_file_heap_start(directory, (size_t)SP_FILE_HEAP_TACT_PROFILE_MIB << 20) ||
        sp_file_heap_start(directory, (size_t)SP_FILE_HEAP_RESERVED_MIB << 20) ||
        sp_file_heap_start(directory, (size_t)SP_FILE_HEAP_MAX_MIB << 20) ||
        sp_file_heap_start(directory, (size_t)SP_FILE_HEAP_BASE_MIB << 20)) return sp_limit >> 20;
    return 0;
}

static bool sp_named_thread(const char *prefix) {
    char name[64];
    size_t prefix_size = strlen(prefix);
    if (pthread_getname_np(pthread_self(), name, sizeof name) || strncmp(name, prefix, prefix_size))
        return false;
    const char *number = name + prefix_size;
    size_t digits = strspn(number, "0123456789");
    return digits && !number[digits];
}

static bool sp_worker_buffer(size_t size) {
    if (!((size >= 5593500 && size <= 5595000) || (size >= 11184500 && size <= 11186000))) return false;
    return sp_named_thread("ThreadPool Low ");
}

static bool sp_archive_buffer(size_t size) {
    // These Disk Queue classes received writes from archive reads in the device trace.
    const size_t mib = 1u << 20;
    if (size % mib != 592) return false;
    size_t payload = size / mib;
    if (payload != 6 && payload != 8 && payload != 12 && payload != 16 && payload != 24) return false;
    return sp_named_thread("Disk Queue ");
}

static bool sp_archive_worker_buffer(size_t size) {
    const size_t mib = 1u << 20;
    if (size % mib != 592) return false;
    size_t payload = size / mib;
    if (payload == 16 || payload == 24) {
        char name[64];
        if (!pthread_getname_np(pthread_self(), name, sizeof name) && !strcmp(name, "TACT Task Thread"))
            return true;
    }
    if ((payload == 6 || payload == 8 || payload == 12 || payload == 24) &&
        sp_named_thread("ThreadPool Mid ")) return true;
    return (payload == 3 || payload == 8 || payload == 12) && sp_named_thread("ThreadPool High ");
}

static bool sp_tact_buffer(size_t size) {
    if (!sp_tact_limit || size < (48u << 20) || size > sp_tact_max_size || size % 64 != 16)
        return false;
    char name[64];
    return !pthread_getname_np(pthread_self(), name, sizeof name) && !strcmp(name, "TACT Task Thread");
}

void *sp_file_heap_malloc(size_t size, bool guest) {
    bool ready = guest && atomic_load_explicit(&sp_ready, memory_order_acquire);
    bool queue = ready && sp_archive_buffer(size);
    bool archive_worker = ready && !queue && sp_archive_worker_buffer(size);
    const size_t mib = 1u << 20;
    bool large_queue = ready && size >= 16*mib && size <= 32*mib &&
                       size % mib != 592 && sp_named_thread("Disk Queue ");
    bool tact_retained = ready && sp_tact_buffer(size);
    if (queue || archive_worker || large_queue || tact_retained || (ready && sp_worker_buffer(size))) {
        int saved = errno;
        enum sp_buffer_class kind = SP_BUFFER_WORKER;
        if (queue || archive_worker) kind = SP_BUFFER_ARCHIVE;
        if (large_queue) kind = SP_BUFFER_LARGE_QUEUE;
        if (tact_retained) kind = SP_BUFFER_TACT;
        void *p = sp_file_allocate(size, kind);
        os_unfair_lock_lock(&sp_lock);
        if (p) {
            ++sp_metrics.mapped;
            if (queue) ++sp_archive_metrics.queue_maps;
            if (archive_worker) ++sp_archive_metrics.archive_worker_maps;
            if (large_queue) ++sp_large_queue_metrics.maps;
        } else {
            ++sp_metrics.fallbacks;
            if (queue) ++sp_archive_metrics.queue_fallbacks;
            if (archive_worker) ++sp_archive_metrics.archive_worker_fallbacks;
            if (large_queue) ++sp_large_queue_metrics.fallbacks;
        }
        os_unfair_lock_unlock(&sp_lock);
        errno = saved;
        if (p) return p;
    }
    return malloc(size);
}

struct sp_file_heap_metrics sp_file_heap_get_metrics(void) {
    os_unfair_lock_lock(&sp_lock);
    struct sp_file_heap_metrics result = sp_metrics;
    result.live_bytes = sp_stats.size_allocated;
    os_unfair_lock_unlock(&sp_lock);
    return result;
}

struct sp_file_archive_metrics sp_file_heap_get_archive_metrics(void) {
    os_unfair_lock_lock(&sp_lock);
    struct sp_file_archive_metrics result = sp_archive_metrics;
    result.charged_bytes = sp_archive_charge.bytes;
    result.charged_blocks = sp_archive_charge.blocks;
    os_unfair_lock_unlock(&sp_lock);
    return result;
}

struct sp_file_large_queue_metrics sp_file_heap_get_large_queue_metrics(void) {
    os_unfair_lock_lock(&sp_lock);
    struct sp_file_large_queue_metrics result = sp_large_queue_metrics;
    result.charged_bytes = sp_large_queue_charge.bytes;
    result.charged_blocks = sp_large_queue_charge.blocks;
    os_unfair_lock_unlock(&sp_lock);
    return result;
}
