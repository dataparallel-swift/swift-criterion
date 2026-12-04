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

#define _GNU_SOURCE
#include "CMemoryFixture.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <time.h>
#include <stdio.h>
#include <string.h>

#if defined(__APPLE__)
typedef void logger_t(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);
extern logger_t *malloc_logger;
#endif

uint64_t memory_fixture_allocate(size_t size) {
    volatile unsigned char *p = malloc(size);
    if (!p) {
        abort();
    }
    p[0] = 42;
    p[size - 1] = 43;
    uint64_t value = p[0] + p[size - 1];
    free((void *)p);
    return value;
}

void *memory_fixture_retain(size_t size) {
    volatile unsigned char *p = malloc(size);
    if (!p) {
        abort();
    }
    for (size_t i = 0; i < size; i += 4096) {
        p[i] = 1;
    }
    p[size - 1] = 1;
    return (void *)p;
}

void memory_fixture_free(void *pointer) {
  free(pointer);
}

uint64_t memory_fixture_rss(void) {
#if defined(__APPLE__)
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage)) {
        abort();
    }
    return (uint64_t)usage.ru_maxrss;
#else
    FILE *file = fopen("/proc/self/status", "r");
    if (!file) abort();
    char line[512];
    unsigned long long value;
    while (fgets(line, sizeof(line), file)) {
        if (sscanf(line, "VmHWM: %llu kB", &value) == 1) {
            fclose(file);
            return value * 1024;
        }
    }
    abort();
#endif
}

#include <signal.h>
#include <stdio.h>
#include <unistd.h>

void memory_fixture_exhaust_capacity(void) {
    void **pointers = malloc(70000 * sizeof(void *));
    if (!pointers) {
        abort();
    }
    for (int i = 0; i < 70000; ++i) {
        pointers[i] = malloc(16);
        if (!pointers[i]) {
            abort();
        }
    }
    for (int i = 0; i < 70000; ++i) {
        free(pointers[i]);
    }
    free(pointers);
}

void memory_fixture_wait(const char *ready_path, const char *request_path) {
    signal(SIGTERM, SIG_IGN);
    FILE *file = fopen(ready_path, "w");
    if (!file) {
        abort();
    }
    fprintf(file, "%d\n%s", (int)getpid(), request_path);
    fclose(file);
    sleep(10);
}

void memory_fixture_record(const char *path, const char *event) {
    FILE *file = fopen(path, "a");
    if (!file) abort();
#if defined(__linux__)
    int main_thread = getpid() == gettid();
#else
    int main_thread = pthread_main_np() != 0;
#endif
    fprintf(file, "%d %s %d\n", (int)getpid(), event, main_thread);
    fclose(file);
}

int memory_fixture_has_plain_allocator(void) {
#if defined(__linux__)
    Dl_info glibc;
    if (!dladdr(dlsym(RTLD_DEFAULT, "__libc_malloc"), &glibc)) return 0;
    const char *names[] = {"malloc", "free", "calloc", "realloc", "memalign", "aligned_alloc", "posix_memalign"};
    for (size_t i = 0; i < sizeof names / sizeof names[0]; ++i) {
        Dl_info provider;
        if (!dladdr(dlsym(RTLD_DEFAULT, names[i]), &provider) || provider.dli_fbase != glibc.dli_fbase) return 0;
    }
    return dlsym(RTLD_DEFAULT, "criterion_allocator_v1") == NULL;
#elif defined(__APPLE__)
    return malloc_logger == NULL;
#else
    return 1;
#endif
}

uint64_t memory_fixture_touch_pages(int pages) {
    size_t page_size = (size_t)sysconf(_SC_PAGESIZE);
    size_t length = (size_t)pages * page_size;
    volatile unsigned char *storage = mmap(
        NULL, length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0
    );
    if (storage == MAP_FAILED)
        abort();
    for (size_t i = 0; i < length; i += page_size)
        storage[i] = 1;
    uint64_t value = storage[length - page_size];
    if (munmap((void *)storage, length) != 0)
        abort();
    return value;
}

static uint64_t thread_cpu_nanoseconds(void) {
    struct timespec time;
    if (clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) != 0)
        abort();
    return (uint64_t)time.tv_sec * 1000000000 + (uint64_t)time.tv_nsec;
}

uint64_t memory_fixture_burn_cpu(void) {
    uint64_t start = thread_cpu_nanoseconds();
    uint64_t value = 7;
    do {
        for (int i = 0; i < 2048; ++i)
            value = value * value + (uint64_t)i;
    } while (thread_cpu_nanoseconds() - start < 2000000);
    return value;
}

uint64_t memory_fixture_instructions(uint64_t iterations) {
    uint64_t value = 7;
    for (uint64_t i = 0; i < iterations; ++i)
        value = value * value + i;
    return value;
}

uint32_t memory_fixture_chase(const uint32_t *links, size_t iterations) {
    uint32_t next = 0;
    for (size_t i = 0; i < iterations; ++i)
        next = links[next];
    return next;
}

uint64_t memory_fixture_branches(const uint8_t *choices, size_t count) {
    uint64_t taken = 0;
    for (size_t i = 0; i < count; ++i) {
        const uint32_t choice = choices[i];
#if defined(__aarch64__)
        // Keep one data-dependent branch even in an optimized fixture.
        __asm__ volatile("cbz %w1, 1f\n\tadd %0, %0, #1\n1:" : "+r"(taken) : "r"(choice));
#else
        taken += choice != 0;
#endif
    }
    return taken;
}
