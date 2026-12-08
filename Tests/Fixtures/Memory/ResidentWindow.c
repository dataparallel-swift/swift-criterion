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

#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include "CCriterionSupport.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #condition); exit(1); \
} } while (0)

#if defined(__linux__)
#include <sched.h>
#include <sys/mman.h>
#include <unistd.h>

static int deny_reset;
static unsigned status_reads;
static unsigned fail_status_read;

int __real_open(const char *path, int flags, ...);

int __wrap_open(const char *path, int flags, ...) {
    if ((!strcmp(path, "/proc/self/status") && ++status_reads == fail_status_read) ||
        (deny_reset && !strcmp(path, "/proc/self/clear_refs"))) {
        errno = EACCES;
        return -1;
    }
    return __real_open(path, flags);
}

static void touch(size_t bytes) {
    long page = sysconf(_SC_PAGESIZE);
    CHECK(page > 0);
    volatile unsigned char *mapping = mmap(NULL, bytes, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK(mapping != MAP_FAILED);
    for (size_t offset = 0; offset < bytes; offset += (size_t)page) {
        mapping[offset] = 1;
    }
    CHECK(munmap((void *)mapping, bytes) == 0);
}

static void pin_to_one_cpu(void) {
    cpu_set_t allowed;
    CHECK(sched_getaffinity(0, sizeof(allowed), &allowed) == 0);
    for (int cpu = 0; cpu < CPU_SETSIZE; cpu++) {
        if (!CPU_ISSET(cpu, &allowed)) continue;
        cpu_set_t single;
        CPU_ZERO(&single);
        CPU_SET(cpu, &single);
        CHECK(sched_setaffinity(0, sizeof(single), &single) == 0);
        return;
    }
    CHECK(0);
}

static void check_window(void) {
    const uint64_t mib = 1024 * 1024;
    touch(64 * mib);
    criterion_rss_window window = criterion_rss_window_start();
    if (window.status == CRITERION_RSS_WINDOW_RESET_FAILED) {
        puts("SKIP resident window: clear_refs is unavailable");
        return;
    }
    CHECK(window.status == CRITERION_RSS_WINDOW_AVAILABLE);
    CHECK(window.previous_peak_bytes > window.baseline_bytes + 60 * mib);
    touch(16 * mib);

    uint64_t process_peak, window_peak, teardown_peak;
    CHECK(criterion_rss_window_finish(&window, &process_peak, &window_peak));
    CHECK(window.status == CRITERION_RSS_WINDOW_AVAILABLE);
    CHECK(process_peak == window.previous_peak_bytes);
    CHECK(window_peak >= window.baseline_bytes + 14 * mib);
    CHECK(window_peak <= window.baseline_bytes + 18 * mib);
    touch(96 * mib);
    CHECK(criterion_process_peak_rss(&teardown_peak));
    CHECK(teardown_peak > process_peak);
    CHECK(teardown_peak > window_peak);
    puts("PASS resident window boundaries");
}

static void check_failures(void) {
    uint64_t process_peak, window_peak;
    deny_reset = 1;
    criterion_rss_window window = criterion_rss_window_start();
    CHECK(window.status == CRITERION_RSS_WINDOW_RESET_FAILED);
    CHECK(criterion_rss_window_finish(&window, &process_peak, &window_peak));
    CHECK(window_peak == 0 && process_peak >= window.previous_peak_bytes);
    deny_reset = 0;

    fail_status_read = status_reads + 1;
    window = criterion_rss_window_start();
    CHECK(window.status == CRITERION_RSS_WINDOW_INITIAL_READ_FAILED);
    CHECK(criterion_rss_window_finish(&window, &process_peak, &window_peak));
    CHECK(process_peak > 0 && window_peak == 0);

    fail_status_read = status_reads + 2;
    window = criterion_rss_window_start();
    if (window.status != CRITERION_RSS_WINDOW_RESET_FAILED) {
        CHECK(window.status == CRITERION_RSS_WINDOW_BASELINE_READ_FAILED);
        CHECK(criterion_rss_window_finish(&window, &process_peak, &window_peak));
        CHECK(window_peak == 0 && process_peak >= window.previous_peak_bytes);
    }
    fail_status_read = status_reads + 1;
    CHECK(!criterion_rss_window_finish(&window, &process_peak, &window_peak));
    puts("PASS resident window read and reset failures");
}
#endif

int main(int argc, char **argv) {
#if defined(__linux__)
    if (argc == 2) {
        // Launch a fresh process for each page count, including zero.
        unsigned long pages = strtoul(argv[1], NULL, 10);
        long page = sysconf(_SC_PAGESIZE);
        CHECK(page > 0 && pages <= SIZE_MAX / (size_t)page);
        pin_to_one_cpu();
        criterion_rss_window window = criterion_rss_window_start();
        CHECK(window.status == CRITERION_RSS_WINDOW_AVAILABLE);
        if (pages != 0) touch(pages * (size_t)page);
        uint64_t process_peak, window_peak;
        CHECK(criterion_rss_window_finish(&window, &process_peak, &window_peak));
        CHECK(window.status == CRITERION_RSS_WINDOW_AVAILABLE);
        printf("%lu pages (%zu bytes): %llu byte increase\n", pages, pages * (size_t)page,
            (unsigned long long)(window_peak - window.baseline_bytes));
        return 0;
    }
    check_window();
    check_failures();
#else
    (void)argc;
    (void)argv;
    criterion_rss_window window = criterion_rss_window_start();
    CHECK(window.status == CRITERION_RSS_WINDOW_UNSUPPORTED);
    uint64_t process_peak, window_peak;
    CHECK(criterion_rss_window_finish(&window, &process_peak, &window_peak));
    CHECK(process_peak > 0 && window_peak == 0);
    puts("PASS resident window unsupported with process peak");
#endif
    return 0;
}
