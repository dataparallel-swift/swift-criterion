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

// Includes the implementation to exercise unreachable-in-practice overflow
// states without adding fault-injection entry points to the backend header.
#include "../../../Sources/CCriterionMemory/CCriterionMemory.c"
#include <stdio.h>
#include <stdlib.h>

#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #condition); exit(1); \
} } while (0)

int main(void) {
    CHECK(criterion_memory_install());
    CHECK(criterion_memory_begin());
    scope.events = UINT64_MAX;
    allocation(1);
    CHECK(criterion_memory_end().errors & CRITERION_MEMORY_OVERFLOW);
    CHECK(criterion_memory_begin());
    CHECK(criterion_memory_end().errors & CRITERION_MEMORY_OVERFLOW);

    // Start independent synthetic states under the lock. No allocator calls are
    // made while modifying them. Production never resets permanent failures.
    pthread_mutex_lock(&lock);
    permanent_errors = 0;
    pthread_mutex_unlock(&lock);
    CHECK(criterion_memory_begin());
    scope.requested_bytes = UINT64_MAX;
    allocation(1);
    CHECK(criterion_memory_end().errors & CRITERION_MEMORY_OVERFLOW);

    pthread_mutex_lock(&lock);
    permanent_errors = 0;
    pthread_mutex_unlock(&lock);
    CHECK(criterion_memory_begin());
    live_bytes = UINT64_MAX;
    peak_bytes = UINT64_MAX;
    CHECK(criterion_memory_end().errors & CRITERION_MEMORY_OVERFLOW);
    puts("PASS overflow propagation");
    return 0;
}
