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

/// A complete successful run. Failed suites throw rather than publish partial
/// documents. Initializers and decoding validate evidence and recompute analysis.
/// Schema 1 records the process policy, uses named enum tags and represents
/// UInt64 evidence as decimal strings. See <doc:PersistingResults>.
public struct BenchmarkDocument: Codable, Sendable, Equatable {
    /// How the command or library assigned collection units to processes.
    public enum ProcessPolicy: String, Codable, Sendable {
        /// All measurements were collected in the document's process.
        case inProcess
        /// Each independent measurement or matched comparison used a distinct process.
        case freshWorkers
    }

    /// The only schema version accepted by this reader.
    public static let currentSchemaVersion = 1
    /// The version of the persisted document format.
    public let schemaVersion: Int
    /// The identifiers specifying how evidence was collected and analyzed.
    public let method: BenchmarkMethod
    /// The run identity and caller-supplied build and environment evidence.
    public let provenance: BenchmarkProvenance
    /// The allocation of collection units to processes.
    public let processPolicy: ProcessPolicy
    /// Measured and unsupported records in declaration order, then by repetition within each unit.
    public let benchmarks: [BenchmarkRecord]
    /// The actual sequence of measured batch references.
    public let executionOrder: [BenchmarkExecutionReference]
    /// Conditions sampled in measured processes, in their actual launch order.
    package let timingEnvironment: [TimingEnvironment]?
    /// The comparison membership and recorded matched rounds.
    public let comparisons: [BenchmarkComparisonRecord]
    /// The validated ratios derived from recorded comparison rounds.
    public private(set) var comparisonEstimates: [BenchmarkComparisonEstimate]
    /// Repetition membership in declaration order, or nil for a single pass.
    public let repeatedUnits: [BenchmarkRepeatedUnit]?
    /// Between-process estimates and diagnostic flags, present with repeated units.
    public private(set) var workerSummaries: [BenchmarkWorkerSummary]?

    /// Number of collection passes over the selected timing units.
    public var workerRepetitions: Int {
        repeatedUnits?.first?.repetitions.count ?? 1
    }

    /// Validates complete run evidence and derives comparison estimates.
    ///
    /// - Parameters:
    ///   - provenance: Source, build and environment evidence for this run.
    ///   - processPolicy: The process boundary used to collect each unit.
    ///   - benchmarks: Nonempty measured and unsupported records with unique IDs.
    ///   - executionOrder: Every measured batch exactly once, in actual execution order.
    ///   - comparisons: Explicit member IDs and complete contiguous matched rounds.
    ///   - repeatedUnits: Membership of each repetition when using multiple passes.
    ///   - timingEnvironment: Observations in the measured processes' launch order, if recorded.
    ///   - storedWorkerSummaries: Saved summaries to validate against the repeated units during decoding.
    /// - Throws: ``BenchmarkDocumentError`` if evidence or provenance is inconsistent.
    ///   Validation recomputes statistical analysis, including bootstrap resampling.
    package init(
        provenance: BenchmarkProvenance,
        processPolicy: ProcessPolicy = .inProcess,
        benchmarks: [BenchmarkRecord],
        executionOrder: [BenchmarkExecutionReference],
        comparisons: [BenchmarkComparisonRecord] = [],
        repeatedUnits: [BenchmarkRepeatedUnit]? = nil,
        timingEnvironment: [TimingEnvironment]? = nil,
        storedWorkerSummaries: [BenchmarkWorkerSummary]? = nil
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.method = .init()
        self.provenance = provenance
        self.processPolicy = processPolicy
        self.benchmarks = benchmarks
        self.executionOrder = executionOrder
        self.comparisons = comparisons
        self.repeatedUnits = repeatedUnits
        self.timingEnvironment = timingEnvironment
        self.comparisonEstimates = try Self.validate(
            provenance: provenance,
            processPolicy: processPolicy,
            benchmarks: benchmarks,
            order: executionOrder,
            comparisons: comparisons
        )
        if let timingEnvironment {
            let identitiesByBenchmark = Dictionary(uniqueKeysWithValues: benchmarks.compactMap { record in
                record.result.map { (record.id, $0.identity) }
            })
            var seen = Set<BenchmarkRunIdentity>()
            let actualOrder = executionOrder.compactMap { reference -> BenchmarkRunIdentity? in
                guard let identity = identitiesByBenchmark[reference.benchmarkID], seen.insert(identity).inserted
                else { return nil }
                return identity
            }
            try requireDocument(
                timingEnvironment.map(\.identity) == actualOrder,
                "environment observations must follow the measured process order"
            )
            for observation in timingEnvironment {
                try observation.validate()
            }
        }
        if let repeatedUnits {
            try validateRepetitions(repeatedUnits)
            workerSummaries = try Self.summarizeWorkers(
                repeatedUnits,
                benchmarks: benchmarks,
                comparisons: comparisons,
                estimates: comparisonEstimates,
                stored: storedWorkerSummaries
            )
        }
    }

    /// Builds a document for independently collected sequential benchmarks.
    ///
    /// No comparison rounds are inferred from equal sample indices.
    ///
    /// - Parameters:
    ///   - provenance: Source, build and environment evidence for this run.
    ///   - benchmarks: Records in collection order, each with sequential samples.
    /// - Returns: A validated document with a sequential measurement timeline.
    /// - Throws: ``BenchmarkDocumentError`` for inconsistent evidence.
    public static func sequential(
        provenance: BenchmarkProvenance,
        benchmarks: [BenchmarkRecord]
    ) throws -> Self {
        try Self(provenance: provenance, benchmarks: benchmarks, executionOrder: benchmarks.flatMap { record in
            (record.result?.samples.indices ?? 0 ..< 0).map { .init(benchmarkID: record.id, sampleIndex: $0) }
        })
    }

    private enum CodingKeys: CodingKey {
        case schemaVersion
        case method
        case provenance
        case processPolicy
        case benchmarks
        case executionOrder
        case comparisons
        case comparisonEstimates
        case repeatedUnits
        case workerSummaries
        case timingEnvironment
    }

    /// Decodes the stored representation and checks its required fields.
    public init(from decoder: any Decoder) throws {
        let p = try decoder.container(keyedBy: CodingKeys.self)
        let version = try p.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentSchemaVersion else { throw BenchmarkDocumentError.unsupportedVersion(version) }
        _ = try p.decode(BenchmarkMethod.self, forKey: .method)
        let provenance = try p.decode(BenchmarkProvenance.self, forKey: .provenance)
        let policy = try p.decode(ProcessPolicy.self, forKey: .processPolicy)
        let benchmarks = try p.decode([BenchmarkRecord].self, forKey: .benchmarks)
        let order = try p.decode([BenchmarkExecutionReference].self, forKey: .executionOrder)
        let comparisons = try p.decode([BenchmarkComparisonRecord].self, forKey: .comparisons)
        let estimates = try p.decode([BenchmarkComparisonEstimate].self, forKey: .comparisonEstimates)
        let repeatedUnits = try p.decodeIfPresent([BenchmarkRepeatedUnit].self, forKey: .repeatedUnits)
        let summaries = try p.decodeIfPresent([BenchmarkWorkerSummary].self, forKey: .workerSummaries)
        try requireDocument(
            (repeatedUnits == nil) == (summaries == nil),
            "worker summaries must accompany repeated units"
        )

        try self.init(
            provenance: provenance,
            processPolicy: policy,
            benchmarks: benchmarks,
            executionOrder: order,
            comparisons: comparisons,
            repeatedUnits: repeatedUnits,
            timingEnvironment: p.decodeIfPresent([TimingEnvironment].self, forKey: .timingEnvironment),
            storedWorkerSummaries: summaries
        )
        try requireDocument(
            comparisonEstimates.count == estimates.count
                && zip(estimates, comparisonEstimates).allSatisfy { $0.agrees(with: $1) },
            "comparison estimates disagree with raw rounds"
        )
        comparisonEstimates = zip(comparisonEstimates, estimates).map { derived, stored in
            .init(
                comparisonID: derived.comparisonID,
                contenderID: derived.contenderID,
                estimate: derived.estimate,
                diagnostics: stored.diagnostics
            )
        }
    }

    /// Encodes the document as readable JSON with sorted keys.
    ///
    /// - Returns: UTF-8 JSON data in the current schema.
    /// - Throws: An encoding error if the document cannot be represented as JSON.
    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Reads and validates a current-version JSON document.
    ///
    /// - Parameter url: The file to read.
    /// - Returns: The validated document with recomputed comparison estimates
    ///   and worker statistics. Validated stored diagnostics and unusual-pass
    ///   flags are retained.
    /// - Throws: A file-reading error, `DecodingError` for malformed JSON or fields,
    ///   or ``BenchmarkDocumentError`` for unsupported or inconsistent evidence.
    ///   Older schemas are rejected without migration.
    public static func read(from url: URL) throws -> Self {
        try decode(Data(contentsOf: url))
    }

    /// Decodes standalone timing JSON with the same validation as ``read(from:)``.
    ///
    /// - Throws: `DecodingError` for malformed JSON or fields, or
    ///   ``BenchmarkDocumentError`` for unsupported or inconsistent evidence.
    public static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }

    /// Publishes the document, optionally replacing an existing regular file.
    ///
    /// The final file becomes visible atomically. The parent directory must exist
    /// and new-only publication requires hard links. See <doc:PersistingResults>.
    ///
    /// - Parameters:
    ///   - url: The destination file.
    ///   - overwrite: Atomically replace an existing regular file. Defaults to false.
    ///     Symlinks and other file types are rejected. A concurrent change after
    ///     validation may be replaced, but symlink targets are never followed.
    /// - Throws: ``BenchmarkPublicationError`` with the destination and original error.
    ///   Failure leaves an existing destination intact.
    public func write(to url: URL, overwrite: Bool = false) throws {
        do {
            try Self.publish(json(), to: url, overwrite: overwrite)
        } catch {
            throw BenchmarkPublicationError(destination: url, underlying: error)
        }
    }

    private static func validate(
        provenance: BenchmarkProvenance,
        processPolicy: ProcessPolicy,
        benchmarks: [BenchmarkRecord],
        order: [BenchmarkExecutionReference],
        comparisons: [BenchmarkComparisonRecord]
    ) throws -> [BenchmarkComparisonEstimate] {
        try requireDocument(!benchmarks.isEmpty, "empty run")
        try requireDocument(Set(benchmarks.map(\.id)).count == benchmarks.count, "duplicate occurrence IDs")
        let records = Dictionary(uniqueKeysWithValues: benchmarks.map { ($0.id, $0) })
        var expected = Set<BenchmarkExecutionReference>()
        for record in benchmarks {
            try record.validate()
            if let result = record.result {
                if processPolicy == .inProcess {
                    try requireDocument(result.identity == provenance.identity, "run/process identity mismatch")
                }
                for index in result.samples.indices {
                    expected.insert(.init(benchmarkID: record.id, sampleIndex: index))
                }
            }
        }

        try requireDocument(
            Set(order) == expected && order.count == expected.count,
            "timeline must contain every raw sample exactly once"
        )
        var next: [UUID: Int] = [:]
        for reference in order {
            try requireDocument(
                reference.sampleIndex == next[reference.benchmarkID, default: 0],
                "case samples out of order"
            )
            next[reference.benchmarkID, default: 0] += 1
        }

        try requireDocument(Set(comparisons.map(\.id)).count == comparisons.count, "duplicate comparison identity")
        var roundIDs = Set<UUID>()
        var assigned = Set<UUID>()
        var estimates: [BenchmarkComparisonEstimate] = []
        let positions = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        for comparison in comparisons {
            try requireText(comparison.name, "comparison name")
            let members = [comparison.baselineID] + comparison.contenderIDs
            try requireDocument(
                !comparison.contenderIDs.isEmpty && Set(members).count == members.count,
                "comparison requires distinct members"
            )
            for member in members {
                try requireDocument(records[member] != nil, "unknown comparison occurrence")
                try requireDocument(assigned.insert(member).inserted, "occurrence shared across comparisons")
            }
            if members.contains(where: { records[$0]!.result == nil }) {
                try requireDocument(comparison.rounds.isEmpty, "unsupported comparison must not claim rounds")
                estimates += BenchmarkComparisonEstimate.analyze(comparison, records: records)
                continue
            }

            let base = records[comparison.baselineID]!.result!
            for member in members {
                try requireDocument(
                    records[member]!.result!.configuration == base.configuration,
                    "comparison configurations differ"
                )
            }
            try requireDocument(comparison.rounds.count == base.samples.count, "rounds must cover all samples")
            var orderRandom: BenchmarkRandom?
            if case let .shuffledRoundsV1(seed)? = comparison.ordering {
                orderRandom = BenchmarkRandom(seed: seed)
            }
            var previous = -1
            for (index, round) in comparison.rounds.enumerated() {
                try requireDocument(roundIDs.insert(round.id).inserted, "duplicate round identity")
                let references = members.map { BenchmarkExecutionReference(benchmarkID: $0, sampleIndex: index) }
                if var random = orderRandom {
                    var shuffled = references
                    random.shuffle(&shuffled)
                    try requireDocument(round.executionOrder == shuffled, "round order disagrees with seeded shuffle")
                    orderRandom = random
                }
                try requireDocument(
                    Set(round.executionOrder) == Set(references) && round.executionOrder.count == members.count,
                    "round must contain each member exactly once at its sample index"
                )
                try requireDocument(round.multiplier == base.batchMultipliers[index], "incorrect round multiplier")
                let offsets = round.executionOrder.compactMap { positions[$0] }
                try requireDocument(
                    offsets.count == members.count && offsets[0] > previous,
                    "rounds not in execution order"
                )
                for offset in offsets.indices.dropFirst() {
                    try requireDocument(offsets[offset] == offsets[offset - 1] + 1, "round is not contiguous")
                }
                previous = offsets.last!
            }
            estimates += BenchmarkComparisonEstimate.analyze(comparison, records: records)
        }

        if processPolicy == .freshWorkers {
            try validateWorkerIdentities(
                parent: provenance.identity,
                benchmarks: benchmarks,
                order: order,
                comparisons: comparisons
            )
        }
        return estimates
    }

    private static func validateWorkerIdentities(
        parent: BenchmarkRunIdentity,
        benchmarks: [BenchmarkRecord],
        order: [BenchmarkExecutionReference],
        comparisons: [BenchmarkComparisonRecord]
    ) throws {
        var groups: [UUID: UUID] = [:]
        for comparison in comparisons where !comparison.rounds.isEmpty {
            for contender in comparison.contenderIDs {
                groups[contender] = comparison.baselineID
            }
        }
        var workers: [UUID: BenchmarkRunIdentity] = [:]
        var processes: Set<UUID> = [parent.processID]
        var runs: Set<UUID> = [parent.runID]
        for benchmark in benchmarks {
            guard let result = benchmark.result else { continue }
            let unit = groups[benchmark.id] ?? benchmark.id
            if let worker = workers[unit] {
                try requireDocument(result.identity == worker, "comparison members must share a worker identity")
            } else {
                try requireDocument(
                    processes.insert(result.identity.processID).inserted && runs.insert(result.identity.runID).inserted,
                    "each independent measurement or matched comparison requires a fresh worker identity"
                )
                workers[unit] = result.identity
            }
        }

        var active: UUID?
        var started = Set<UUID>()
        for reference in order {
            let unit = groups[reference.benchmarkID] ?? reference.benchmarkID
            if unit != active {
                try requireDocument(started.insert(unit).inserted, "worker batches must be contiguous in the timeline")
                active = unit
            }
        }
    }
}
