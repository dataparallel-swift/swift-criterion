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

#ifndef FIDELITY_SUPPORT_H
#define FIDELITY_SUPPORT_H

#include <stdint.h>

// The same zero-cost compiler barrier Criterion uses: the optimizer can no
// longer assume the pointee is unchanged between operations, so it cannot hoist
// or merge calls to a kernel it has inferred to be read-only.
static inline __attribute__((always_inline))
const void * _Nonnull fidelity_opaque(const void * _Nonnull value) {
    __asm__ __volatile__("" : "+r"(value) : : "memory");
    return value;
}

static inline __attribute__((always_inline))
void fidelity_observe(const void * _Nonnull value) {
    __asm__ __volatile__("" : : "r"(value) : "memory");
}

#if defined(__linux__)
uint64_t fidelity_rss_high_water(void);
int fidelity_rss_reset(void);
#endif

#endif
