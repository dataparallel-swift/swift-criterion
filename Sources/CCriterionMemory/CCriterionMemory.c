// Copyright (c) 2026 The swift-criterion authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// The macOS allocation callback is adapted from swift-tracy.
// See docs/EXTRACTION.md for provenance.
#include "include/CCriterionMemory.h"

#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_int installed;
static int active;
static uint32_t permanent_errors;
static criterion_memory_snapshot scope;
static uint64_t live_bytes;
static uint64_t peak_bytes;

// fork() copies the lock in whatever state another thread left it, so the
// prepare handler takes it and both sides release it. Other libraries' fork
// handlers can allocate and free on the forking thread inside that window.
// Those calls keep full bookkeeping under the lock their thread already holds,
// rather than deadlocking on it or dropping evidence. The owner is one
// lock-free atomic, zero outside the window, so any thread may read it inside
// an allocator hook; only the owner can ever match its own identity.
static atomic_uintptr_t fork_owner;

static uintptr_t thread_identity(void) {
    return (uintptr_t)pthread_self();
}

// Returns whether the caller must unlock.
static int lock_bookkeeping(void) {
    if (atomic_load(&fork_owner) == thread_identity()) {
        return 0;
    }
    pthread_mutex_lock(&lock);
    return 1;
}

static void unlock_bookkeeping(int locked) {
    if (locked) {
        pthread_mutex_unlock(&lock);
    }
}

static void prepare_fork(void) {
    pthread_mutex_lock(&lock);
    atomic_store(&fork_owner, thread_identity());
}

static void finish_fork(void) {
    atomic_store(&fork_owner, 0);
    pthread_mutex_unlock(&lock);
}

static void add(uint64_t *value, uint64_t increment) {
    if (increment > UINT64_MAX - *value) {
        permanent_errors |= CRITERION_MEMORY_OVERFLOW;
    } else {
        *value += increment;
    }
}
static void allocation(size_t requested) {
    if (active) {
        add(&scope.events, 1);
        add(&scope.requested_bytes, requested);
    }
}

#if defined(__linux__) && defined(__GLIBC__)
#include <malloc.h>
#include <stdlib.h>
#include <sys/mman.h>

// Track only allocations observed after install; earlier pointers are ignored
// on free. The ledger starts in fixed BSS storage and grows by doubling into
// mmap'd memory, so bookkeeping never re-enters the allocator. Keeping the load
// factor at most one half keeps linear probes short and guarantees an empty
// slot. Backward-shift deletion prevents tombstones accumulating over long runs.
// Failed growth invalidates evidence permanently; ledger work then stops, so an
// invalid run fails promptly instead of scanning a saturated table.
#ifndef CRITERION_MEMORY_INITIAL_SLOTS
#define CRITERION_MEMORY_INITIAL_SLOTS 4096
#endif
#ifndef CRITERION_MEMORY_MAX_SLOTS
#define CRITERION_MEMORY_MAX_SLOTS ((size_t)1 << 30)
#endif

_Static_assert(
  CRITERION_MEMORY_INITIAL_SLOTS >= 2 && (CRITERION_MEMORY_INITIAL_SLOTS & (CRITERION_MEMORY_INITIAL_SLOTS - 1)) == 0,
  "initial ledger capacity must be a power of two"
);
_Static_assert(
  CRITERION_MEMORY_MAX_SLOTS >= CRITERION_MEMORY_INITIAL_SLOTS && CRITERION_MEMORY_MAX_SLOTS <= UINT32_MAX &&
    (CRITERION_MEMORY_MAX_SLOTS & (CRITERION_MEMORY_MAX_SLOTS - 1)) == 0,
  "maximum ledger capacity must be a power of two between the initial capacity and UINT32_MAX"
);

struct entry {
  uintptr_t pointer;
  size_t usable;
};

static struct entry initial_ledger[CRITERION_MEMORY_INITIAL_SLOTS];
static struct entry *ledger = initial_ledger;
static size_t capacity = CRITERION_MEMORY_INITIAL_SLOTS;
static size_t maximum_capacity = CRITERION_MEMORY_MAX_SLOTS;
static size_t entries;

// Fibonacci hashing keeps the high bits of the product, so every address bit
// influences the slot; aligned or arena-strided pointers do not cluster.
static size_t bucket(uintptr_t pointer) {
    return (size_t)(((uint64_t)pointer * UINT64_C(11400714819323198485)) >> (64 - __builtin_ctzll(capacity)));
}

static void place(struct entry item) {
    size_t slot = bucket(item.pointer);
    while (ledger[slot].pointer) {
        slot = (slot + 1) & (capacity - 1);
    }
    ledger[slot] = item;
}

// Rehashing is linear in the live entries but happens only when capacity doubles.
static int grow(void) {
    if (capacity >= maximum_capacity) return 0;
    int saved_errno = errno;
    size_t next = capacity * 2;
    void *memory = mmap(NULL, next * sizeof(struct entry), PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    errno = saved_errno;
    if (memory == MAP_FAILED) return 0;
    struct entry *old = ledger;
    size_t old_capacity = capacity;
    ledger = memory;
    capacity = next;
    for (size_t slot = 0; slot < old_capacity; slot++) {
        if (old[slot].pointer) place(old[slot]);
    }
    if (old != initial_ledger) munmap(old, old_capacity * sizeof(struct entry));
    errno = saved_errno;
    return 1;
}

static void insert(void *pointer) {
    if (!pointer || (permanent_errors & CRITERION_MEMORY_CAPACITY)) return;
    if (entries + 1 > capacity / 2 && !grow()) {
        permanent_errors |= CRITERION_MEMORY_CAPACITY;
        return;
    }

    uintptr_t key = (uintptr_t)pointer;
    size_t slot = bucket(key);
    while (ledger[slot].pointer) {
        if (ledger[slot].pointer == key) {
            permanent_errors |= CRITERION_MEMORY_PROTOCOL;
            return;
        }
        slot = (slot + 1) & (capacity - 1);
    }
    size_t usable = malloc_usable_size(pointer);
    ledger[slot] = (struct entry){ key, usable };
    entries++;
    add(&live_bytes, usable);
    if (active && live_bytes > peak_bytes) {
        peak_bytes = live_bytes;
    }
}

static void remove_pointer(uintptr_t key) {
    if (!key || (permanent_errors & CRITERION_MEMORY_CAPACITY)) return;

    size_t mask = capacity - 1;
    for (size_t slot = bucket(key); ledger[slot].pointer; slot = (slot + 1) & mask) {
        if (ledger[slot].pointer != key) continue;
        live_bytes -= ledger[slot].usable;
        entries--;
        // Shift later cluster members back unless that would move one before
        // its home slot. The cluster ends at an empty slot, which always exists.
        size_t hole = slot;
        for (size_t next = (hole + 1) & mask; ledger[next].pointer; next = (next + 1) & mask) {
            size_t home = bucket(ledger[next].pointer);
            if (((hole - home) & mask) < ((next - home) & mask)) {
                ledger[hole] = ledger[next];
                hole = next;
            }
        }
        ledger[hole] = (struct entry){0, 0};
        return;
    }
}

extern void *__libc_malloc(size_t);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void __libc_free(void *);
extern void *__libc_memalign(size_t, size_t);

// Serialize the underlying allocation and ledger update together. In particular,
// another thread cannot reuse a freed/reallocated address before its removal.
// glibc-private entry points avoid dlsym/bootstrap recursion. These wrappers are
// deliberately incompatible with replacement allocators and sanitizers.
void *malloc(size_t size) {
    if (!atomic_load(&installed)) {
        return __libc_malloc(size);
    }
    int locked = lock_bookkeeping();
    void *result = __libc_malloc(size);
    if (result) { insert(result); allocation(size); }
    unlock_bookkeeping(locked);
    return result;
}

void *calloc(size_t count, size_t size) {
    if (!atomic_load(&installed)) {
        return __libc_calloc(count, size);
    }
    int locked = lock_bookkeeping();
    void *result = __libc_calloc(count, size);
    if (result) {
        insert(result);
        if (count && size > SIZE_MAX / count) permanent_errors |= CRITERION_MEMORY_OVERFLOW;
        else allocation(count * size);
    }
    unlock_bookkeeping(locked);
    return result;
}

void *realloc(void *pointer, size_t size) {
    if (!atomic_load(&installed)) {
        return __libc_realloc(pointer, size);
    }
    int locked = lock_bookkeeping();
    uintptr_t old = (uintptr_t)pointer;
    void *result = __libc_realloc(pointer, size);
    if (result || (old && size == 0)) remove_pointer(old);
    if (result) { insert(result); allocation(size); }
    unlock_bookkeeping(locked);
    return result;
}

void free(void *pointer) {
    // free must preserve errno, including instrumentation bookkeeping.
    int saved_errno = errno;
    if (!atomic_load(&installed)) {
        __libc_free(pointer);
        errno = saved_errno;
        return;
    }
    int locked = lock_bookkeeping();
    remove_pointer((uintptr_t)pointer);
    __libc_free(pointer);
    unlock_bookkeeping(locked);
    errno = saved_errno;
}

static void *aligned(size_t alignment, size_t size) {
    if (!atomic_load(&installed)) {
        return __libc_memalign(alignment, size);
    }
    int locked = lock_bookkeeping();
    void *result = __libc_memalign(alignment, size);
    if (result) { insert(result); allocation(size); }
    unlock_bookkeeping(locked);
    return result;
}

int posix_memalign(void **output, size_t alignment, size_t size) {
    int saved_errno = errno;
    if (alignment < sizeof(void *) || (alignment & (alignment - 1))) {
        return EINVAL;
    }
    void *result = aligned(alignment, size);
    errno = saved_errno;
    if (!result) {
        return ENOMEM;
    }
    *output = result;
    return 0;
}

void *aligned_alloc(size_t alignment, size_t size) {
    if (alignment == 0 || (alignment & (alignment - 1))) {
        errno = EINVAL;
        return NULL;
    }
    return aligned(alignment, size);
}

void *memalign(size_t alignment, size_t size) {
    return aligned(alignment, size);
}

// A test-only cap exercises capacity failure handling in real processes.
// Malformed values refuse installation rather than being silently ignored.
static int install_backend(void) {
    const char *text = getenv("CRITERION_MEMORY_TEST_LEDGER_LIMIT");
    if (text) {
        int saved_errno = errno;
        char *end;
        errno = 0;
        unsigned long long value = strtoull(text, &end, 10);
        int invalid = errno || *text < '0' || *text > '9' || *end || value < CRITERION_MEMORY_INITIAL_SLOTS ||
            value > CRITERION_MEMORY_MAX_SLOTS || (value & (value - 1));
        errno = saved_errno;
        if (invalid) return 0;
        maximum_capacity = (size_t)value;
    }
    return 1;
}

static int hook_intact(void) {
    return 1;
}

const char *criterion_memory_backend(void) {
    return "glibc-entry-points-v1";
}

#define HAS_HEAP 1

#elif defined(__APPLE__) && defined(__MACH__)
// Adapted interception mechanism from swift-tracy (Apache-2.0), with no Tracy
// dependency. The callback performs no allocation and never dereferences freed
// pointers. Failed realloc must leave the old allocation logically alive.
typedef void logger_t(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern logger_t *malloc_logger;

static void logger(uint32_t type, uintptr_t zone, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t skip) {
    (void)zone;
    (void)skip;

    if (!(type & 2) || !result) {
        return;
    }
    int locked = lock_bookkeeping();
    allocation((type & 4) ? arg3 : arg2);
    unlock_bookkeeping(locked);
}

static int install_backend(void) {
    if (malloc_logger != NULL) return 0;
    malloc_logger = logger;
    return 1;
}

static int hook_intact(void) {
    return malloc_logger == logger;
}

const char *criterion_memory_backend(void) {
    return "darwin-malloc-logger-v1";
}

#define HAS_HEAP 0

#else
static int install_backend(void) {
    return 0;
}

static int hook_intact(void) {
    return 0;
}

const char *criterion_memory_backend(void) {
    return "unsupported";
}

#define HAS_HEAP 0

#endif

int criterion_memory_install(void) {
    static int fork_handlers;
    pthread_mutex_lock(&lock);
    int success = atomic_load(&installed);
    if (!success) {
        // Registration may allocate; hooks are still inactive at this point.
        if (!fork_handlers) {
            fork_handlers = pthread_atfork(prepare_fork, finish_fork, finish_fork) == 0;
        }
        success = fork_handlers && install_backend();
        if (success) {
            atomic_store(&installed, 1);
        }
    } else if (!hook_intact()) {
        success = 0;
    }
    pthread_mutex_unlock(&lock);
    return success;
}

int criterion_memory_begin(void) {
    pthread_mutex_lock(&lock);
    int success = atomic_load(&installed) && !active && hook_intact();
    if (success) {
        scope = (criterion_memory_snapshot){0};
        scope.has_live_usable_bytes = HAS_HEAP;
        scope.baseline_live_usable_bytes = live_bytes;
        peak_bytes = live_bytes;
        active = 1;
    } else if (active) {
        scope.errors |= CRITERION_MEMORY_PROTOCOL;
    }
    pthread_mutex_unlock(&lock);
    return success;
}

criterion_memory_snapshot criterion_memory_end(void) {
    pthread_mutex_lock(&lock);
    criterion_memory_snapshot result = scope;
    if (!active) {
        result.errors |= CRITERION_MEMORY_PROTOCOL;
    }
    if (!hook_intact()) {
        result.errors |= CRITERION_MEMORY_HOOK_CHANGED;
    }
    result.errors |= permanent_errors;
    result.peak_additional_usable_bytes = peak_bytes - scope.baseline_live_usable_bytes;
    if (live_bytes >= scope.baseline_live_usable_bytes) {
        uint64_t delta = live_bytes - scope.baseline_live_usable_bytes;
        if (delta > INT64_MAX) {
            result.errors |= CRITERION_MEMORY_OVERFLOW;
        } else {
            result.exit_live_usable_delta = (int64_t)delta;
        }
    } else {
        uint64_t delta = scope.baseline_live_usable_bytes - live_bytes;
        if (delta > INT64_MAX) {
            result.errors |= CRITERION_MEMORY_OVERFLOW;
        } else {
            result.exit_live_usable_delta = -(int64_t)delta;
        }
    }
    active = 0;
    pthread_mutex_unlock(&lock);
    return result;
}

// Linux ru_maxrss can retain a pre-exec high-water mark. VmHWM belongs to
// the current mm (executable image), so a large orchestrator cannot inflate it.
// Read with fixed stack storage after scope exit, before teardown/serialization.
#include <sys/resource.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>

int criterion_memory_peak_rss(uint64_t *bytes) {
#if defined(__APPLE__) && defined(__MACH__)
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0 || usage.ru_maxrss <= 0) {
        return 0;
    }
    *bytes = (uint64_t)usage.ru_maxrss;
    return 1;
#elif defined(__linux__)
    int fd = open("/proc/self/status", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return 0;
    }
    char buffer[8192];
    ssize_t count;
    do {
        count = read(fd, buffer, sizeof(buffer) - 1);
    } while (count < 0 && errno == EINTR);
    close(fd);
    if (count <= 0) {
        return 0;
    }
    buffer[count] = 0;
    char *line = strstr(buffer, "\nVmHWM:");
    if (!line) {
        return 0;
    }
    line += 7;
    while (*line == ' ' || *line == '\t') line++;
    uint64_t value = 0;
    if (*line < '0' || *line > '9') {
        return 0;
    }
    while (*line >= '0' && *line <= '9') {
        unsigned digit = (unsigned)(*line++ - '0');
        if (value > (UINT64_MAX - digit) / 10) {
            return 0;
        }
        value = value * 10 + digit;
    }
    while (*line == ' ' || *line == '\t') line++;
    if (strncmp(line, "kB\n", 3) != 0 || value == 0 || value > UINT64_MAX / 1024) {
        return 0;
    }
    *bytes = value * 1024;
    return 1;
#else
    (void)bytes;
    return 0;
#endif
}

const char *criterion_memory_rss_source(void) {
#if defined(__APPLE__) && defined(__MACH__)
    return "getrusage.ru_maxrss-bytes-v1";
#elif defined(__linux__)
    return "proc-self-status.VmHWM-kibibytes-v1";
#else
    return "unsupported";
#endif
}

uint32_t criterion_memory_capacity(void) {
#if defined(__linux__) && defined(__GLIBC__)
    pthread_mutex_lock(&lock);
    size_t slots = capacity;
    pthread_mutex_unlock(&lock);
    return (uint32_t)slots;
#else
    return 0;
#endif
}
