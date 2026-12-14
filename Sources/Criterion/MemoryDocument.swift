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

/// A declaration-order selector and metadata, without running setup. Occurrence
/// numbers are one-based across the whole suite, independent of filtering.
public struct MemoryBenchmarkDescriptor: Sendable, Equatable, Codable {
    /// Position within a comparison declaration, without ratio analysis.
    public enum Role: String, Sendable, Codable { case independent, baseline, contender }
    /// One-based declaration-order selector in the whole suite.
    public let occurrence: Int
    /// Qualified selection/display name.
    public let name: String
    /// Optional operation description from the definition.
    public let description: String?
    /// The saved-run comparison key supplied by the definition.
    public let comparisonKey: String?
    /// The work per operation and compatibility settings supplied by the definition.
    public let workload: BenchmarkWorkload?
    /// Declared operation mode, nil only for unsupported definitions.
    public let execution: BenchmarkExecution?
    /// Declared unavailability, nil for executable definitions.
    public let unsupportedReason: String?
    /// Comparison label, nil for independent occurrences.
    public let comparison: String?
    /// One-based comparison declaration index, independent of repeated labels.
    public let comparisonIndex: Int?
    /// Independent, baseline or contender; no comparability judgment is made.
    public let role: Role

    /// Builds a deterministic manifest. Comparison members become independent
    /// workers; names, roles and comparison declaration indices retain grouping.
    package static func manifest(_ suite: BenchmarkSuite) -> [Self] {
        let definitions = suite.definitions
        var roles: [(String?, Int?, Role)] = suite.benchmarks.map { _ in (nil, nil, .independent) }
        for (index, comparison) in suite.comparisons.enumerated() {
            roles += [(comparison.name, index + 1, .baseline)]
            roles += comparison.contenders.map { _ in (comparison.name, index + 1, .contender) }
        }

        return definitions.enumerated().map { index, benchmark in
            Self(
                occurrence: index + 1,
                name: benchmark.name,
                description: benchmark.description,
                comparisonKey: benchmark.comparisonKey,
                workload: benchmark.workload,
                execution: benchmark.execution,
                unsupportedReason: benchmark.unsupportedReason,
                comparison: roles[index].0,
                comparisonIndex: roles[index].1,
                role: roles[index].2
            )
        }
    }

    package func validate() throws {
        try memoryRequire((1 ... 9_007_199_254_740_991).contains(occurrence), "invalid occurrence selector")
        try memoryRequire(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "blank descriptor name")
        if let issue = comparisonMetadataIssue(key: comparisonKey, workload: workload) {
            throw MemoryBenchmarkError(issue)
        }
        if let reason = unsupportedReason {
            try memoryRequire(
                execution == nil && !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "invalid unsupported descriptor"
            )
        } else {
            try memoryRequire(execution != nil, "missing descriptor execution mode")
        }
        if role == .independent {
            try memoryRequire(comparison == nil && comparisonIndex == nil, "independent occurrence has comparison")
        } else {
            try memoryRequire(
                comparison?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    && (1 ... 9_007_199_254_740_991).contains(comparisonIndex ?? 0),
                "missing comparison grouping"
            )
        }
    }
}

/// The process without allocator instrumentation that supplied a record's peak RSS.
public struct MemoryResidentWorker: Sendable, Equatable, Codable {
    /// Native OS process identifier.
    public let processIdentifier: Int
    /// Provenance of the separate RSS worker.
    public let provenance: BenchmarkProvenance
    /// Whole-process RSS high-water mark in bytes, read before teardown.
    public let processPeakResidentBytes: UInt64
    /// Platform source and conversion used for RSS.
    public let residentSource: String
    /// The workload’s RSS window, or nil if the file did not record window availability.
    public let window: MemoryResidentWindowEvidence?

    package init(
        processIdentifier: Int,
        provenance: BenchmarkProvenance,
        processPeakResidentBytes: UInt64,
        residentSource: String,
        window: MemoryResidentWindowEvidence? = nil
    ) throws {
        try memoryRequire((1 ... 9_007_199_254_740_991).contains(processIdentifier), "invalid RSS worker process identifier")
        try validateResidentMemory(bytes: processPeakResidentBytes, source: residentSource)
        try window?.validate(processPeak: processPeakResidentBytes, source: residentSource)
        self.processIdentifier = processIdentifier
        self.provenance = provenance
        self.processPeakResidentBytes = processPeakResidentBytes
        self.residentSource = residentSource
        self.window = window
    }

    private struct Wire: Codable {
        let processIdentifier: Int
        let provenance: BenchmarkProvenance
        let processPeakResidentBytes: String
        let residentSource: String
        let window: MemoryResidentWindowEvidence?
    }

    public init(from decoder: any Decoder) throws {
        let wire = try Wire(from: decoder)
        try self.init(
            processIdentifier: wire.processIdentifier,
            provenance: wire.provenance,
            processPeakResidentBytes: unsigned(wire.processPeakResidentBytes),
            residentSource: wire.residentSource,
            window: wire.window
        )
    }

    public func encode(to encoder: any Encoder) throws {
        try Wire(
            processIdentifier: processIdentifier,
            provenance: provenance,
            processPeakResidentBytes: String(processPeakResidentBytes),
            residentSource: residentSource,
            window: window
        ).encode(to: encoder)
    }
}

/// One pair of completed worker measurements, or a declared unsupported occurrence.
public struct MemoryBenchmarkRecord: Sendable, Equatable, Codable {
    /// The selected occurrence represented by this record.
    public let descriptor: MemoryBenchmarkDescriptor
    /// Nil only for a declared unsupported definition.
    public let result: MemoryAllocationResult?
    /// Allocation worker provenance, with the same identity as its result.
    public let provenance: BenchmarkProvenance?
    /// Peak resident memory and its worker’s provenance. Nil for unsupported definitions.
    public let residentWorker: MemoryResidentWorker?

    /// Associates a selected occurrence with completed evidence. Unsupported
    /// definitions have no measured evidence.
    package init(
        descriptor: MemoryBenchmarkDescriptor,
        result: MemoryAllocationResult?,
        provenance: BenchmarkProvenance?,
        residentWorker: MemoryResidentWorker?
    ) throws {
        self.descriptor = descriptor
        self.result = result
        self.provenance = provenance
        self.residentWorker = residentWorker
        try validate()
    }

    private struct Payload: Decodable {
        let descriptor: MemoryBenchmarkDescriptor
        let result: MemoryAllocationResult?
        let provenance: BenchmarkProvenance?
        let residentWorker: MemoryResidentWorker?
    }

    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try self.init(
            descriptor: p.descriptor,
            result: p.result,
            provenance: p.provenance,
            residentWorker: p.residentWorker
        )
    }

    package func validate() throws {
        try descriptor.validate()
        if descriptor.unsupportedReason != nil {
            try memoryRequire(
                result == nil && provenance == nil && residentWorker == nil,
                "unsupported occurrence contains measured evidence"
            )
        } else {
            guard let result, let provenance, let residentWorker else {
                throw MemoryBenchmarkError("missing worker result/provenance")
            }
            try result.validate()
            try validateResidentMemorySource(residentWorker.residentSource, backend: result.backend)
            try memoryRequire(
                result.name == descriptor.name
                    && result.description == descriptor.description
                    && result.execution == descriptor.execution,
                "worker result does not match occurrence"
            )
            try memoryRequire(result.identity == provenance.identity, "worker provenance identity mismatch")
        }
    }
}

/// An aborted worker or orchestration failure. Completed earlier records remain
/// valid evidence; the failed worker contributes no measurement.
public struct MemoryRunFailure: Sendable, Equatable, Codable {
    /// One-based declaration-order selector in the whole suite.
    public let occurrence: Int
    /// Worker diagnostic or a crash/protocol/cancellation diagnostic.
    public let message: String

    /// Describes a failure; the enclosing document validates the selector/message.
    package init(occurrence: Int, message: String) {
        self.occurrence = occurrence
        self.message = message
    }
}

/// Versioned memory-only evidence. Complete means all selected occurrences
/// completed or were declared unsupported. Incomplete documents retain a completed
/// prefix and the failed occurrence, never a partial worker measurement.
public struct MemoryDocument: Sendable, Equatable, Codable {
    package static let documentKind = "criterion-memory"

    /// Whether all selected occurrences completed or a worker aborted the run.
    public enum Status: String, Sendable, Codable { case complete, incomplete }
    /// Memory schema version, currently 1; separate from timing schema versions.
    public let schemaVersion: Int
    /// The `criterion-memory` document discriminator.
    public let kind: String
    /// Fixed-count allocation and RSS collection in separate workers.
    public let method: String
    /// Complete or explicitly incomplete evidence.
    public let status: Status
    /// Counts shared by every measured worker.
    public let configuration: MemoryConfiguration
    /// Selected occurrences in declaration order, including unattempted entries.
    public let selected: [MemoryBenchmarkDescriptor]
    /// A completed prefix of selection; no partial worker result is stored.
    public let records: [MemoryBenchmarkRecord]
    /// The next selected occurrence that failed, nil only for complete evidence.
    public let failure: MemoryRunFailure?
    /// Parent command provenance; individual measurements carry worker provenance.
    public let provenance: BenchmarkProvenance

    /// Validates selection order, completed prefix, worker identities/configuration
    /// and completion status. Throws MemoryBenchmarkError for inconsistent evidence.
    package init(
        configuration: MemoryConfiguration,
        selected: [MemoryBenchmarkDescriptor],
        records: [MemoryBenchmarkRecord],
        failure: MemoryRunFailure? = nil,
        provenance: BenchmarkProvenance
    ) throws {
        schemaVersion = 1
        kind = Self.documentKind
        method = "fixedCount-allProcessThreads-observeRelease-splitRSS-v1"
        status = failure == nil ? .complete : .incomplete
        self.configuration = configuration
        self.selected = selected
        self.records = records
        self.failure = failure
        self.provenance = provenance

        try validate()
    }

    private struct Payload: Decodable {
        let schemaVersion: Int
        let kind: String
        let method: String
        let status: Status
        let configuration: MemoryConfiguration
        let selected: [MemoryBenchmarkDescriptor]
        let records: [MemoryBenchmarkRecord]
        let failure: MemoryRunFailure?
        let provenance: BenchmarkProvenance
    }

    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try memoryRequire(
            p.schemaVersion == 1
                && p.kind == Self.documentKind
                && p.method == "fixedCount-allProcessThreads-observeRelease-splitRSS-v1",
            "unsupported memory schema or collection method"
        )

        try self.init(
            configuration: p.configuration,
            selected: p.selected,
            records: p.records,
            failure: p.failure,
            provenance: p.provenance
        )
        try memoryRequire(p.status == status, "inconsistent document completion status")
    }

    /// Encodes sorted, readable JSON. Full-width byte/event counts and signed heap
    /// deltas use canonical decimal strings; bounded operation counts are numbers.
    public func json() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// Decodes and validates supported schema/method, metric encoding and evidence.
    ///
    /// - Throws: `DecodingError` for malformed JSON or fields,
    ///   ``MemoryBenchmarkError`` for unsupported or inconsistent memory evidence,
    ///   or ``BenchmarkDocumentError`` for invalid provenance.
    public static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }

    /// Reads and validates a standalone memory document from a file URL.
    ///
    /// - Throws: A file-reading error, or one of the errors from ``decode(_:)``.
    public static func read(from url: URL) throws -> Self {
        try decode(Data(contentsOf: url))
    }

    /// Checks whether a destination can be used without opening or reserving it.
    ///
    /// Pass `overwrite: true` to accept an existing regular file. Symlinks and
    /// other file types are rejected.
    /// - Throws: ``BenchmarkPublicationError`` if the destination cannot be used.
    public static func preflightWrite(to url: URL, overwrite: Bool = false) throws {
        try BenchmarkFilePublication.preflight(to: url, overwrite: overwrite)
    }

    /// Publishes evidence atomically; `overwrite` permits replacing regular files.
    /// Symlinks and other file types are rejected. Incomplete evidence cannot
    /// replace a destination: write it to a new file with the default policy.
    /// The directory entry can change between the check and atomic replacement.
    /// Publication never follows a symlink target.
    /// - Throws: ``BenchmarkPublicationError`` on failure. The write preserves
    ///   the existing destination if it fails.
    public func write(to url: URL, overwrite: Bool = false) throws {
        do {
            try memoryRequire(
                !overwrite || status != .incomplete,
                "incomplete memory evidence requires a new destination"
            )
            try BenchmarkFilePublication.write(json(), to: url, overwrite: overwrite)
        } catch {
            throw BenchmarkPublicationError(destination: url, underlying: error)
        }
    }

    private func validate() throws {
        try memoryRequire(!selected.isEmpty && records.count <= selected.count, "invalid memory selection/record count")
        var last = 0
        for descriptor in selected {
            try descriptor.validate()
            try memoryRequire(descriptor.occurrence > last, "unordered or duplicate occurrence")
            last = descriptor.occurrence
        }

        var runs: Set<UUID> = [provenance.identity.runID]
        var processes: Set<UUID> = [provenance.identity.processID]
        for (index, record) in records.enumerated() {
            try record.validate()
            try memoryRequire(record.descriptor == selected[index], "records are not a completed selection prefix")
            if let result = record.result, let residentWorker = record.residentWorker {
                try memoryRequire(
                    result.configuration == configuration,
                    "inconsistent worker configuration"
                )
                for identity in [result.identity, residentWorker.provenance.identity] {
                    try memoryRequire(runs.insert(identity.runID).inserted, "duplicate worker run")
                    try memoryRequire(
                        processes.insert(identity.processID).inserted,
                        "worker evidence must come from a fresh process distinct from the parent and other workers"
                    )
                }
            }
        }

        if let failure {
            try memoryRequire(
                status == .incomplete
                    && records.count < selected.count
                    && failure.occurrence == selected[records.count].occurrence
                    && !failure.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "invalid failed occurrence"
            )
        } else {
            try memoryRequire(
                status == .complete && records.count == selected.count,
                "incomplete evidence marked complete"
            )
        }
    }
}
