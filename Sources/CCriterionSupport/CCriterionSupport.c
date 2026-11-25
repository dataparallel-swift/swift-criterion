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

#if defined(__linux__)
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#elif defined(__APPLE__)
#include <libproc.h>
#include <unistd.h>
#endif

long criterion_process_thread_count(void) {
#if defined(__linux__)
    // A stack buffer keeps this read out of the heap that later batches use.
    char buffer[1024];
    int descriptor = open("/proc/self/stat", O_RDONLY | O_CLOEXEC);
    if (descriptor < 0) {
        return -1;
    }
    ssize_t length = read(descriptor, buffer, sizeof buffer - 1);
    close(descriptor);
    if (length <= 0) {
        return -1;
    }
    buffer[length] = '\0';

    // The command name can contain spaces and parentheses, so fields resume
    // after its last ')'. Field 20 is num_threads.
    const char *field = strrchr(buffer, ')');
    for (int index = 2; field != NULL && index < 20; index++) {
        field = strchr(field + 1, ' ');
    }
    if (field == NULL) {
        return -1;
    }
    char *end;
    long threads = strtol(field + 1, &end, 10);
    return end != field + 1 && threads > 0 ? threads : -1;
#elif defined(__APPLE__)
    struct proc_taskinfo info;
    int size = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, sizeof info);
    return size == (int)sizeof info && info.pti_threadnum > 0 ? info.pti_threadnum : -1;
#else
    return -1;
#endif
}
