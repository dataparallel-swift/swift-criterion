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

#include "CMemoryFixture.h"
#include <stdlib.h>
#include <sys/resource.h>
#include <stdio.h>
#include <string.h>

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
