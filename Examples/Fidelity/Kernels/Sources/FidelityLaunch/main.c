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

// Usage: fidelity-launch OUTPUT -- PROGRAM [ARGUMENTS...]
//
// Spawns PROGRAM with the current environment, waits for it, and appends one
// JSON line to OUTPUT with its whole-process elapsed time and resource usage.
// The launcher is a small C program so that the child's ru_maxrss, which Linux
// seeds from the pre-exec image's high-water mark, is not dominated by the
// launcher itself. Resource usage includes descendants the child waited for.

#define _GNU_SOURCE
#include <errno.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>

extern char **environ;

static unsigned long long now_ns(void) {
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return (unsigned long long)time.tv_sec * 1000000000ULL + (unsigned long long)time.tv_nsec;
}

static long long microseconds(struct timeval value) {
    return (long long)value.tv_sec * 1000000LL + (long long)value.tv_usec;
}

int main(int argc, char **argv) {
    if (argc < 4 || strcmp(argv[2], "--") != 0) {
        fprintf(stderr, "usage: fidelity-launch OUTPUT -- PROGRAM [ARGUMENTS...]\n");
        return 2;
    }

    unsigned long long start = now_ns();
    pid_t child;
    int spawned = posix_spawnp(&child, argv[3], NULL, NULL, &argv[3], environ);
    if (spawned != 0) {
        fprintf(stderr, "fidelity-launch: cannot spawn %s: %s\n", argv[3], strerror(spawned));
        return 127;
    }

    int status = 0;
    struct rusage usage;
    while (wait4(child, &status, 0, &usage) < 0) {
        if (errno != EINTR) {
            perror("fidelity-launch: wait4");
            return 127;
        }
    }
    unsigned long long elapsed = now_ns() - start;

#ifdef __APPLE__
    long long peak_bytes = (long long)usage.ru_maxrss;
#else
    long long peak_bytes = (long long)usage.ru_maxrss * 1024LL;
#endif
    int exit_code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    int signal_number = WIFSIGNALED(status) ? WTERMSIG(status) : 0;

    FILE *output = fopen(argv[1], "a");
    if (output == NULL) {
        perror("fidelity-launch: output");
        return 127;
    }
    fprintf(
        output,
        "{\"record\":\"external\",\"wall_ns\":%llu,\"peak_rss_bytes\":%lld,\"user_us\":%lld,"
        "\"system_us\":%lld,\"minor_faults\":%ld,\"major_faults\":%ld,\"voluntary_switches\":%ld,"
        "\"involuntary_switches\":%ld,\"exit\":%d,\"signal\":%d}\n",
        elapsed,
        peak_bytes,
        microseconds(usage.ru_utime),
        microseconds(usage.ru_stime),
        usage.ru_minflt,
        usage.ru_majflt,
        usage.ru_nvcsw,
        usage.ru_nivcsw,
        exit_code,
        signal_number
    );
    fclose(output);

    if (signal_number != 0) {
        return 128 + signal_number;
    }
    return exit_code;
}
