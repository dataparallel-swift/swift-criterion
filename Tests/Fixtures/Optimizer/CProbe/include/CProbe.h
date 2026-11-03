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

#ifndef CRITERION_C_PROBE_H
#define CRITERION_C_PROBE_H

#include <stdint.h>

// Control: the existing separate-translation-unit pointer sink.
void criterion_probe_external_observe(const void * _Nonnull value);

// Swift's SIL optimizer sees foreign calls. Clang exposes these small bodies
// to LLVM so the final loop need not contain a C call. The memory clobber is a
// compiler barrier, not a hardware fence or a read of arbitrary Swift objects.
static inline __attribute__((always_inline))
void criterion_probe_observe(const void * _Nonnull value) {
    __asm__ __volatile__("" : : "r"(value) : "memory");
}

// Only the pointer register is an asm output. No Swift storage is mutated.
// At runtime this is the same pointer, within its original borrow lifetime;
// to the optimizer it is an unknown address from which to load the input.
static inline __attribute__((always_inline))
const void * _Nonnull criterion_probe_input(const void * _Nonnull value) {
    __asm__ __volatile__("" : "+r"(value) : : "memory");
    return value;
}

// Typed register controls quantify the generic pointer mechanism's spills.
// They are not a generic API: arbitrary Swift values do not fit in one word.
static inline __attribute__((always_inline))
uint64_t criterion_probe_word_input(uint64_t value) {
    __asm__ __volatile__("" : "+r"(value) : : "memory");
    return value;
}

static inline __attribute__((always_inline))
void criterion_probe_word_observe(uint64_t value) {
    __asm__ __volatile__("" : : "r"(value) : "memory");
}

#endif
