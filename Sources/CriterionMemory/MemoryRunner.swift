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
import Foundation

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
        try memoryRequire(benchmark.execution == .synchronous, "synchronous executable benchmark required")
        let identity = BenchmarkRunIdentity()
        try install()

        let evidence = try benchmark.withOperations { repeatOperations in
            try Task.checkCancellation()
            if configuration.warmup > 0 {
                try repeatOperations(configuration.warmup)
            }

            try Task.checkCancellation()
            let snapshot: criterion_memory_snapshot
            try begin()
            do {
                try repeatOperations(configuration.operations)
                snapshot = criterion_memory_end()
            } catch {
                _ = criterion_memory_end()
                throw error
            }

            let rss = try residentBytes()
            try validate(snapshot)
            try Task.checkCancellation()
            return (snapshot, rss)
        }

        return try finish(benchmark, configuration, identity, evidence)
    }

    /// Collects a synchronous or native async definition on the caller's isolation.
    /// Outputs are observed and released inside allocation collection. Setup,
    /// warmup and teardown are outside; RSS includes them through scope exit.
    public static func measureAsync(
        _ benchmark: Benchmark,
        configuration: MemoryConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> MemoryBenchmarkResult {
        try memoryRequire(benchmark.execution != nil, "executable benchmark required")
        let identity = BenchmarkRunIdentity()
        try install()

        let evidence = try await benchmark.withOperationsAsync(isolation: isolation) { repeatOperations in
            try Task.checkCancellation()
            if configuration.warmup > 0 {
                try await repeatOperations(configuration.warmup)
            }

            try Task.checkCancellation()
            let snapshot: criterion_memory_snapshot
            try begin()
            do {
                try await repeatOperations(configuration.operations)
                snapshot = criterion_memory_end()
            } catch {
                _ = criterion_memory_end()
                throw error
            }

            let rss = try residentBytes()
            try validate(snapshot)
            try Task.checkCancellation()
            return (snapshot, rss)
        }

        return try finish(benchmark, configuration, identity, evidence)
    }

    private static func install() throws {
        try memoryRequire(criterion_memory_install() == 1, "memory backend unavailable or allocator hook already owned")
    }

    private static func begin() throws {
        try memoryRequire(
            criterion_memory_begin() == 1,
            "cannot begin allocation scope (overlap or changed allocator hook)"
        )
    }

    private static func validate(_ snapshot: criterion_memory_snapshot) throws {
        let reasons: [(UInt32, String)] = [
            (UInt32(CRITERION_MEMORY_OVERFLOW), "counter overflow"),
            (UInt32(CRITERION_MEMORY_CAPACITY), "allocation ledger could not grow"),
            (UInt32(CRITERION_MEMORY_PROTOCOL), "scope or ledger protocol violation"),
            (UInt32(CRITERION_MEMORY_HOOK_CHANGED), "allocator hook replaced"),
        ]
        let names = reasons.filter { snapshot.errors & $0.0 != 0 }.map(\.1).joined(separator: ", ")
        try memoryRequire(
            snapshot.errors == 0,
            "invalid allocation evidence: backend flags \(snapshot.errors) (\(names))"
        )
    }

    private static func residentBytes() throws -> UInt64 {
        var bytes: UInt64 = 0
        try memoryRequire(criterion_memory_peak_rss(&bytes) == 1, "cannot read process peak RSS")
        return bytes
    }

    private static func finish(
        _ benchmark: Benchmark,
        _ configuration: MemoryConfiguration,
        _ identity: BenchmarkRunIdentity,
        _ evidence: (criterion_memory_snapshot, UInt64)
    ) throws -> MemoryBenchmarkResult {
        let (snapshot, rss) = evidence
        let heap: MemoryHeapEvidence = snapshot.has_live_usable_bytes == 1
            ? .available(.init(
                baselineBytes: snapshot.baseline_live_usable_bytes,
                peakAdditionalBytes: snapshot.peak_additional_usable_bytes,
                exitDeltaBytes: snapshot.exit_live_usable_delta
            ))
            : .unavailable(reason: "live-heap accounting is not implemented by this backend")

        let result = MemoryBenchmarkResult(
            identity: identity,
            name: benchmark.name,
            description: benchmark.description,
            execution: benchmark.execution!,
            configuration: configuration,
            backend: String(cString: criterion_memory_backend()),
            ledgerCapacity: criterion_memory_capacity() == 0 ? nil : Int(criterion_memory_capacity()),
            processIdentifier: Int(ProcessInfo.processInfo.processIdentifier),
            allocationEvents: snapshot.events,
            requestedBytes: snapshot.requested_bytes,
            heap: heap,
            processPeakResidentBytes: rss,
            residentSource: String(cString: criterion_memory_rss_source())
        )
        try result.validate()
        return result
    }
}
