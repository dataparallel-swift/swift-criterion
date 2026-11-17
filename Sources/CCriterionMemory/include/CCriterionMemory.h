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

#ifndef C_CRITERION_MEMORY_H
#define C_CRITERION_MEMORY_H

#include <stdint.h>

// Experimental backend, not a public Swift API. Link only into memory processes.
// Install before setup, while application threads are quiescent. Installation
// lasts for the process lifetime. Never combine with another allocator profiler.
// Scopes cannot overlap. Join benchmark-created work before ending a scope.
// Snapshots include all observed process threads, not just the calling thread.
// Error bits invalidate the whole snapshot: callers must never publish it.
enum {
    CRITERION_MEMORY_OVERFLOW = 1,
    CRITERION_MEMORY_CAPACITY = 2,
    CRITERION_MEMORY_PROTOCOL = 4,
    CRITERION_MEMORY_HOOK_CHANGED = 8
};

typedef struct {
    uint64_t events;
    uint64_t requested_bytes;
    uint64_t baseline_live_usable_bytes;
    uint64_t peak_additional_usable_bytes;
    int64_t exit_live_usable_delta;
    uint32_t errors;
    uint32_t has_live_usable_bytes;
} criterion_memory_snapshot;

// 1: available, 0: unsupported or conflicting hook. No allocation is performed.
int criterion_memory_install(void);

// 1: started, 0: not installed or already active. Failed nested start does not
// reset the outer scope; its snapshot is marked invalid.
int criterion_memory_begin(void);
criterion_memory_snapshot criterion_memory_end(void);

// Process RSS high-water mark converted to bytes; 0 on failure/unsupported.
int criterion_memory_peak_rss(uint64_t *bytes);

const char *criterion_memory_backend(void);
const char *criterion_memory_rss_source(void);
uint32_t criterion_memory_capacity(void);

#endif
