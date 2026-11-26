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

        let (snapshot, capacity, rss) = try benchmark.withFixedOperations(configuration) { operations in
            let snapshot: criterion_memory_snapshot
            try begin()
            do {
                try operations()
                snapshot = criterion_memory_end()
            } catch {
                _ = criterion_memory_end()
                throw error
            }
            let rss = try ProcessResidentMemory.peak()
            try validate(snapshot)
            return (snapshot, criterion_memory_capacity(), rss)
        }
        let allocation = Allocation(identity: identity, snapshot: snapshot, capacity: capacity)
        return try allocation.result(for: benchmark, configuration: configuration, resident: rss)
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
        let (allocation, rss) = try await collectAsync(benchmark, configuration: configuration, isolation: isolation) {
            try ProcessResidentMemory.peak()
        }
        return try allocation.result(for: benchmark, configuration: configuration, resident: rss)
    }

    package static func measureAllocations(
        _ benchmark: Benchmark,
        configuration: MemoryConfiguration,
        isolation: isolated (any Actor)?
    ) async throws -> Allocation {
        let (allocation, ()) = try await collectAsync(benchmark, configuration: configuration, isolation: isolation) {}
        return allocation
    }

    private static func collectAsync<T>(
        _ benchmark: Benchmark,
        configuration: MemoryConfiguration,
        isolation: isolated (any Actor)?,
        afterScope: () throws -> T
    ) async throws -> (Allocation, T) {
        try memoryRequire(benchmark.execution != nil, "executable benchmark required")
        let identity = BenchmarkRunIdentity()
        try install()

        let (snapshot, capacity, extra) = try await benchmark.withFixedOperationsAsync(
            configuration,
            isolation: isolation
        ) { operations in
            let snapshot: criterion_memory_snapshot
            try begin()
            do {
                try await operations()
                snapshot = criterion_memory_end()
            } catch {
                _ = criterion_memory_end()
                throw error
            }
            let extra = try afterScope()
            try validate(snapshot)
            return (snapshot, criterion_memory_capacity(), extra)
        }
        return (Allocation(identity: identity, snapshot: snapshot, capacity: capacity), extra)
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

    /// Worker transport for the instrumented pass, before pairing with an RSS result.
    package struct Allocation: Codable, Sendable {
        package let identity: BenchmarkRunIdentity
        let processIdentifier: Int
        let backend: String
        let ledgerCapacity: Int?
        let allocationEvents: UInt64
        let requestedBytes: UInt64
        let heap: MemoryHeapEvidence

        fileprivate init(identity: BenchmarkRunIdentity, snapshot: criterion_memory_snapshot, capacity: UInt32) {
            self.identity = identity
            processIdentifier = Int(ProcessInfo.processInfo.processIdentifier)
            backend = String(cString: criterion_memory_backend())
            ledgerCapacity = capacity == 0 ? nil : Int(capacity)
            allocationEvents = snapshot.events
            requestedBytes = snapshot.requested_bytes
            heap = snapshot.has_live_usable_bytes == 1
                ? .available(.init(
                    baselineBytes: snapshot.baseline_live_usable_bytes,
                    peakAdditionalBytes: snapshot.peak_additional_usable_bytes,
                    exitDeltaBytes: snapshot.exit_live_usable_delta
                ))
                : .unavailable(reason: "live-heap accounting is not implemented by this backend")
        }

        fileprivate func result(
            for benchmark: Benchmark,
            configuration: MemoryConfiguration,
            resident: ProcessResidentMemory
        ) throws -> MemoryBenchmarkResult {
            try result(
                name: benchmark.name,
                description: benchmark.description,
                execution: benchmark.execution!,
                configuration: configuration,
                resident: resident
            )
        }

        package func result(
            name: String,
            description: String?,
            execution: BenchmarkExecution,
            configuration: MemoryConfiguration,
            resident: ProcessResidentMemory
        ) throws -> MemoryBenchmarkResult {
            let result = MemoryBenchmarkResult(
                identity: identity,
                name: name,
                description: description,
                execution: execution,
                configuration: configuration,
                backend: backend,
                ledgerCapacity: ledgerCapacity,
                processIdentifier: processIdentifier,
                allocationEvents: allocationEvents,
                requestedBytes: requestedBytes,
                heap: heap,
                processPeakResidentBytes: resident.bytes,
                residentSource: resident.source
            )
            try result.validate()
            return result
        }
    }
}
