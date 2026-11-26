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

import CCriterionMemory
import Criterion
import CriterionAllocation

/// Fixed-count allocation collection in the current process, without CLI or
/// subprocess orchestration. Link this library only into memory executables.
///
/// Installation lasts for the process lifetime. Callers must provide exclusive
/// access to collection and install before starting application workers. All
/// observed process threads contribute; operation-owned work must finish before
/// return. Competing allocator profilers/sanitizers are unsupported.
public enum MemoryBenchmarkRunner {
    /// Collects one synchronous definition. Unsupported/async definitions fail
    /// before setup. Setup succeeds once, then teardown runs exactly once on all
    /// paths. Cancellation is checked at phase boundaries; operations cooperate.
    public static func measure(
        _ benchmark: Benchmark,
        configuration: MemoryConfiguration = .standard
    ) throws -> MemoryBenchmarkResult {
        try MemoryCollector.measure(benchmark, allocator: criterion_allocator_v1().pointee, configuration: configuration)
    }

    /// Collects a synchronous or native async definition on the caller's isolation.
    /// Outputs are observed and released inside allocation collection. Setup,
    /// warmup and teardown are outside allocation collection. Current-process RSS
    /// includes instrumentation and is read before teardown.
    public static func measureAsync(
        _ benchmark: Benchmark,
        configuration: MemoryConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> MemoryBenchmarkResult {
        try await MemoryCollector.measureAsync(
            benchmark,
            allocator: criterion_allocator_v1().pointee,
            configuration: configuration,
            isolation: isolation
        )
    }
}
