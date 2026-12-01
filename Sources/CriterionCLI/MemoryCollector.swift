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

import CCriterionSupport
import Criterion
import Foundation

enum MemoryCollector {
    /// Collects allocation traffic from the warmed operation batch. Outputs are
    /// released inside the measured scope; setup and teardown are outside it.
    static func measureAllocations(
        _ benchmark: Benchmark,
        allocator: criterion_allocator,
        configuration: MemoryConfiguration,
        isolation: isolated (any Actor)?
    ) async throws -> Allocation {
        try memoryRequire(benchmark.execution != nil, "executable benchmark required")
        let identity = BenchmarkRunIdentity()
        try install(allocator)

        let (snapshot, capacity) = try await benchmark.withFixedOperationsAsync(
            configuration,
            isolation: isolation
        ) { operations in
            let snapshot: criterion_memory_snapshot
            try begin(allocator)
            do {
                try await operations()
                snapshot = allocator.end()
            } catch {
                _ = allocator.end()
                throw error
            }
            try validate(snapshot)
            return (snapshot, allocator.capacity())
        }
        return Allocation(identity: identity, snapshot: snapshot, allocator: allocator, capacity: capacity)
    }

    private static func install(_ allocator: criterion_allocator) throws {
        try memoryRequire(allocator.install() == 1, "memory backend unavailable or allocator hook already owned")
    }

    private static func begin(_ allocator: criterion_allocator) throws {
        try memoryRequire(
            allocator.begin() == 1,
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

    /// Compact transport for the instrumented pass. Returning the full result
    /// through the async collector can grow the task's allocation slab while
    /// the allocation scope is active.
    struct Allocation: Codable, Sendable {
        let identity: BenchmarkRunIdentity
        let processIdentifier: Int
        let backend: String
        let ledgerCapacity: Int?
        let allocationEvents: UInt64
        let requestedBytes: UInt64
        let heap: MemoryHeapEvidence

        fileprivate init(
            identity: BenchmarkRunIdentity,
            snapshot: criterion_memory_snapshot,
            allocator: criterion_allocator,
            capacity: UInt32
        ) {
            self.identity = identity
            processIdentifier = Int(ProcessInfo.processInfo.processIdentifier)
            backend = String(cString: allocator.backend())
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

        func result(
            name: String,
            description: String?,
            execution: BenchmarkExecution,
            configuration: MemoryConfiguration
        ) throws -> MemoryAllocationResult {
            let result = MemoryAllocationResult(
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
                heap: heap
            )
            try result.validate()
            return result
        }
    }
}
