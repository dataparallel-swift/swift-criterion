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

import Foundation

/// Invalid configuration, unsupported instrumentation or invalid memory evidence.
public struct MemoryBenchmarkError: Error, CustomStringConvertible, Sendable {
    /// A diagnostic identifying the rejected configuration or collection.
    public let description: String

    package init(_ description: String) {
        self.description = description
    }
}

package func memoryRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw MemoryBenchmarkError(message) }
}

/// Fixed operation counts. Counts refer to complete benchmark operations.
public struct MemoryConfiguration: Sendable, Equatable, Codable {
    /// Operations inside allocation collection; at least one.
    public let operations: Int
    /// Operations before collection; zero means no warmup.
    public let warmup: Int
    /// One operation after one warmup operation, so first-use allocations
    /// (lazy runtime and library initialization) are excluded by default.
    public static let standard = Self(validated: ())

    private init(validated _: Void) {
        operations = 1
        warmup = 1
    }

    /// Creates counts in the JSON-safe integer range, rejecting negative warmup.
    public init(operations: Int = 1, warmup: Int = 1) throws {
        try memoryRequire((1 ... 9_007_199_254_740_991).contains(operations), "operations must be in 1...(2^53 - 1)")
        try memoryRequire((0 ... 9_007_199_254_740_991).contains(warmup), "warmup must be in 0...(2^53 - 1)")
        self.operations = operations
        self.warmup = warmup
    }

    private struct Payload: Codable {
        let operations: Int
        let warmup: Int
    }

    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try self.init(operations: p.operations, warmup: p.warmup)
    }
}

/// Usable bytes tracked through covered allocator paths since installation.
/// This is not an inventory of the entire process heap.
public struct MemoryHeap: Sendable, Equatable, Codable {
    /// Tracked live usable bytes at scope entry.
    public let baselineBytes: UInt64
    /// Maximum tracked live heap above entry, bounded below by zero.
    public let peakAdditionalBytes: UInt64
    /// Signed change in tracked live heap at scope exit.
    public let exitDeltaBytes: Int64

    package init(baselineBytes: UInt64, peakAdditionalBytes: UInt64, exitDeltaBytes: Int64) {
        self.baselineBytes = baselineBytes
        self.peakAdditionalBytes = peakAdditionalBytes
        self.exitDeltaBytes = exitDeltaBytes
    }

    private struct Wire: Codable {
        let baselineBytes: String
        let peakAdditionalBytes: String
        let exitDeltaBytes: String
    }

    public init(from decoder: any Decoder) throws {
        let p = try Wire(from: decoder)
        baselineBytes = try unsigned(p.baselineBytes)
        peakAdditionalBytes = try unsigned(p.peakAdditionalBytes)
        guard let delta = Int64(p.exitDeltaBytes), String(delta) == p.exitDeltaBytes else {
            throw MemoryBenchmarkError("expected canonical decimal Int64")
        }
        exitDeltaBytes = delta

        try memoryRequire(delta <= 0 || UInt64(delta) <= peakAdditionalBytes, "exit growth exceeds peak heap growth")
        try memoryRequire(delta >= 0 || delta.magnitude <= baselineBytes, "exit heap below zero")
    }

    public func encode(to encoder: any Encoder) throws {
        try Wire(
            baselineBytes: String(baselineBytes),
            peakAdditionalBytes: String(peakAdditionalBytes),
            exitDeltaBytes: String(exitDeltaBytes)
        ).encode(to: encoder)
    }
}

/// Tracked heap is either measured or explicitly unavailable on this backend.
public enum MemoryHeapEvidence: Sendable, Equatable, Codable {
    /// Validated tracked usable-heap evidence.
    case available(MemoryHeap)
    /// A backend limitation, never a fabricated zero-byte measurement.
    case unavailable(reason: String)

    private enum Keys: CodingKey { case status, value, reason }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .status) {
        case "available": self = try .available(c.decode(MemoryHeap.self, forKey: .value))
        case "unavailable":
            let reason = try c.decode(String.self, forKey: .reason)
            try memoryRequire(
                !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "blank unavailable heap reason"
            )
            self = .unavailable(reason: reason)
        default: throw MemoryBenchmarkError("unknown heap availability")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .available(value):
            try c.encode("available", forKey: .status)
            try c.encode(value, forKey: .value)
        case let .unavailable(reason):
            try c.encode("unavailable", forKey: .status)
            try c.encode(reason, forKey: .reason)
        }
    }
}

/// Allocation traffic and tracked heap from one instrumented process.
/// Setup, warmup and teardown are outside the allocation scope.
public struct MemoryAllocationResult: Sendable, Equatable, Codable {
    /// Allocation collection and process identity.
    public let identity: BenchmarkRunIdentity
    /// The selected definition name.
    public let name: String
    /// Optional description of one complete operation.
    public let description: String?
    /// Whether the operation is synchronous or awaited.
    public let execution: BenchmarkExecution
    /// Effective operation and warmup counts.
    public let configuration: MemoryConfiguration
    /// Validated instrumentation implementation identifier.
    public let backend: String
    /// Linux ledger slots at collection end: a power of two that grows with live
    /// allocations. Nil when no ledger is used.
    public let ledgerCapacity: Int?
    /// Native OS process identifier of the allocation worker.
    public let processIdentifier: Int
    /// Successful covered allocations, counting each successful realloc once.
    public let allocationEvents: UInt64
    /// Full requested sizes of successful allocations/reallocations; not net growth.
    public let requestedBytes: UInt64
    /// Tracked heap metrics or an explicit backend limitation.
    public let heap: MemoryHeapEvidence

    /// Derived allocation-event rate per complete operation.
    public var eventsPerOperation: Double {
        Double(allocationEvents) / Double(configuration.operations)
    }

    /// Derived allocation traffic per complete operation, in bytes.
    public var requestedBytesPerOperation: Double {
        Double(requestedBytes) / Double(configuration.operations)
    }

    package init(
        identity: BenchmarkRunIdentity,
        name: String,
        description: String?,
        execution: BenchmarkExecution,
        configuration: MemoryConfiguration,
        backend: String,
        ledgerCapacity: Int?,
        processIdentifier: Int,
        allocationEvents: UInt64,
        requestedBytes: UInt64,
        heap: MemoryHeapEvidence
    ) {
        self.identity = identity
        self.name = name
        self.description = description
        self.execution = execution
        self.configuration = configuration
        self.backend = backend
        self.ledgerCapacity = ledgerCapacity
        self.processIdentifier = processIdentifier
        self.allocationEvents = allocationEvents
        self.requestedBytes = requestedBytes
        self.heap = heap
    }

    fileprivate struct Wire: Codable {
        let identity: BenchmarkRunIdentity
        let name: String
        let description: String?
        let execution: BenchmarkExecution
        let configuration: MemoryConfiguration
        let backend: String
        let ledgerCapacity: Int?
        let processIdentifier: Int
        let allocationEvents: String
        let requestedBytes: String
        let heap: MemoryHeapEvidence
        // Populated only for the direct library's same-process result.
        var processPeakResidentBytes: String?
        var residentSource: String?
    }

    private enum ResidentKeys: CodingKey { case processPeakResidentBytes, residentSource }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: ResidentKeys.self)
        try memoryRequire(
            !fields.contains(.processPeakResidentBytes) && !fields.contains(.residentSource),
            "allocation result contains RSS fields"
        )
        try self.init(wire: Wire(from: decoder))
    }

    fileprivate init(wire p: Wire) throws {
        try self.init(
            identity: p.identity,
            name: p.name,
            description: p.description,
            execution: p.execution,
            configuration: p.configuration,
            backend: p.backend,
            ledgerCapacity: p.ledgerCapacity,
            processIdentifier: p.processIdentifier,
            allocationEvents: unsigned(p.allocationEvents),
            requestedBytes: unsigned(p.requestedBytes),
            heap: p.heap
        )
        try validate()
    }

    public func encode(to encoder: any Encoder) throws {
        try wire().encode(to: encoder)
    }

    fileprivate func wire() throws -> Wire {
        try validate()
        return Wire(
            identity: identity,
            name: name,
            description: description,
            execution: execution,
            configuration: configuration,
            backend: backend,
            ledgerCapacity: ledgerCapacity,
            processIdentifier: processIdentifier,
            allocationEvents: String(allocationEvents),
            requestedBytes: String(requestedBytes),
            heap: heap
        )
    }

    package func validate() throws {
        try memoryRequire(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "blank benchmark name")
        try memoryRequire(
            (1 ... 9_007_199_254_740_991).contains(processIdentifier),
            "invalid process evidence"
        )
        try memoryRequire(allocationEvents > 0 || requestedBytes == 0, "requested bytes without allocation events")
        switch (backend, heap) {
        case ("glibc-entry-points-v1", .available):
            try memoryRequire(
                ledgerCapacity.map { (4096 ... 1 << 30).contains($0) && $0 & ($0 - 1) == 0 } == true,
                "unsupported Linux instrumentation configuration"
            )
        case ("darwin-malloc-logger-v1", .unavailable):
            try memoryRequire(
                ledgerCapacity == nil,
                "unsupported macOS instrumentation configuration"
            )
        default: throw MemoryBenchmarkError("unsupported backend or inconsistent heap capability")
        }
    }
}

/// Allocation and RSS evidence measured together by the current-process library.
public struct MemoryBenchmarkResult: Sendable, Equatable, Codable {
    /// Allocation evidence from the process that supplied the RSS measurement.
    public let allocation: MemoryAllocationResult
    /// Whole-process RSS high-water mark in bytes, read before teardown.
    public let processPeakResidentBytes: UInt64
    /// Platform source and conversion used for RSS.
    public let residentSource: String

    public var identity: BenchmarkRunIdentity {
        allocation.identity
    }

    public var name: String {
        allocation.name
    }

    public var description: String? {
        allocation.description
    }

    public var execution: BenchmarkExecution {
        allocation.execution
    }

    public var configuration: MemoryConfiguration {
        allocation.configuration
    }

    public var backend: String {
        allocation.backend
    }

    public var ledgerCapacity: Int? {
        allocation.ledgerCapacity
    }

    public var processIdentifier: Int {
        allocation.processIdentifier
    }

    public var allocationEvents: UInt64 {
        allocation.allocationEvents
    }

    public var requestedBytes: UInt64 {
        allocation.requestedBytes
    }

    public var heap: MemoryHeapEvidence {
        allocation.heap
    }

    public var eventsPerOperation: Double {
        allocation.eventsPerOperation
    }

    public var requestedBytesPerOperation: Double {
        allocation.requestedBytesPerOperation
    }

    package init(allocation: MemoryAllocationResult, resident: ProcessResidentMemory) throws {
        try allocation.validate()
        try validateResidentMemory(bytes: resident.bytes, source: resident.source)
        try validateResidentMemorySource(resident.source, backend: allocation.backend)
        self.allocation = allocation
        processPeakResidentBytes = resident.bytes
        residentSource = resident.source
    }

    public init(from decoder: any Decoder) throws {
        let wire = try MemoryAllocationResult.Wire(from: decoder)
        guard let bytes = wire.processPeakResidentBytes, let source = wire.residentSource else {
            throw MemoryBenchmarkError("missing current-process RSS evidence")
        }
        try self.init(
            allocation: MemoryAllocationResult(wire: wire),
            resident: ProcessResidentMemory(bytes: unsigned(bytes), source: source)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var wire = try allocation.wire()
        wire.processPeakResidentBytes = String(processPeakResidentBytes)
        wire.residentSource = residentSource
        try wire.encode(to: encoder)
    }
}

func validateResidentMemory(bytes: UInt64, source: String) throws {
    try memoryRequire(bytes > 0, "invalid peak RSS")
    try memoryRequire(
        source == "proc-self-status.VmHWM-kibibytes-v1" || source == "getrusage.ru_maxrss-bytes-v1",
        "unsupported RSS source"
    )
}

func validateResidentMemorySource(_ source: String, backend: String) throws {
    switch (backend, source) {
    case ("glibc-entry-points-v1", "proc-self-status.VmHWM-kibibytes-v1"),
         ("darwin-malloc-logger-v1", "getrusage.ru_maxrss-bytes-v1"):
        break
    default: throw MemoryBenchmarkError("RSS source does not match the allocator backend")
    }
}

func unsigned(_ text: String) throws -> UInt64 {
    guard let value = UInt64(text), String(value) == text else {
        throw MemoryBenchmarkError("expected canonical decimal UInt64")
    }
    return value
}
