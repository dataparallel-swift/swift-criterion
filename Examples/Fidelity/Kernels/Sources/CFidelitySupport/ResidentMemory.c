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

#include "CFidelitySupport.h"

#if defined(__linux__)
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Read the reference counter without allocating or formatting a report while
// the workload window is open.
uint64_t fidelity_rss_high_water(void) {
    int fd = open("/proc/self/status", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char buffer[8192];
    ssize_t count;
    do {
        count = read(fd, buffer, sizeof(buffer) - 1);
    } while (count < 0 && errno == EINTR);
    close(fd);
    if (count <= 0) return 0;
    buffer[count] = 0;
    const char *line = strstr(buffer, "\nVmHWM:");
    if (!line) return 0;

    errno = 0;
    char *end;
    unsigned long long kib = strtoull(line + 7, &end, 10);
    if (errno) return 0;
    while (*end == ' ' || *end == '\t') end++;
    return strncmp(end, "kB\n", 3) == 0 && kib <= UINT64_MAX / 1024 ? (uint64_t)kib * 1024 : 0;
}

int fidelity_rss_reset(void) {
    int fd = open("/proc/self/clear_refs", O_WRONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t count;
    do {
        count = write(fd, "5", 1);
    } while (count < 0 && errno == EINTR);
    close(fd);
    return count == 1;
}
#endif
