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

#define _GNU_SOURCE
#include "CCriterionAllocator.h"
#include <stdlib.h>

#if defined(__linux__) && defined(__GLIBC__)
#include <dlfcn.h>
#include <link.h>
#include <string.h>

static void *entry(void) {
    return dlsym(RTLD_DEFAULT, CRITERION_ALLOCATOR_ENTRY);
}

static const char *const symbols[] = {
    "malloc", "calloc", "realloc", "free", "posix_memalign", "aligned_alloc", "memalign"
};
#endif

const char *criterion_executable_allocator_symbol(void) {
#if defined(__linux__) && defined(__GLIBC__)
    for (size_t i = 0; i < sizeof symbols / sizeof symbols[0]; i++) {
        Dl_info info;
        void *object;
        if (dladdr1(dlsym(RTLD_DEFAULT, symbols[i]), &info, &object, RTLD_DL_LINKMAP)) {
            // glibc leaves the main executable's link-map name empty.
            const struct link_map *map = object;
            if (map->l_name[0] == '\0') return symbols[i];
        }
    }
#endif
    return NULL;
}

int criterion_allocator_is_preloaded(void) {
#if defined(__linux__) && defined(__GLIBC__)
    return entry() != NULL;
#else
    return 0;
#endif
}

int criterion_preloaded_allocator(const char *path, const criterion_allocator **table) {
    *table = NULL;
#if defined(__linux__) && defined(__GLIBC__)
    void *symbol = entry();
    Dl_info provider;
    if (!symbol || !dladdr(symbol, &provider)) return CRITERION_PRELOAD_MISSING;
    char *value = realpath(provider.dli_fname, NULL);
    char *expected = realpath(path, NULL);
    int matches = value && expected && strcmp(expected, value) == 0;
    free(value);
    free(expected);
    if (!matches) return CRITERION_PRELOAD_CONFLICT;

    void *revision = dlsym(RTLD_DEFAULT, CRITERION_ALLOCATOR_REVISION_ENTRY);
    Dl_info revision_provider;
    if (!revision || !dladdr(revision, &revision_provider) || revision_provider.dli_fbase != provider.dli_fbase ||
        ((uint32_t (*)(void))revision)() != CRITERION_ALLOCATOR_REVISION) {
        return CRITERION_PRELOAD_WRONG_REVISION;
    }

    // Every covered call must resolve to the same object as the API. A
    // conflicting preload or a link-time override would miss some events.
    for (size_t i = 0; i < sizeof symbols / sizeof symbols[0]; i++) {
        Dl_info allocator;
        if (!dladdr(dlsym(RTLD_DEFAULT, symbols[i]), &allocator) || allocator.dli_fbase != provider.dli_fbase) {
            return CRITERION_PRELOAD_CONFLICT;
        }
    }
    *table = ((const criterion_allocator *(*)(void))symbol)();
    return *table ? CRITERION_PRELOAD_READY : CRITERION_PRELOAD_MISSING;
#else
    (void)path;
    return CRITERION_PRELOAD_MISSING;
#endif
}
