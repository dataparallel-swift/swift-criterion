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

import Criterion
import Foundation

/// An unpaired comparison derived from two saved timing runs.
public struct BenchmarkRunComparison: Sendable {
    /// A recorded difference or missing item of compatibility evidence.
    public struct Notice: Sendable, Equatable {
        /// The field being compared.
        public let field: String
        /// The baseline evidence.
        public let baseline: String
        /// The candidate evidence.
        public let candidate: String
        /// Whether the evidence warrants caution when interpreting the ratio.
        public let isWarning: Bool

        /// Known values only produce a notice when they differ, so equal sides are
        /// the same unknown in both runs.
        package var text: String {
            baseline == candidate ? "\(field): \(baseline) in both runs" : "\(field): \(baseline) → \(candidate)"
        }
    }

    /// One qualified name, including names whose occurrences cannot be matched.
    public struct Row: Sendable, Equatable {
        /// The exact qualified name used for matching.
        public let name: String
        /// The baseline OLS time per operation when available.
        public let baselineNanoseconds: Double?
        /// The candidate OLS time per operation when available.
        public let candidateNanoseconds: Double?
        /// Baseline OLS slope divided by candidate OLS slope, when both are positive.
        public let ratio: Double?
        /// Batch-level 95% confidence interval conditional on these two runs.
        public let interval: ClosedRange<Double>?
        /// The reason the ratio or interval is unavailable, when applicable.
        public let status: String?
        /// Differences in workload description, execution mode and collection settings.
        public let notices: [Notice]
        /// Each run's own interval, which sets the display precision of its time.
        let baselineInterval: SlopeBootstrap?
        let candidateInterval: SlopeBootstrap?
    }

    /// Rows ordered by name. Duplicate names produce a single ambiguous row.
    public let rows: [Row]
    /// Differences and unknowns in the recorded run environments.
    public let notices: [Notice]

    /// Compares unique qualified names from distinct validated timing runs.
    /// Ratios have no between-run uncertainty estimate. Environment differences
    /// produce notices, so intentional changes such as a compiler upgrade can
    /// be compared directly.
    /// - Throws: If both documents identify the same run or use different methods.
    public init(baseline: BenchmarkDocument, candidate: BenchmarkDocument) throws {
        guard baseline.method == candidate.method else {
            throw BenchmarkPlotError("timing measurement methods differ")
        }
        guard baseline.provenance.identity.runID != candidate.provenance.identity.runID else {
            throw BenchmarkPlotError(
                "baseline and candidate identify the same timing run; provide two separately collected files"
            )
        }

        rows = runNameMatches(baseline.benchmarks, candidate.benchmarks, name: \.name).map { match in
            Self.compare(match.name, baseline: match.baseline, candidate: match.candidate)
        }
        var process = Notices()
        process.difference("Process policy", baseline.processPolicy.rawValue, candidate.processPolicy.rawValue)
        notices = process.values + provenanceDifferences(baseline.provenance, candidate.provenance)
    }

    private static func compare(
        _ name: String,
        baseline: [BenchmarkRecord],
        candidate: [BenchmarkRecord]
    ) -> Row {
        if baseline.count > 1 || candidate.count > 1 {
            return Row(
                name: name,
                baselineNanoseconds: nil,
                candidateNanoseconds: nil,
                ratio: nil,
                interval: nil,
                status: "Ambiguous (\(baseline.count) baseline, \(candidate.count) candidate occurrences)",
                notices: [],
                baselineInterval: nil,
                candidateInterval: nil
            )
        }
        let a = baseline.first?.result
        let b = candidate.first?.result
        let baselineNS = a?.estimate.nanosecondsPerOperation
        let candidateNS = b?.estimate.nanosecondsPerOperation
        let notices = collectionNotices(baseline.first, candidate.first)
        let ratio: Double?
        let interval: ClosedRange<Double>?
        let status: String?
        if let a, let b, let baselineNS, let candidateNS {
            ratio = baselineNS / candidateNS
            switch BenchmarkStatistics.unpairedRatioInterval(baseline: a.samples, candidate: b.samples) {
            case let .available(lower, upper):
                interval = lower ... upper
                status = nil
            case .attemptBudgetExhausted:
                interval = nil
                status = "Interval unavailable (insufficient identifiable bootstrap draws)"
            case .nonPositiveSlope:
                interval = nil
                status = "Interval unavailable (nonpositive bootstrap slope)"
            }
        } else {
            ratio = nil
            interval = nil
            status = [
                unavailable(baseline.first).map { "Baseline: \($0)" },
                unavailable(candidate.first).map { "Candidate: \($0)" },
            ].compactMap { $0 }.joined(separator: " · ")
        }

        return Row(
            name: name,
            baselineNanoseconds: baselineNS,
            candidateNanoseconds: candidateNS,
            ratio: ratio,
            interval: interval,
            status: status,
            notices: notices,
            baselineInterval: a?.estimate.interval,
            candidateInterval: b?.estimate.interval
        )
    }

    private static func unavailable(_ record: BenchmarkRecord?) -> String? {
        switch record?.outcome {
        case nil: "absent"
        case let .unsupported(reason): "unsupported (\(reason))"
        case let .measured(result): result.estimate.unavailableReason.map { "OLS unavailable (\($0.rawValue))" }
        }
    }

    private static func collectionNotices(_ a: BenchmarkRecord?, _ b: BenchmarkRecord?) -> [Notice] {
        guard let a, let b else { return [] }
        var notices = Notices()
        notices.difference("Workload description", a.description ?? "unrecorded", b.description ?? "unrecorded")
        if let a = a.result, let b = b.result {
            notices.difference("Execution mode", a.execution.rawValue, b.execution.rawValue)
            notices.difference("First batch OS thread", a.firstBatchThread.rawValue, b.firstBatchThread.rawValue)
            notices.difference(
                "First batch process threads",
                a.firstBatchProcessThreadCount,
                b.firstBatchProcessThreadCount
            )
            let x = a.configuration
            let y = b.configuration
            notices.difference("Sample count", x.samples, y.samples)
            notices.difference("Warmup operations", x.warmupIterations, y.warmupIterations)
            notices.difference("Calibration threshold (ns)", x.targetSampleNanoseconds, y.targetSampleNanoseconds)
            notices.difference("Calibration batch limit", x.maximumCalibrationBatches, y.maximumCalibrationBatches)
            notices.difference("Batch iteration limit", x.maximumIterationsPerBatch, y.maximumIterationsPerBatch)
            notices.difference("Batch multipliers", x.batchMultipliers, y.batchMultipliers)
        }
        return notices.values
    }
}

func provenanceDifferences(_ a: BenchmarkProvenance, _ b: BenchmarkProvenance) -> [BenchmarkRunComparison.Notice] {
    var notices = Notices()
    notices.difference("Operating system", a.operatingSystem, b.operatingSystem)
    notices.difference("Architecture", a.architecture, b.architecture)
    notices.difference("Logical processors", a.logicalProcessorCount, b.logicalProcessorCount)
    notices.evidence("Processor model", a.processorModel, b.processorModel)
    notices.evidence("Toolchain", a.toolchain, b.toolchain)
    notices.evidence("Build configuration", a.buildConfiguration, b.buildConfiguration)
    for key in Set(a.environment.keys).union(b.environment.keys).sorted() {
        notices.difference("Environment \(key)", a.environment[key], b.environment[key])
    }

    let aSources = Dictionary(uniqueKeysWithValues: a.sources.map { ($0.identifier, $0) })
    let bSources = Dictionary(uniqueKeysWithValues: b.sources.map { ($0.identifier, $0) })
    for id in Set(aSources.keys).union(bSources.keys).sorted() {
        notices.evidence("Source \(id)", aSources[id]?.revision, bSources[id]?.revision, isWarning: false)
        notices.difference("Dirty source \(id)", aSources[id]?.dirty, bSources[id]?.dirty, isWarning: false)
    }
    notices.difference("Command", a.commandLine, b.commandLine, isWarning: false)
    return notices.values
}

struct Notices {
    var values: [BenchmarkRunComparison.Notice] = []

    mutating func difference<T: Equatable>(_ field: String, _ a: T?, _ b: T?, isWarning: Bool = true) {
        guard a != b else { return }
        let baseline = a.map { String(describing: $0) } ?? "unrecorded"
        let candidate = b.map { String(describing: $0) } ?? "unrecorded"
        append(field, baseline, candidate, isWarning)
    }

    mutating func evidence(_ field: String, _ a: BenchmarkEvidence?, _ b: BenchmarkEvidence?, isWarning: Bool = true) {
        if case let .known(x) = a, case let .known(y) = b {
            difference(field, x, y, isWarning: isWarning)
        } else {
            append(field, evidenceText(a), evidenceText(b), isWarning)
        }
    }

    private func evidenceText(_ evidence: BenchmarkEvidence?) -> String {
        switch evidence {
        case let .known(value): value
        case let .unavailable(reason): "unavailable (\(reason))"
        case nil: "unrecorded"
        }
    }

    private mutating func append(_ field: String, _ a: String, _ b: String, _ warning: Bool) {
        values.append(.init(field: field, baseline: a, candidate: b, isWarning: warning))
    }
}

package let runComparisonExplanation =
    "Unpaired comparison of two saved timing runs. Speedup is baseline OLS time ÷ candidate OLS time. "
        + "Above 1× means the candidate is faster. The 95% interval reflects batch uncertainty within these runs. "
        + "It does not capture run-to-run variation."

package extension BenchmarkRunComparison.Row {
    var baselineText: String {
        durationText(baselineNanoseconds, interval: baselineInterval)
    }

    var candidateText: String {
        durationText(candidateNanoseconds, interval: candidateInterval)
    }

    var ratioText: String {
        ratio.map { ratioFormat.estimate($0) + "×" } ?? "—"
    }

    var intervalText: String {
        interval.map { ratioFormat($0.lowerBound) + "–" + ratioFormat($0.upperBound) + "×" } ?? "—"
    }

    var reading: String {
        if let status { return status }
        guard let interval else { return "" }
        if interval.contains(1) { return "Interval includes 1×" }
        return interval.lowerBound > 1 ? "Interval favours candidate" : "Interval favours baseline"
    }

    private var ratioFormat: RatioFormat {
        interval.map { RatioFormat(lower: $0.lowerBound, upper: $0.upperBound) } ?? RatioFormat()
    }
}

/// A run's time per operation in the shared duration format, with its unit.
private func durationText(_ nanoseconds: Double?, interval: SlopeBootstrap?) -> String {
    guard let nanoseconds else { return "—" }
    let duration = DurationFormat(nanoseconds, interval: interval)
    return duration.estimate(nanoseconds) + " " + duration.unit
}

func runNameMatches<T>(
    _ baseline: [T],
    _ candidate: [T],
    name: (T) -> String
) -> [(name: String, baseline: [T], candidate: [T])] {
    let a = Dictionary(grouping: baseline, by: name)
    let b = Dictionary(grouping: candidate, by: name)
    return Set(a.keys).union(b.keys).sorted().map { ($0, a[$0, default: []], b[$0, default: []]) }
}
