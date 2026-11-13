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
/// Schema 3 uses named enum tags and decimal strings for UInt64 evidence; older
/// schemas are rejected without migration. See <doc:PersistingResults>.
public struct BenchmarkDocument: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 3
    public let schemaVersion: Int
    public let method: BenchmarkMethod
    public let provenance: BenchmarkProvenance
    public let benchmarks: [BenchmarkRecord]
    public let executionOrder: [BenchmarkExecutionReference]
    public let comparisons: [BenchmarkComparisonRecord]
    public let comparisonEstimates: [BenchmarkComparisonEstimate]

    /// Supply the actual measurement timeline. Comparisons require explicit,
    /// contiguous rounds within that timeline and consistent occurrence/configuration evidence.
    public init(
        provenance: BenchmarkProvenance,
        benchmarks: [BenchmarkRecord],
        executionOrder: [BenchmarkExecutionReference],
        comparisons: [BenchmarkComparisonRecord] = []
    ) throws {
        self.schemaVersion = Self.currentSchemaVersion
        self.method = .init()
        self.provenance = provenance
        self.benchmarks = benchmarks
        self.executionOrder = executionOrder
        self.comparisons = comparisons
        self.comparisonEstimates = try Self.validate(
            provenance: provenance,
            benchmarks: benchmarks,
            order: executionOrder,
            comparisons: comparisons
        )
    }

    /// Convenience for the sequential suite runner. This records sequential
    /// batches only; it never infers comparison rounds from matching indices.
    public static func sequential(
        provenance: BenchmarkProvenance,
        benchmarks: [BenchmarkRecord]
    ) throws -> Self {
        try Self(provenance: provenance, benchmarks: benchmarks, executionOrder: benchmarks.flatMap { record in
            (record.result?.samples.indices ?? 0 ..< 0).map { .init(benchmarkID: record.id, sampleIndex: $0) }
        })
    }

    private enum CodingKeys: CodingKey {
        case schemaVersion, method, provenance, benchmarks, executionOrder, comparisons, comparisonEstimates
    }

    public init(from decoder: any Decoder) throws {
        let p = try decoder.container(keyedBy: CodingKeys.self)
        let version = try p.decode(Int.self, forKey: .schemaVersion)
        guard version == Self.currentSchemaVersion else { throw BenchmarkDocumentError.unsupportedVersion(version) }
        _ = try p.decode(BenchmarkMethod.self, forKey: .method)
        let provenance = try p.decode(BenchmarkProvenance.self, forKey: .provenance)
        let benchmarks = try p.decode([BenchmarkRecord].self, forKey: .benchmarks)
        let order = try p.decode([BenchmarkExecutionReference].self, forKey: .executionOrder)
        let comparisons = try p.decode([BenchmarkComparisonRecord].self, forKey: .comparisons)
        let estimates = try p.decode([BenchmarkComparisonEstimate].self, forKey: .comparisonEstimates)

        try self.init(provenance: provenance, benchmarks: benchmarks, executionOrder: order, comparisons: comparisons)
        try requireDocument(
            comparisonEstimates.count == estimates.count
                && zip(comparisonEstimates, estimates).allSatisfy { $0.agrees(with: $1) },
            "comparison estimates disagree with raw rounds"
        )
    }

    /// Encodes validated evidence using sorted, readable JSON keys.
    public func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    /// Reads current-version JSON. Unknown versions and incompatible evidence
    /// throw; no migration or independent-run pairing is performed.
    public static func read(from url: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    /// Publishes a complete file without replacing an existing destination.
    /// A temporary sibling and atomic hard-link creation prevent partial output
    /// and the check-then-write race. The destination must support hard links.
    /// Throws BenchmarkPublicationError identifying the requested destination.
    public func write(to url: URL) throws {
        do {
            try Self.publish(json(), to: url)
        } catch {
            throw BenchmarkPublicationError(destination: url, underlying: error)
        }
    }

    private static func validate(
        provenance: BenchmarkProvenance,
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
                try requireDocument(result.identity == provenance.identity, "run/process identity mismatch")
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
                estimates += comparison.contenderIDs.map {
                    .init(
                        comparisonID: comparison.id,
                        contenderID: $0,
                        estimate: .unavailable(reason: "comparison contains unsupported members")
                    )
                }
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
            for contender in comparison.contenderIDs {
                let other = records[contender]!.result!
                let ratios = zip(base.samples, other.samples).map { $0.nanosecondsPerOperation / $1.nanosecondsPerOperation }
                let estimate: BenchmarkComparisonEstimate.Estimate
                if ratios.contains(where: { !$0.isFinite || $0 <= 0 }) {
                    estimate = .unavailable(reason: "zero elapsed batch in matched rounds")
                } else {
                    let config = base.configuration.statistics
                    var random = BenchmarkRandom(seed: config.seed)
                    var bootstrap: [Double] = []
                    bootstrap.reserveCapacity(config.resamples)
                    for _ in 0 ..< config.resamples {
                        let draw = ratios.indices.map { _ in ratios[random.index(upperBound: ratios.count)] }.sorted()
                        bootstrap.append(BenchmarkStatistics.percentile(draw, 0.5))
                    }
                    bootstrap.sort()
                    estimate = .available(
                        median: BenchmarkStatistics.percentile(ratios.sorted(), 0.5),
                        lower: BenchmarkStatistics.percentile(bootstrap, 0.025),
                        upper: BenchmarkStatistics.percentile(bootstrap, 0.975),
                        rounds: ratios.count,
                        resamples: config.resamples
                    )
                }
                estimates.append(.init(comparisonID: comparison.id, contenderID: contender, estimate: estimate))
            }
        }

        return estimates
    }
}
