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

public extension BenchmarkResult {
    /// Checks calibration, the effective schedule and every derived statistic.
    /// Bootstrap recomputation costs the same order of work as original analysis.
    /// Floating estimates permit relative error 1e-10 or absolute error 1e-12;
    /// statuses, counts and budgets must match exactly. Inconsistent evidence throws
    /// BenchmarkDocumentError.
    func validate() throws {
        try documentEvidence {
            try requireText(name, "benchmark name")
            var state = CalibrationState(configuration)
            var terminal: CalibrationRecord?
            for observation in calibration.observations {
                try requireDocument(terminal == nil, "calibration continued after termination")
                terminal = try state.record(observation)
            }
            try requireDocument(terminal == calibration, "inconsistent calibration record")

            try requireDocument(
                batchMultipliers == MeasurementEngine.schedule(configuration),
                "inconsistent seeded schedule"
            )
            try requireDocument(samples.count == configuration.samples, "incorrect sample count")
            for (sample, multiplier) in zip(samples, batchMultipliers) {
                let count = try MeasurementEngine.iterationCount(
                    base: calibration.baseIterations,
                    multiplier: multiplier,
                    configuration: configuration
                )
                try requireDocument(sample.iterations == count, "incorrect sample iteration count")
            }

            let expected = try BenchmarkStatistics.analyze(samples, configuration: configuration.statistics)
            try requireDocument(statistics.agrees(with: expected), "statistics disagree with raw observations")
        }
    }
}

/// Returned/persisted evidence for one execution occurrence, including unsupported definitions.
public struct BenchmarkRecord: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let description: String?
    public let outcome: Outcome

    public enum Outcome: Codable, Sendable, Equatable {
        case measured(BenchmarkResult)
        case unsupported(reason: String)
    }

    public init(result: BenchmarkResult) throws {
        try result.validate()
        self.id = result.id
        self.name = result.name
        self.description = result.description
        self.outcome = .measured(result)
    }

    public init(
        id: UUID = UUID(),
        unsupported name: String,
        description: String? = nil,
        reason: String
    ) throws {
        try requireText(name, "benchmark name")
        try requireText(reason, "unsupported reason")
        self.id = id
        self.name = name
        self.description = description
        self.outcome = .unsupported(reason: reason)
    }

    public var result: BenchmarkResult? {
        switch outcome {
        case let .measured(result): result
        default: nil
        }
    }

    func validate() throws {
        try requireText(name, "benchmark name")
        switch outcome {
        case let .measured(result):
            try result.validate()
            try requireDocument(
                id == result.id && name == result.name && description == result.description,
                "occurrence metadata mismatch"
            )
        case let .unsupported(reason):
            try requireText(reason, "unsupported reason")
        }
    }
}

/// Position of one statistical batch in the run's actual measurement order.
public struct BenchmarkExecutionReference: Codable, Sendable, Hashable {
    public let benchmarkID: UUID
    public let sampleIndex: Int

    public init(benchmarkID: UUID, sampleIndex: Int) {
        self.benchmarkID = benchmarkID
        self.sampleIndex = sampleIndex
    }
}

/// Explicit evidence of a complete comparison round, supplied by its collector.
/// Indices refer to raw batches, never to operations expanded from a batch.
public struct BenchmarkComparisonRound: Codable, Sendable, Equatable {
    public let id: UUID
    public let multiplier: Int
    public let executionOrder: [BenchmarkExecutionReference]

    public init(id: UUID = UUID(), multiplier: Int, executionOrder: [BenchmarkExecutionReference]) {
        self.id = id
        self.multiplier = multiplier
        self.executionOrder = executionOrder
    }
}

/// Versioned seeded member-order algorithm. Nil ordering on an imported
/// comparison means only its recorded order is known.
public enum BenchmarkComparisonOrdering: Codable, Sendable, Equatable {
    case shuffledRoundsV1(seed: UInt64)
}

/// Comparison intent and observed rounds. Ordinary organizational groups do not
/// create these records. A document validates eligibility before analysis.
public struct BenchmarkComparisonRecord: Codable, Sendable, Equatable {
    public let id: UUID
    public let name: String
    public let description: String?
    public let baselineID: UUID
    public let contenderIDs: [UUID]
    public let rounds: [BenchmarkComparisonRound]
    public let ordering: BenchmarkComparisonOrdering?

    public init(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        baselineID: UUID,
        contenderIDs: [UUID],
        rounds: [BenchmarkComparisonRound],
        ordering: BenchmarkComparisonOrdering? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.baselineID = baselineID
        self.contenderIDs = contenderIDs
        self.rounds = rounds
        self.ordering = ordering
    }
}

/// Baseline ns/op divided by contender ns/op; values above one favour the
/// contender. The estimate is the median of complete within-round ratios.
public struct BenchmarkComparisonEstimate: Codable, Sendable, Equatable {
    public let comparisonID: UUID
    public let contenderID: UUID
    public let estimate: Estimate

    public enum Estimate: Codable, Sendable, Equatable {
        case available(median: Double, lower: Double, upper: Double, rounds: Int, resamples: Int)
        case unavailable(reason: String)
    }
}

extension BenchmarkResult {
    private struct Payload: Decodable {
        let id: UUID
        let name: String
        let description: String?
        let identity: BenchmarkRunIdentity
        let execution: BenchmarkExecution
        let configuration: BenchmarkConfiguration
        let calibration: CalibrationRecord
        let batchMultipliers: [Int]
        let samples: [BatchObservation]
        let statistics: TimingStatistics
    }

    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        self.init(
            id: p.id,
            name: p.name,
            description: p.description,
            identity: p.identity,
            execution: p.execution,
            configuration: p.configuration,
            calibration: p.calibration,
            batchMultipliers: p.batchMultipliers,
            samples: p.samples,
            statistics: p.statistics
        )
        try validate()
    }
}

/// Analysis can differ in the last few bits across targets/toolchains. Only
/// floating estimates get tolerance; status, counts and budgets remain exact.
func closeEstimate(_ lhs: Double?, _ rhs: Double?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): true
    case let (a?, b?): a.isFinite && b.isFinite && abs(a - b) <= max(1e-12, max(abs(a), abs(b)) * 1e-10)
    default: false
    }
}

extension TimingStatistics {
    func agrees(with other: Self) -> Bool {
        let a = descriptive, b = other.descriptive
        guard a.count == b.count,
              zip(
                  [a.p10, a.p25, a.median, a.p75, a.p90, a.mean, a.standardDeviation],
                  [b.p10, b.p25, b.median, b.p75, b.p90, b.mean, b.standardDeviation]
              ).allSatisfy({ closeEstimate($0, $1) }) else { return false }
        switch (regression, other.regression) {
        case (.available, .available): break
        case let (.unavailable(a, _), .unavailable(b, _)) where a == b: break
        default: return false
        }
        switch (regression.fit, other.regression.fit) {
        case (nil, nil): break
        case let (a?, b?):
            guard zip(
                [a.slopeNanoseconds, a.interceptNanoseconds, a.rSquared, a.residualSumOfSquares],
                [b.slopeNanoseconds, b.interceptNanoseconds, b.rSquared, b.residualSumOfSquares]
            ).allSatisfy({ closeEstimate($0, $1) }) else { return false }
        default: return false
        }
        switch (slopeBootstrap, other.slopeBootstrap) {
        case let (.available(a, b, d), .available(x, y, e)): return d == e && closeEstimate(a, x) && closeEstimate(b, y)
        case let (.unavailable(a, d), .unavailable(b, e)): return a == b && d == e
        default: return false
        }
    }
}

extension BenchmarkComparisonEstimate {
    func agrees(with other: Self) -> Bool {
        guard comparisonID == other.comparisonID, contenderID == other.contenderID else { return false }
        switch (estimate, other.estimate) {
        case let (.available(a, b, c, d, e), .available(x, y, z, u, v)):
            return d == u && e == v && closeEstimate(a, x) && closeEstimate(b, y) && closeEstimate(c, z)
        case let (.unavailable(a), .unavailable(b)): return a == b
        default: return false
        }
    }
}

extension BenchmarkComparisonEstimate {
    /// Members and rounds must already satisfy the collection/document invariants.
    static func analyze(_ comparison: BenchmarkComparisonRecord, records: [UUID: BenchmarkRecord]) -> [Self] {
        let members = [comparison.baselineID] + comparison.contenderIDs
        if members.contains(where: { records[$0]!.result == nil }) {
            return comparison.contenderIDs.map {
                .init(
                    comparisonID: comparison.id,
                    contenderID: $0,
                    estimate: .unavailable(reason: "comparison contains unsupported members")
                )
            }
        }

        let base = records[comparison.baselineID]!.result!
        return comparison.contenderIDs.map { contender in
            let other = records[contender]!.result!
            let ratios = zip(base.samples, other.samples).map {
                $0.nanosecondsPerOperation / $1.nanosecondsPerOperation
            }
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

            return .init(comparisonID: comparison.id, contenderID: contender, estimate: estimate)
        }
    }
}
