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

#include "CCriterionSupport.h"

#include <errno.h>
#include <sys/resource.h>

static int time_microseconds(struct timeval time, uint64_t *result) {
    if (time.tv_sec < 0 || time.tv_usec < 0 || time.tv_usec >= 1000000)
        return 0;
    uint64_t seconds = (uint64_t)time.tv_sec;
    uint64_t microseconds = (uint64_t)time.tv_usec;
    if (seconds > (UINT64_MAX - microseconds) / 1000000)
        return 0;
    *result = seconds * 1000000 + microseconds;
    return 1;
}

int criterion_process_resources(criterion_resource_counters *result) {
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0)
        return errno;

    if (!time_microseconds(usage.ru_utime, &result->user_microseconds)
        || !time_microseconds(usage.ru_stime, &result->system_microseconds)
        || usage.ru_minflt < 0 || usage.ru_nvcsw < 0 || usage.ru_nivcsw < 0
        || (uint64_t)usage.ru_nvcsw > UINT64_MAX - (uint64_t)usage.ru_nivcsw)
        return -1;

    result->minor_faults = (uint64_t)usage.ru_minflt;
    result->context_switches = (uint64_t)usage.ru_nvcsw + (uint64_t)usage.ru_nivcsw;
    return 0;
}
