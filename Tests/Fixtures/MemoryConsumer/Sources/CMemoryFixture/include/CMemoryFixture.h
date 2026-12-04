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

#include <stddef.h>
#include <stdint.h>

uint64_t memory_fixture_allocate(size_t size);
void *memory_fixture_retain(size_t size);
void memory_fixture_free(void *pointer);
uint64_t memory_fixture_rss(void);

void memory_fixture_exhaust_capacity(void);
void memory_fixture_wait(const char *ready_path, const char *request_path);
void memory_fixture_record(const char *path, const char *event);
int memory_fixture_has_plain_allocator(void);

uint64_t memory_fixture_touch_pages(int pages);
uint64_t memory_fixture_burn_cpu(void);
uint64_t memory_fixture_instructions(uint64_t iterations);
uint32_t memory_fixture_chase(const uint32_t *links, size_t iterations);
uint64_t memory_fixture_branches(const uint8_t *choices, size_t count);
