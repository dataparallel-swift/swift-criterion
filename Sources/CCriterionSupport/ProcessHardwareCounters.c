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

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "CCriterionSupport.h"
#include <stdlib.h>

#if defined(__linux__) && defined(__GLIBC__) && defined(__aarch64__)
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/perf_event.h>
#include <sched.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>

static int leader_fd = -1;
static int member_fd = -1;
static cpu_set_t initial_affinity;
static char affinity_text[CPU_SETSIZE * 5];
static char pmu_name[64];
static char hardware_error[192] = "hardware counters were not opened at worker startup";

static int fail(const char *message) {
    snprintf(hardware_error, sizeof(hardware_error), "%s", message);
    return 0;
}

static int fail_errno(const char *message) {
    const int error = errno;
    snprintf(hardware_error, sizeof(hardware_error), "%s (errno %d: %s)", message, error, strerror(error));
    return 0;
}

static int is_worker(void) {
    const int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return 0;
    char data[4096 + 64];
    const ssize_t length = read(fd, data, sizeof(data));
    close(fd);
    if (length <= 0)
        return 0;
    const char *separator = memchr(data, 0, (size_t)length);
    if (!separator)
        return 0;
    static const char flag[] = "--criterion-diagnostic-worker";
    const size_t remaining = (size_t)(data + length - (separator + 1));
    return remaining >= sizeof(flag) && memcmp(separator + 1, flag, sizeof(flag)) == 0;
}

static int one_thread(void) {
    DIR *tasks = opendir("/proc/self/task");
    if (!tasks)
        return 0;
    int count = 0;
    const struct dirent *entry;
    errno = 0;
    while ((entry = readdir(tasks))) {
        if (entry->d_name[0] >= '0' && entry->d_name[0] <= '9')
            ++count;
    }
    const int succeeded = errno == 0;
    closedir(tasks);
    return succeeded && count == 1;
}

static int subset(const cpu_set_t *cpus, const cpu_set_t *scope) {
    for (int cpu = 0; cpu < CPU_SETSIZE; ++cpu)
        if (CPU_ISSET(cpu, cpus) && !CPU_ISSET(cpu, scope))
            return 0;
    return CPU_COUNT(cpus) != 0;
}

static int affinity_is_covered(void) {
    DIR *tasks = opendir("/proc/self/task");
    if (!tasks)
        return fail_errno("could not enumerate worker threads");
    int count = 0;
    int result = 1;
    for (;;) {
        errno = 0;
        const struct dirent *entry = readdir(tasks);
        if (!entry) {
            if (errno != 0)
                result = fail_errno("could not enumerate worker threads");
            break;
        }
        char *end;
        long tid = strtol(entry->d_name, &end, 10);
        if (*end || tid <= 0)
            continue;
        cpu_set_t cpus;
        if (sched_getaffinity((pid_t)tid, sizeof(cpus), &cpus) != 0) {
            if (errno == ESRCH)
                continue;
            result = fail_errno("could not read worker thread affinity");
            break;
        }
        if (!subset(&cpus, &initial_affinity)) {
            result = fail("a worker thread widened the initial CPU affinity");
            break;
        }
        ++count;
    }
    closedir(tasks);
    return result && (count > 0 || fail("no worker thread affinity was readable"));
}

static int read_line(const char *device, const char *attribute, char *line, size_t capacity) {
    char path[512];
    const int length = snprintf(path, sizeof(path), "/sys/bus/event_source/devices/%s/%s", device, attribute);
    if (length < 0 || (size_t)length >= sizeof(path))
        return 0;
    FILE *file = fopen(path, "r");
    if (!file)
        return 0;
    const int read_ok = fgets(line, (int)capacity, file) != NULL && strchr(line, '\n') != NULL;
    fclose(file);
    return read_ok;
}

static int parse_cpus(const char *cursor, cpu_set_t *cpus) {
    CPU_ZERO(cpus);
    while (*cursor >= '0' && *cursor <= '9') {
        char *end;
        const unsigned long first = strtoul(cursor, &end, 10);
        unsigned long last = first;
        cursor = end;
        if (*cursor == '-') {
            ++cursor;
            if (*cursor < '0' || *cursor > '9')
                return 0;
            last = strtoul(cursor, &end, 10);
            cursor = end;
        }
        if (first > last || last >= CPU_SETSIZE)
            return 0;
        for (unsigned long cpu = first; cpu <= last; ++cpu)
            CPU_SET(cpu, cpus);
        if (*cursor == '\n')
            return CPU_COUNT(cpus) != 0;
        if (*cursor != ',')
            return 0;
        ++cursor;
    }
    return 0;
}

static unsigned find_pmu(void) {
    DIR *devices = opendir("/sys/bus/event_source/devices");
    if (!devices) {
        fail_errno("could not enumerate Linux CPU PMUs");
        return 0;
    }
    unsigned selected_type = 0;
    int affinity_mismatch = 0;
    fail("no supported ARM CPU PMU with a readable CPU mask was found");
    for (;;) {
        errno = 0;
        const struct dirent *entry = readdir(devices);
        if (!entry) {
            if (errno != 0) {
                fail_errno("could not enumerate Linux CPU PMUs");
                selected_type = 0;
            } else if (!selected_type && affinity_mismatch) {
                fail("worker affinity does not fit one supported ARM CPU PMU; use taskset with a single PMU CPU mask");
            }
            break;
        }
        // ACPI and device-tree drivers can expose different PMUv3 names.
        if (strncmp(entry->d_name, "armv8_", 6) != 0 && strncmp(entry->d_name, "armv9_", 6) != 0)
            continue;
        char line[CPU_SETSIZE * 5];
        cpu_set_t scope;
        unsigned type;
        if (!read_line(entry->d_name, "cpus", line, sizeof(line)) || !parse_cpus(line, &scope))
            continue;
        if (!subset(&initial_affinity, &scope)) {
            affinity_mismatch = 1;
            continue;
        }
        if (!read_line(entry->d_name, "type", line, sizeof(line)) || sscanf(line, "%u", &type) != 1
            || type == 0 || strlen(entry->d_name) >= sizeof(pmu_name)) {
            fail("could not read the selected CPU PMU type");
            selected_type = 0;
            break;
        }
        if (selected_type) {
            fail("more than one CPU PMU covers the worker affinity");
            selected_type = 0;
            break;
        }
        selected_type = type;
        strcpy(pmu_name, entry->d_name);
    }
    closedir(devices);
    return selected_type;
}

typedef struct {
    const char *name;
    uint64_t config;
} hardware_event;

typedef struct {
    const char *name;
    hardware_event first;
    hardware_event second;
} hardware_profile;

static const hardware_profile profiles[] = {
    {"hardware", {"cpu_cycles", 0x11}, {"inst_retired", 0x08}},
    {"cache", {"l1d_cache", 0x04}, {"l1d_cache_refill", 0x03}},
    {"branches", {"br_retired", 0x21}, {"br_mis_pred_retired", 0x22}},
};

static const hardware_profile *active_profile;

static const hardware_profile *find_profile(const char *name) {
    for (size_t i = 0; i < sizeof(profiles) / sizeof(*profiles); ++i) {
        if (strcmp(profiles[i].name, name) == 0)
            return &profiles[i];
    }
    return NULL;
}

// ARM PMUv3 publishes architected event aliases with a single field in
// config. Reject missing or different mappings instead of guessing an event.
static int supports_event(hardware_event event) {
    char attribute[64];
    char line[64];
    snprintf(attribute, sizeof(attribute), "events/%s", event.name);
    if (!read_line(pmu_name, attribute, line, sizeof(line)) || strncmp(line, "event=0x", 8) != 0)
        return 0;
    char *end;
    const unsigned long code = strtoul(line + 8, &end, 16);
    return code == event.config && strcmp(end, "\n") == 0;
}

static int open_event(unsigned type, hardware_event event, int group) {
    struct perf_event_attr attr = {
        .type = type,
        .size = PERF_ATTR_SIZE_VER0,
        .config = event.config,
        .disabled = 1,
        .inherit = 1,
        .inherit_stat = 1,
        .exclude_kernel = 1,
        .exclude_hv = 1,
        .read_format = PERF_FORMAT_TOTAL_TIME_ENABLED | PERF_FORMAT_TOTAL_TIME_RUNNING,
    };
    // Set inherit_thread in the stable perf ABI even with pre-5.13 headers.
    // Kernels without thread-only inheritance reject this reserved bit.
    unsigned char *flags =
        (unsigned char *)&attr + offsetof(struct perf_event_attr, read_format) + sizeof(attr.read_format);
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    flags[4] |= 0x10;
#else
    flags[4] |= 0x08;
#endif
    const int fd = (int)syscall(SYS_perf_event_open, &attr, 0, -1, group, PERF_FLAG_FD_CLOEXEC);
    if (fd < 0) {
        const int error = errno;
        const char *hint = group < 0 && error == EINVAL ? "; check kernel support for thread-only inheritance" : "";
        snprintf(hardware_error, sizeof(hardware_error), "could not open user-space event %s (errno %d: %s)%s",
                 event.name, error, strerror(error), hint);
    }
    return fd;
}

static void record_affinity(void) {
    size_t written = 0;
    for (int cpu = 0; cpu < CPU_SETSIZE; ++cpu) {
        if (CPU_ISSET(cpu, &initial_affinity)) {
            written += (size_t)snprintf(affinity_text + written, sizeof(affinity_text) - written,
                                        "%s%d", written ? "," : "", cpu);
        }
    }
}

// The diagnostic marker is private to the clean worker. Open on its sole
// startup thread so executor threads created by setup inherit the same group.
__attribute__((constructor))
static void prepare_hardware_diagnostics(void) {
    const char *name = getenv("CRITERION_HARDWARE_DIAGNOSTICS");
    if (!name || !is_worker())
        return;
    const hardware_profile *profile = find_profile(name);
    unsetenv("CRITERION_HARDWARE_DIAGNOSTICS");
    if (!profile) {
        fail("unknown startup hardware profile");
        return;
    }
    if (!one_thread()) {
        fail("hardware diagnostics require opening events before startup creates threads");
        return;
    }
    if (sched_getaffinity(0, sizeof(initial_affinity), &initial_affinity) != 0) {
        fail_errno("could not read initial worker affinity");
        return;
    }
    const unsigned type = find_pmu();
    if (!type)
        return;
    record_affinity();

    char format[64];
    if (!read_line(pmu_name, "format/event", format, sizeof(format)) || strcmp(format, "config:0-15\n") != 0) {
        fail("unsupported ARM CPU PMU event encoding");
        return;
    }
    if (!supports_event(profile->first) || !supports_event(profile->second)) {
        snprintf(hardware_error, sizeof(hardware_error), "%s does not expose %s and %s with the expected event codes",
                 pmu_name, profile->first.name, profile->second.name);
        return;
    }

    leader_fd = open_event(type, profile->first, -1);
    if (leader_fd < 0)
        return;
    member_fd = open_event(type, profile->second, leader_fd);
    if (member_fd < 0) {
        criterion_hardware_cancel();
        return;
    }
    active_profile = profile;
    if (!one_thread()) {
        fail("threads started before hardware event inheritance was established");
        criterion_hardware_cancel();
    }
}

int criterion_hardware_prepare(const char *profile) {
    if (leader_fd < 0)
        return 0;
    if (strcmp(profile, active_profile->name) != 0)
        return fail("hardware profile does not match the group opened at startup");
    return affinity_is_covered();
}

int criterion_hardware_begin(void) {
    if (ioctl(leader_fd, PERF_EVENT_IOC_ENABLE, PERF_IOC_FLAG_GROUP) != 0)
        return fail_errno("could not enable grouped hardware counters");
    return 1;
}

static int read_event(int fd, criterion_hardware_reading *result) {
    const ssize_t length = read(fd, result, sizeof(*result));
    if (length < 0)
        return fail_errno("could not read a hardware counter");
    if ((size_t)length != sizeof(*result) || result->running_nanoseconds > result->enabled_nanoseconds)
        return fail("hardware counter returned invalid scheduling evidence");
    if (!result->running_nanoseconds)
        return fail("a hardware counter was never scheduled");
    return 1;
}

int criterion_hardware_stop(void) {
    if (ioctl(leader_fd, PERF_EVENT_IOC_DISABLE, PERF_IOC_FLAG_GROUP) != 0)
        return fail_errno("could not disable grouped hardware counters");
    return 1;
}

int criterion_hardware_read(criterion_hardware_counters *result) {
    // Inherited events are read individually. The group controls scheduling
    // and the collection window; a grouped read is unnecessary.
    return read_event(leader_fd, &result->first)
        && read_event(member_fd, &result->second)
        && affinity_is_covered();
}

void criterion_hardware_cancel(void) {
    if (member_fd >= 0)
        close(member_fd);
    if (leader_fd >= 0)
        close(leader_fd);
    member_fd = -1;
    leader_fd = -1;
}

const char *criterion_hardware_error(void) { return hardware_error; }
const char *criterion_hardware_pmu(void) { return pmu_name; }
const char *criterion_hardware_affinity(void) { return affinity_text; }

#else
int criterion_hardware_prepare(const char *profile) { (void)profile; return 0; }
int criterion_hardware_begin(void) { return 0; }
int criterion_hardware_stop(void) { return 0; }
int criterion_hardware_read(criterion_hardware_counters *result) { (void)result; return 0; }
void criterion_hardware_cancel(void) {}
const char *criterion_hardware_error(void) { return "hardware diagnostics require a supported ARM Linux CPU PMU"; }
const char *criterion_hardware_pmu(void) { return ""; }
const char *criterion_hardware_affinity(void) { return ""; }
#endif
