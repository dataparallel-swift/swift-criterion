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

#ifndef CRITERION_SUPPORT_H
#define CRITERION_SUPPORT_H

#include <stdint.h>
#include "CCriterionAllocator.h"

#if !defined(__clang__)
#error "Criterion optimizer controls require Clang"
#endif

// These macros come from Swift's Clang importer when it reads this header.
#ifdef __swift__
#define CRITERION_SWIFT_LANGUAGE_VERSION __swift__
#else
#define CRITERION_SWIFT_LANGUAGE_VERSION 0
#endif

#ifdef __SWIFT_COMPILER_VERSION
#define CRITERION_SWIFT_COMPILER_BUILD __SWIFT_COMPILER_VERSION
#else
#define CRITERION_SWIFT_COMPILER_BUILD 0
#endif

// The asm changes the compiler's knowledge of the pointer, never its actual
// bits or the pointee. The caller must load only within the original borrow.
static inline __attribute__((always_inline))
const void * _Nonnull criterion_opaque_input(const void * _Nonnull value) {
    __asm__ __volatile__("" : "+r"(value) : : "memory");
    return value;
}

// Observation permits reads of escaped storage; it does not inspect or retain
// Swift values. This is a compiler barrier, not a hardware memory fence.
static inline __attribute__((always_inline))
void criterion_observe(const void * _Nonnull value) {
    __asm__ __volatile__("" : : "r"(value) : "memory");
}

// The number of OS threads in this process, or -1 where the platform does not
// report it. The read does not allocate from the process heap.
long criterion_process_thread_count(void);

// Process RSS high-water mark in bytes, or 0 return status on failure.
int criterion_process_peak_rss(uint64_t * _Nonnull bytes);
const char * _Nonnull criterion_process_rss_source(void);

typedef enum {
    CRITERION_RSS_WINDOW_AVAILABLE,
    CRITERION_RSS_WINDOW_UNSUPPORTED,
    CRITERION_RSS_WINDOW_INITIAL_READ_FAILED,
    CRITERION_RSS_WINDOW_RESET_FAILED,
    CRITERION_RSS_WINDOW_BASELINE_READ_FAILED,
    CRITERION_RSS_WINDOW_PEAK_BELOW_BASELINE,
} criterion_rss_window_status;

typedef struct {
    uint64_t previous_peak_bytes;
    uint64_t baseline_bytes;
    criterion_rss_window_status status;
} criterion_rss_window;

// Resets the Linux process high-water mark, preserving the previous reading.
criterion_rss_window criterion_rss_window_start(void);

// Captures the peak at window exit. Returns zero if whole-process RSS could
// not be read. The window peak is populated only when window->status is available.
int criterion_rss_window_finish(
    criterion_rss_window * _Nonnull window,
    uint64_t * _Nonnull process_peak_bytes,
    uint64_t * _Nonnull window_peak_bytes
);

typedef struct {
    uint64_t user_microseconds;
    uint64_t system_microseconds;
    uint64_t minor_faults;
    uint64_t context_switches;
} criterion_resource_counters;

// Cumulative getrusage(RUSAGE_SELF) counters. Returns zero on success, an
// errno on syscall failure, or -1 if a counter is outside the supported range.
int criterion_process_resources(criterion_resource_counters * _Nonnull result);

typedef struct {
    uint64_t value;
    uint64_t enabled_nanoseconds;
    uint64_t running_nanoseconds;
} criterion_hardware_reading;

typedef struct {
    criterion_hardware_reading first;
    criterion_hardware_reading second;
} criterion_hardware_counters;

// Opt-in grouped counter session, opened before threads start by the worker.
int criterion_hardware_prepare(const char * _Nonnull profile);
int criterion_hardware_begin(void);
int criterion_hardware_stop(void);
int criterion_hardware_read(criterion_hardware_counters * _Nonnull result);
void criterion_hardware_cancel(void);
const char * _Nonnull criterion_hardware_error(void);
const char * _Nonnull criterion_hardware_pmu(void);
const char * _Nonnull criterion_hardware_affinity(void);

#endif
