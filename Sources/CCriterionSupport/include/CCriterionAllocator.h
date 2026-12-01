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

#ifndef C_CRITERION_ALLOCATOR_H
#define C_CRITERION_ALLOCATOR_H

#include <stdint.h>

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

// The versioned table keeps the allocator implementation out of clean workers.
typedef struct {
    int (* _Nonnull install)(void);
    int (* _Nonnull begin)(void);
    criterion_memory_snapshot (* _Nonnull end)(void);
    const char * _Nonnull (* _Nonnull backend)(void);
    uint32_t (* _Nonnull capacity)(void);
} criterion_allocator;

#define CRITERION_ALLOCATOR_ENTRY "criterion_allocator_v1"
#define CRITERION_ALLOCATOR_REVISION_ENTRY "criterion_allocator_revision"

// Bump when changes to the backend require rebuilding the shared interposer.
#ifndef CRITERION_ALLOCATOR_REVISION
#define CRITERION_ALLOCATOR_REVISION 1
#endif

enum {
    CRITERION_PRELOAD_READY,
    CRITERION_PRELOAD_MISSING,
    CRITERION_PRELOAD_WRONG_REVISION,
    CRITERION_PRELOAD_CONFLICT,
};

int criterion_preloaded_allocator(
    const char * _Nonnull path,
    const criterion_allocator * _Nullable * _Nonnull table
);
int criterion_allocator_is_preloaded(void);
const char * _Nullable criterion_executable_allocator_symbol(void);

#endif
