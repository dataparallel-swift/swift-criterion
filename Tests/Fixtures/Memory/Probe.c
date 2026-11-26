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

#include "CCriterionMemory.h"
#include "CCriterionSupport.h"
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <malloc/malloc.h>
#elif defined(__linux__)
#include <malloc.h>
#endif

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #condition); exit(1); \
} } while (0)

static volatile size_t impossible = SIZE_MAX;

static void *allocate(size_t size) {
    void *pointer = malloc(size);
    CHECK(pointer != NULL);
    memset(pointer, 0xab, size);
    return pointer;
}

static criterion_memory_snapshot end(uint64_t events, uint64_t bytes) {
    criterion_memory_snapshot result = criterion_memory_end();
    CHECK(result.errors == 0);
    CHECK(result.events == events);
    CHECK(result.requested_bytes == bytes);
    return result;
}

static void released(criterion_memory_snapshot result) {
    if (result.has_live_usable_bytes) CHECK(result.exit_live_usable_delta == 0);
}

static atomic_int start_workers, finished_workers, release_workers, stop_churn;

static void *churn(void *unused) {
    (void)unused;
    while (!atomic_load(&stop_churn)) {
        void *p = malloc(64);
        CHECK(p != NULL);
        free(p);
    }
    return NULL;
}

static void *worker(void *unused) {
    (void)unused;
    while (!atomic_load(&start_workers)) {}
    for (int i = 0; i < 10000; i++) {
        void *p = allocate(64);
        free(p);
    }
    atomic_fetch_add(&finished_workers, 1);
    while (!atomic_load(&release_workers)) {}
    return NULL;
}

// Registered before installation, so these run on the forking thread inside
// the backend's fork window: prepare after the backend's handler, parent and
// child before it.
static void *fork_retained, *fork_released;

static void fork_prepare(void) {
    fork_retained = malloc(12345);
}

static void fork_parent(void) {
    free(fork_released);
}

static void fork_child(void) {
    free(fork_retained);
}

#if defined(__APPLE__)
typedef void logger_t(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern logger_t *malloc_logger;

static void other_logger(uint32_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uint32_t f) {
    (void)a; (void)b; (void)c; (void)d; (void)e; (void)f;
}
#endif

int main(int argc, char **argv) {
    CHECK(argc == 2);
    const char *test = argv[1];
#if defined(__APPLE__)
    if (!strcmp(test, "conflict")) {
        malloc_logger = other_logger;
        CHECK(!criterion_memory_install());
        CHECK(malloc_logger == other_logger);
        CHECK(!criterion_memory_begin());
        puts("PASS existing-hook refusal");
        return 0;
    }
#endif
    if (!strcmp(test, "fork-accounting")) {
        CHECK(pthread_atfork(fork_prepare, fork_parent, fork_child) == 0);
    }
    // Allocations before installation must not produce negative tracked heap.
    void *earlier = allocate(128);
    CHECK(criterion_memory_install());
    CHECK(criterion_memory_install());
    free(earlier);
    CHECK(criterion_memory_begin());
    criterion_memory_snapshot capabilities = end(0, 0);
#if defined(__linux__)
    CHECK(capabilities.has_live_usable_bytes == 1);
#elif defined(__APPLE__)
    CHECK(capabilities.has_live_usable_bytes == 0);
    CHECK(capabilities.baseline_live_usable_bytes == 0);
    CHECK(capabilities.peak_additional_usable_bytes == 0);
    CHECK(capabilities.exit_live_usable_delta == 0);
#endif
    if (!strcmp(test, "threads")) {
        pthread_t threads[4];
        for (int i = 0; i < 4; i++) CHECK(!pthread_create(&threads[i], NULL, worker, NULL));
        CHECK(criterion_memory_begin());
        atomic_store(&start_workers, 1);
        while (atomic_load(&finished_workers) != 4) {}
        released(end(40000, 40000 * 64));
        atomic_store(&release_workers, 1);
        for (int i = 0; i < 4; i++) CHECK(!pthread_join(threads[i], NULL));
    } else if (!strcmp(test, "noop")) {
        CHECK(criterion_memory_begin());
        released(end(0, 0));
    } else if (!strcmp(test, "malloc")) {
        CHECK(criterion_memory_begin());
        void *p = allocate(64);
        free(p);
        criterion_memory_snapshot result = end(1, 64);
        released(result);
        if (result.has_live_usable_bytes) CHECK(result.peak_additional_usable_bytes >= 64);
    } else if (!strcmp(test, "free-errno")) {
        CHECK(criterion_memory_begin());
        void *p = allocate(64);
        errno = EDOM;
        free(p);
        CHECK(errno == EDOM);
        free(NULL);
        CHECK(errno == EDOM);
        released(end(1, 64));
    } else if (!strcmp(test, "calloc")) {
        CHECK(criterion_memory_begin());
        unsigned char *p = calloc(32, 8);
        CHECK(p);
        for (int i = 0; i < 256; i++) CHECK(p[i] == 0);
        free(p);
        released(end(1, 256));
    } else if (!strcmp(test, "aligned")) {
        CHECK(criterion_memory_begin());
        void *p = NULL;
        errno = EDOM;
        CHECK(posix_memalign(&p, 64, 256) == 0);
        CHECK(errno == EDOM);
        CHECK(((uintptr_t)p % 64) == 0);
        memset(p, 1, 256);
        free(p);
        p = aligned_alloc(64, 128);
        CHECK(p && ((uintptr_t)p % 64) == 0);
        free(p);
#if defined(__linux__)
        p = memalign(64, 256);
        CHECK(p && ((uintptr_t)p % 64) == 0);
        free(p);
        // Rejected like glibc: zero or non-power-of-two alignment, no allocation.
        volatile size_t invalid[] = {0, 3, 24};
        for (size_t i = 0; i < 3; i++) {
            errno = 0;
            CHECK(aligned_alloc(invalid[i], 64) == NULL && errno == EINVAL);
        }
        released(end(3, 640));
#else
        released(end(2, 384));
#endif
    } else if (!strcmp(test, "realloc")) {
        CHECK(criterion_memory_begin());
        unsigned char *p = allocate(64);
        p = realloc(p, 1024 * 1024);
        CHECK(p);
        for (int i = 0; i < 64; i++) CHECK(p[i] == 0xab);
        p = realloc(p, 64);
        CHECK(p && p[0] == 0xab);
        free(p);
        released(end(3, 128 + 1024 * 1024));
    } else if (!strcmp(test, "in-place")) {
        CHECK(criterion_memory_begin());
        void *p = allocate(256);
        void *next = realloc(p, 256);
        CHECK(next == p);
        free(next);
        released(end(2, 512));
    } else if (!strcmp(test, "realloc-null")) {
        CHECK(criterion_memory_begin());
        void *p = realloc(NULL, 256);
        CHECK(p);
        free(p);
        released(end(1, 256));
    } else if (!strcmp(test, "realloc-zero")) {
        void *p = allocate(256);
        CHECK(criterion_memory_begin());
        void *next = realloc(p, 0);
        criterion_memory_snapshot result = end(next ? 1 : 0, 0);
        if (result.has_live_usable_bytes) CHECK(result.exit_live_usable_delta < 0);
        free(next);
    } else if (!strcmp(test, "failures")) {
        unsigned char *p = allocate(64);
        CHECK(criterion_memory_begin());
        CHECK(malloc(impossible) == NULL);
        CHECK(calloc(impossible, 2) == NULL);
        CHECK(realloc(p, impossible) == NULL);
        CHECK(p[0] == 0xab);
        void *sentinel = p;
        CHECK(posix_memalign(&sentinel, 3, 64) == EINVAL);
        CHECK(sentinel == p);
        released(end(0, 0));
        free(p);
    } else if (!strcmp(test, "baseline")) {
        void *p = allocate(1024);
        CHECK(criterion_memory_begin());
        free(p);
        criterion_memory_snapshot result = end(0, 0);
        if (result.has_live_usable_bytes) {
            CHECK(result.baseline_live_usable_bytes >= 1024);
            CHECK(result.exit_live_usable_delta <= -1024);
            CHECK(result.peak_additional_usable_bytes == 0);
        }
    } else if (!strcmp(test, "retained")) {
        CHECK(criterion_memory_begin());
        void *p = allocate(1024);
        criterion_memory_snapshot result = end(1, 1024);
        if (result.has_live_usable_bytes) {
            CHECK(result.exit_live_usable_delta >= 1024);
            CHECK(result.peak_additional_usable_bytes == (uint64_t)result.exit_live_usable_delta);
        }
        free(p);
        CHECK(criterion_memory_begin());
        criterion_memory_snapshot after = end(0, 0);
        CHECK(result.baseline_live_usable_bytes == after.baseline_live_usable_bytes);
    } else if (!strcmp(test, "rss")) {
        uint64_t before = 0, after = 0;
        CHECK(criterion_process_peak_rss(&before));
        CHECK(before > 0);
        const size_t size = 64 * 1024 * 1024;
        volatile unsigned char *p = allocate(size);
        for (size_t i = 0; i < size; i += 4096) p[i] = 1;
        p[size - 1] = 1;
        CHECK(criterion_process_peak_rss(&after));
        CHECK(after >= size && after >= before && after < before + 2 * size);
#if defined(__APPLE__)
        CHECK(!strcmp(criterion_process_rss_source(), "getrusage.ru_maxrss-bytes-v1"));
        CHECK(criterion_memory_capacity() == 0);
#else
        CHECK(!strcmp(criterion_process_rss_source(), "proc-self-status.VmHWM-kibibytes-v1"));
        uint32_t slots = criterion_memory_capacity();
        CHECK(slots >= 8 && (slots & (slots - 1)) == 0);
#endif
        free((void *)p);
    } else if (!strcmp(test, "zero")) {
        CHECK(criterion_memory_begin());
        void *p = malloc(0);
        free(p);
        released(end(p ? 1 : 0, 0));
    } else if (!strcmp(test, "protocol")) {
        CHECK(criterion_memory_end().errors & CRITERION_MEMORY_PROTOCOL);
        CHECK(criterion_memory_begin());
        CHECK(!criterion_memory_begin());
        CHECK(criterion_memory_end().errors & CRITERION_MEMORY_PROTOCOL);
        CHECK(criterion_memory_end().errors & CRITERION_MEMORY_PROTOCOL);
        CHECK(criterion_memory_begin());
        released(end(0, 0));
    } else if (!strcmp(test, "fork")) {
        // Workers allocate while the main thread forks. A child inheriting the
        // backend lock from a worker would hang at its first allocation.
        alarm(120);
        enum { workers = 4, forks = 300 };
        pthread_t threads[workers];
        for (int i = 0; i < workers; i++) CHECK(pthread_create(&threads[i], NULL, churn, NULL) == 0);
        for (int i = 0; i < forks; i++) {
            pid_t child = fork();
            CHECK(child >= 0);
            if (child == 0) {
                void *q = malloc(32);
                free(q);
                _exit(q ? 0 : 1);
            }
            int status = 0;
            CHECK(waitpid(child, &status, 0) == child);
            CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
        }
        atomic_store(&stop_churn, 1);
        for (int i = 0; i < workers; i++) CHECK(pthread_join(threads[i], NULL) == 0);
    } else if (!strcmp(test, "fork-accounting")) {
        // Allocations and frees in other fork handlers stay in the evidence:
        // the parent and child each see the retained allocation, and each
        // ledger drops the pointer that its own handler freed. On macOS,
        // libSystem's child handlers also allocate inside the window.
        alarm(60);
        fork_released = allocate(777);
        CHECK(criterion_memory_begin());
        pid_t child = fork();
        CHECK(child >= 0);
        if (child == 0) {
            criterion_memory_snapshot result = criterion_memory_end();
            int counted = result.errors == 0 && result.events >= 1 && result.requested_bytes >= 12345;
            int released = !result.has_live_usable_bytes || result.exit_live_usable_delta == 0;
            _exit(counted && released ? 0 : 1);
        }
        int status = 0;
        CHECK(waitpid(child, &status, 0) == child);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
        criterion_memory_snapshot result = end(1, 12345);
        if (result.has_live_usable_bytes) {
            CHECK(result.peak_additional_usable_bytes >= 12345);
            CHECK(result.exit_live_usable_delta <= (int64_t)result.peak_additional_usable_bytes - 777);
        }
        free(fork_retained);
    } else if (!strcmp(test, "churn")) {
        void *pointers[4096] = {0};
        CHECK(criterion_memory_begin());
        for (int round = 0; round < 8; round++) {
            for (int i = 0; i < 4096; i++) pointers[i] = allocate(64);
            // Odd permutation visits every entry, exercising colliding clusters.
            for (int i = 0; i < 4096; i++) free(pointers[(i * 2053) % 4096]);
        }
        released(end(32768, 32768 * 64));
    } else if (!strcmp(test, "capacity-churn")) {
        CHECK(criterion_memory_begin());
        for (int round = 0; round < 1024; round++) {
            void *pointers[8];
            for (int i = 0; i < 8; i++) pointers[i] = allocate(64);
            for (int i = 0; i < 8; i++) free(pointers[(i * 5) % 8]);
        }
        released(end(8192, 8192 * 64));
    } else if (!strcmp(test, "growth")) {
        // Built with a tiny initial ledger: forces repeated doubling, dense
        // collisions and backward-shift deletion across permuted frees.
        enum { count = 20000 };
        static void *pointers[count];
        CHECK(criterion_memory_begin());
        for (int i = 0; i < count; i++) pointers[i] = allocate(32 + (size_t)(i % 7) * 16);
        CHECK(criterion_memory_capacity() >= 2 * count);
        for (int i = 0; i < count; i++) free(pointers[(i * 7919) % count]);
        uint64_t bytes = 0;
        for (int i = 0; i < count; i++) bytes += 32 + (uint64_t)(i % 7) * 16;
        released(end(count, bytes));
    } else if (!strcmp(test, "capacity")) {
        // Built with a 64-slot maximum: growth stops at 32 live pointers.
        enum { count = 64 };
        void *pointers[count];
        CHECK(criterion_memory_begin());
        for (int i = 0; i < count; i++) pointers[i] = allocate(64);
        CHECK(criterion_memory_end().errors & CRITERION_MEMORY_CAPACITY);
        for (int i = 0; i < count; i++) free(pointers[i]);
        CHECK(criterion_memory_begin());
        CHECK(criterion_memory_end().errors & CRITERION_MEMORY_CAPACITY);
#if defined(__APPLE__)
    } else if (!strcmp(test, "zones")) {
        malloc_zone_t *zone = malloc_create_zone(0, 0);
        CHECK(zone);
        CHECK(criterion_memory_begin());
        void *p = malloc_zone_malloc(zone, 64);
        CHECK(p);
        memset(p, 1, 64);
        p = malloc_zone_realloc(zone, p, 128);
        CHECK(p);
        malloc_zone_free(zone, p);
        p = malloc_zone_calloc(zone, 32, 8);
        CHECK(p);
        malloc_zone_free(zone, p);
        p = malloc_zone_memalign(zone, 64, 128);
        CHECK(p);
        malloc_zone_free(zone, p);
        released(end(4, 576));
        malloc_destroy_zone(zone);
    } else if (!strcmp(test, "hook-changed")) {
        CHECK(criterion_memory_begin());
        malloc_logger = other_logger;
        CHECK(criterion_memory_end().errors & CRITERION_MEMORY_HOOK_CHANGED);
        CHECK(!criterion_memory_begin());
#endif
    } else {
        CHECK(0 && "unknown fixture");
    }
    printf("PASS %s (%s)\n", test, criterion_memory_backend());
    return 0;
}
