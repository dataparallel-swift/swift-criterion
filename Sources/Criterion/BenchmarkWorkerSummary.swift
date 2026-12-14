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

/// Timing estimates across fresh processes.
///
/// Benchmark estimates are in nanoseconds per operation. For a matched
/// comparison the estimates are ratios, with values above one favoring the
/// contender.
public struct BenchmarkWorkerSummary: Codable, Sendable, Equatable {
    private static let unusualFactor = 1.25

    /// First-pass ID of the measured benchmark or matched contender.
    public let benchmarkID: UUID
    /// First-pass comparison ID for a matched ratio.
    public let comparisonID: UUID?
    /// Number of workers assigned to this benchmark or comparison.
    public let workerCount: Int
    /// Median of worker estimates, available when every worker produced an estimate.
    public let median: Double?
    /// Range of available worker estimates.
    public let range: ClosedRange<Double>?
    /// Approximate 95% interval obtained by resampling workers.
    /// At least ten workers must each have an estimate.
    public let interval: ClosedRange<Double>?
    /// One-based passes whose worker estimates were unavailable.
    public let unavailablePasses: [Int]
    /// One-based passes at least a factor of 1.25 from the median of the other
    /// workers. Requires at least five available estimates.
    public let unusualPasses: [Int]

    fileprivate init(
        benchmarkID: UUID,
        comparisonID: UUID?,
        observations: [Double?],
        stored: Self?
    ) throws {
        self.benchmarkID = benchmarkID
        self.comparisonID = comparisonID
        self.workerCount = observations.count
        let ranked = Self.rankedEstimates(observations)
        let ordered = ranked.map(\.value)
        self.range = ordered.first.map { $0 ... ordered.last! }
        self.unavailablePasses = observations.indices.filter { observations[$0] == nil }.map { $0 + 1 }
        self.median = unavailablePasses.isEmpty ? BenchmarkStatistics.percentile(ordered, 0.5) : nil
        self.interval = unavailablePasses.isEmpty ? BenchmarkStatistics.workerMedianInterval(ordered) : nil

        let ratios = Self.peerRatios(ranked)
        let replayedFlags = ratios.compactMap { pass, ratio in
            ratio >= Self.unusualFactor ? pass : nil
        }.sorted()
        self.unusualPasses = stored?.unusualPasses ?? replayedFlags
        guard let stored else { return }

        let mismatch = "worker summaries disagree with timing evidence"
        try requireDocument(
            benchmarkID == stored.benchmarkID && comparisonID == stored.comparisonID && workerCount == stored.workerCount
                && closeEstimate(median, stored.median)
                && closeEstimate(range?.lowerBound, stored.range?.lowerBound)
                && closeEstimate(range?.upperBound, stored.range?.upperBound)
                && closeEstimate(interval?.lowerBound, stored.interval?.lowerBound)
                && closeEstimate(interval?.upperBound, stored.interval?.upperBound)
                && unavailablePasses == stored.unavailablePasses,
            mismatch
        )
        guard unusualPasses != replayedFlags else { return }

        let savedFlags = Set(unusualPasses)
        let borderline = ratios.compactMap { pass, ratio in
            closeEstimate(ratio, Self.unusualFactor) ? pass : nil
        }
        // Only passes with an available peer ratio can justify a changed flag.
        try requireDocument(
            savedFlags.sorted() == unusualPasses
                && savedFlags.symmetricDifference(replayedFlags).isSubset(of: borderline),
            mismatch
        )
    }

    private static func rankedEstimates(_ observations: [Double?]) -> [(index: Int, value: Double)] {
        observations.enumerated().compactMap { index, value in value.map { (index, $0) } }
            .sorted { $0.value < $1.value }
    }

    private static func peerRatios(_ ranked: [(index: Int, value: Double)]) -> [(pass: Int, ratio: Double)] {
        guard ranked.count >= 5 else { return [] }
        // The indices of the middle elements after omitting this worker.
        let lower = (ranked.count - 2) / 2
        let upper = (ranked.count - 1) / 2
        return ranked.enumerated().map { rank, observation in
            let a = ranked[lower + (rank <= lower ? 1 : 0)].value
            let b = ranked[upper + (rank <= upper ? 1 : 0)].value
            let peerMedian = a + (b - a) * 0.5
            let (index, value) = observation
            return (index + 1, max(value / peerMedian, peerMedian / value))
        }
    }
}

package extension BenchmarkStatistics {
    static let minimumWorkerIntervalCount = 10

    internal static func workerMedianInterval(_ values: [Double]) -> ClosedRange<Double>? {
        guard values.count >= minimumWorkerIntervalCount else { return nil }
        return workerBootstrap(baseline: values)
    }

    static func workerRatioInterval(baseline: [Double], candidate: [Double]) -> ClosedRange<Double>? {
        guard baseline.count >= minimumWorkerIntervalCount, candidate.count >= minimumWorkerIntervalCount
        else { return nil }
        return workerBootstrap(baseline: baseline, candidate: candidate)
    }

    private static func workerBootstrap(baseline: [Double], candidate: [Double]? = nil) -> ClosedRange<Double> {
        let statistics = StatisticsConfiguration.standard
        var random = BenchmarkRandom(seed: statistics.seed)
        func drawMedian(_ values: [Double]) -> Double {
            let draw = values.indices.map { _ in values[random.index(upperBound: values.count)] }
            return percentile(draw.sorted(), 0.5)
        }
        let draws = (0 ..< statistics.resamples).map { _ in
            let value = drawMedian(baseline)
            return candidate.map { value / drawMedian($0) } ?? value
        }.sorted()
        return percentile(draws, 0.025) ... percentile(draws, 0.975)
    }
}

package extension BenchmarkDocument {
    var firstPassComparisons: [BenchmarkComparisonRecord] {
        guard let repeatedUnits else { return comparisons }
        let comparisonsByBaseline = Dictionary(uniqueKeysWithValues: comparisons.map { ($0.baselineID, $0) })
        return repeatedUnits.compactMap { comparisonsByBaseline[$0.repetitions[0][0]] }
    }

    internal static func summarizeWorkers(
        _ units: [BenchmarkRepeatedUnit],
        benchmarks: [BenchmarkRecord],
        comparisons: [BenchmarkComparisonRecord],
        estimates: [BenchmarkComparisonEstimate],
        stored: [BenchmarkWorkerSummary]?
    ) throws -> [BenchmarkWorkerSummary] {
        let records = Dictionary(uniqueKeysWithValues: benchmarks.map { ($0.id, $0) })
        let comparisonsByBaseline = Dictionary(uniqueKeysWithValues: comparisons.map { ($0.baselineID, $0) })
        let estimatesByContender = Dictionary(uniqueKeysWithValues: estimates.map { ($0.contenderID, $0.estimate) })

        let inputs = units.flatMap { unit in
            let first = unit.repetitions[0]
            var inputs = first.indices.compactMap { member -> WorkerSummaryInput? in
                let id = first[member]
                guard records[id]?.result != nil else { return nil }
                return .init(benchmarkID: id, comparisonID: nil, observations: unit.repetitions.map {
                    records[$0[member]]?.result?.estimate.nanosecondsPerOperation
                })
            }
            if let comparison = comparisonsByBaseline[first[0]], !comparison.rounds.isEmpty {
                for member in first.indices.dropFirst() {
                    inputs.append(.init(
                        benchmarkID: first[member],
                        comparisonID: comparison.id,
                        observations: unit.repetitions.map {
                            if case let .available(median, _, _, _, _)? = estimatesByContender[$0[member]] { return median }
                            return nil
                        }
                    ))
                }
            }
            return inputs
        }
        try requireDocument(
            stored == nil || stored?.count == inputs.count,
            "worker summaries disagree with timing evidence"
        )
        return try inputs.enumerated().map { index, input in
            try .init(
                benchmarkID: input.benchmarkID,
                comparisonID: input.comparisonID,
                observations: input.observations,
                stored: stored?[index]
            )
        }
    }

    private struct WorkerSummaryInput {
        let benchmarkID: UUID
        let comparisonID: UUID?
        let observations: [Double?]
    }

    struct TimingPlacement {
        package let records: [BenchmarkRecord]
        package let summary: BenchmarkWorkerSummary?
        package var first: BenchmarkRecord {
            records[0]
        }
    }

    var timingPlacements: [TimingPlacement] {
        guard let repeatedUnits else { return benchmarks.map { TimingPlacement(records: [$0], summary: nil) } }
        let records = Dictionary(uniqueKeysWithValues: benchmarks.map { ($0.id, $0) })
        let summaries = Dictionary(uniqueKeysWithValues: (workerSummaries ?? []).filter { $0.comparisonID == nil }
            .map { ($0.benchmarkID, $0) })
        return repeatedUnits.flatMap { unit in
            unit.repetitions[0].indices.map { member in
                let measurements = unit.repetitions.map { records[$0[member]]! }
                return TimingPlacement(records: measurements, summary: summaries[measurements[0].id])
            }
        }
    }
}
