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

// Linux ru_maxrss can retain a pre-exec high-water mark. VmHWM belongs to
// the current mm (executable image), so a large orchestrator cannot inflate it.
// Read with fixed stack storage after scope exit, before teardown/serialization.
#include <sys/resource.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>

int criterion_process_peak_rss(uint64_t *bytes) {
#if defined(__APPLE__) && defined(__MACH__)
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage) != 0 || usage.ru_maxrss <= 0) {
        return 0;
    }
    *bytes = (uint64_t)usage.ru_maxrss;
    return 1;
#elif defined(__linux__)
    int fd = open("/proc/self/status", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return 0;
    }
    char buffer[8192];
    ssize_t count;
    do {
        count = read(fd, buffer, sizeof(buffer) - 1);
    } while (count < 0 && errno == EINTR);
    close(fd);
    if (count <= 0) {
        return 0;
    }
    buffer[count] = 0;
    char *line = strstr(buffer, "\nVmHWM:");
    if (!line) {
        return 0;
    }
    line += 7;
    while (*line == ' ' || *line == '\t') line++;
    uint64_t value = 0;
    if (*line < '0' || *line > '9') {
        return 0;
    }
    while (*line >= '0' && *line <= '9') {
        unsigned digit = (unsigned)(*line++ - '0');
        if (value > (UINT64_MAX - digit) / 10) {
            return 0;
        }
        value = value * 10 + digit;
    }
    while (*line == ' ' || *line == '\t') line++;
    if (strncmp(line, "kB\n", 3) != 0 || value == 0 || value > UINT64_MAX / 1024) {
        return 0;
    }
    *bytes = value * 1024;
    return 1;
#else
    (void)bytes;
    return 0;
#endif
}

const char *criterion_process_rss_source(void) {
#if defined(__APPLE__) && defined(__MACH__)
    return "getrusage.ru_maxrss-bytes-v1";
#elif defined(__linux__)
    return "proc-self-status.VmHWM-kibibytes-v1";
#else
    return "unsupported";
#endif
}

criterion_rss_window criterion_rss_window_start(void) {
    criterion_rss_window window = { .status = CRITERION_RSS_WINDOW_UNSUPPORTED };
#if defined(__linux__)
    window.status = CRITERION_RSS_WINDOW_INITIAL_READ_FAILED;
    if (!criterion_process_peak_rss(&window.previous_peak_bytes)) {
        return window;
    }

    window.status = CRITERION_RSS_WINDOW_RESET_FAILED;
    int fd = open("/proc/self/clear_refs", O_WRONLY | O_CLOEXEC);
    if (fd < 0) {
        return window;
    }
    ssize_t count;
    do {
        count = write(fd, "5", 1);
    } while (count < 0 && errno == EINTR);
    close(fd);
    if (count != 1) {
        return window;
    }

    window.status = criterion_process_peak_rss(&window.baseline_bytes) ?
        CRITERION_RSS_WINDOW_AVAILABLE : CRITERION_RSS_WINDOW_BASELINE_READ_FAILED;
#endif
    return window;
}

int criterion_rss_window_finish(
    criterion_rss_window *window, uint64_t *process_peak_bytes, uint64_t *window_peak_bytes
) {
    uint64_t peak;
    if (!criterion_process_peak_rss(&peak)) {
        return 0;
    }

    *process_peak_bytes = peak;
    if (window->previous_peak_bytes > *process_peak_bytes) {
        *process_peak_bytes = window->previous_peak_bytes;
    }
    if (window->baseline_bytes > *process_peak_bytes) {
        *process_peak_bytes = window->baseline_bytes;
    }
    *window_peak_bytes = 0;
    if (window->status == CRITERION_RSS_WINDOW_AVAILABLE) {
        if (peak >= window->baseline_bytes) {
            *window_peak_bytes = peak;
        } else {
            // Current RSS may briefly exceed the kernel's stored high-water
            // value. If readings go backwards, retain only the observed peak.
            window->status = CRITERION_RSS_WINDOW_PEAK_BELOW_BASELINE;
        }
    }
    return 1;
}
