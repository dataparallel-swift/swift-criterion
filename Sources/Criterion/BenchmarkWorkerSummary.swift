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

/// Analysis across fresh timing workers. Values are ns/op for a benchmark
/// and dimensionless for a matched comparison.
public struct BenchmarkWorkerSummary: Codable, Sendable, Equatable {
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
    /// Approximate 95% percentile bootstrap interval over whole workers.
    public let interval: ClosedRange<Double>?
    /// One-based passes whose worker estimates were unavailable.
    public let unavailablePasses: [Int]
    /// One-based passes at least a factor of 1.25 from the median of the other
    /// workers. Requires at least five available estimates.
    public let unusualPasses: [Int]

    init(benchmarkID: UUID, comparisonID: UUID? = nil, observations: [Double?]) {
        self.benchmarkID = benchmarkID
        self.comparisonID = comparisonID
        self.workerCount = observations.count
        let ranked = observations.enumerated().compactMap { pass, value in value.map { (pass, $0) } }
            .sorted { $0.1 < $1.1 }
        let ordered = ranked.map(\.1)
        self.range = ordered.first.map { $0 ... ordered.last! }
        self.unavailablePasses = observations.indices.filter { observations[$0] == nil }.map { $0 + 1 }
        self.median = unavailablePasses.isEmpty ? BenchmarkStatistics.percentile(ordered, 0.5) : nil
        self.interval = unavailablePasses.isEmpty ? BenchmarkStatistics.workerMedianInterval(ordered) : nil

        guard ordered.count >= 5 else {
            self.unusualPasses = []
            return
        }
        // The indices of the middle elements after omitting this worker.
        let lower = (ordered.count - 2) / 2
        let upper = (ordered.count - 1) / 2
        self.unusualPasses = ranked.enumerated().compactMap { rank, observation in
            let a = ordered[lower + (rank <= lower ? 1 : 0)]
            let b = ordered[upper + (rank <= upper ? 1 : 0)]
            let peerMedian = a + (b - a) * 0.5
            let (pass, value) = observation
            return max(value / peerMedian, peerMedian / value) >= 1.25 ? pass + 1 : nil
        }.sorted()
    }

    func agrees(with other: Self) -> Bool {
        benchmarkID == other.benchmarkID && comparisonID == other.comparisonID && workerCount == other.workerCount
            && closeEstimate(median, other.median)
            && closeEstimate(range?.lowerBound, other.range?.lowerBound)
            && closeEstimate(range?.upperBound, other.range?.upperBound)
            && closeEstimate(interval?.lowerBound, other.interval?.lowerBound)
            && closeEstimate(interval?.upperBound, other.interval?.upperBound)
            && unavailablePasses == other.unavailablePasses && unusualPasses == other.unusualPasses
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
        estimates: [BenchmarkComparisonEstimate]
    ) -> [BenchmarkWorkerSummary] {
        let records = Dictionary(uniqueKeysWithValues: benchmarks.map { ($0.id, $0) })
        let comparisonsByBaseline = Dictionary(uniqueKeysWithValues: comparisons.map { ($0.baselineID, $0) })
        let estimatesByContender = Dictionary(uniqueKeysWithValues: estimates.map { ($0.contenderID, $0.estimate) })

        return units.flatMap { unit in
            let first = unit.repetitions[0]
            var summaries = first.indices.compactMap { member -> BenchmarkWorkerSummary? in
                let id = first[member]
                guard records[id]?.result != nil else { return nil }
                return .init(benchmarkID: id, observations: unit.repetitions.map {
                    records[$0[member]]?.result?.estimate.nanosecondsPerOperation
                })
            }
            if let comparison = comparisonsByBaseline[first[0]], !comparison.rounds.isEmpty {
                for member in first.indices.dropFirst() {
                    summaries.append(.init(
                        benchmarkID: first[member],
                        comparisonID: comparison.id,
                        observations: unit.repetitions.map {
                            if case let .available(median, _, _, _, _)? = estimatesByContender[$0[member]] { return median }
                            return nil
                        }
                    ))
                }
            }
            return summaries
        }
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
