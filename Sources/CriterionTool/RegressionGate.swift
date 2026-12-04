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

import ArgumentParser
import Criterion
import Foundation

/// A percent budget with cutoffs rounded independently in both ratio directions.
struct SlowdownBudget {
    let maximumSlowdownRatio: Double
    let minimumSpeedup: Double

    init(argument: String) throws {
        guard let percent = Double(argument), percent.isFinite, percent >= 0 else {
            throw ValidationError("Expected a finite nonnegative percentage.")
        }

        // Decimal accepts numeric prefixes, so normalize hexadecimal inputs first.
        let decimalText = argument.lowercased().contains("0x") ? String(percent) : argument
        if let decimal = Decimal(string: decimalText, locale: Locale(identifier: "en_US_POSIX")) {
            let total = 100 + decimal
            // Parse the decimal text so each direction rounds directly to Double.
            if let slowdown = Double((total / 100).description), slowdown.isFinite,
               let speedup = Double((100 / total).description), speedup > 0
            {
                maximumSlowdownRatio = slowdown
                minimumSpeedup = speedup
                return
            }
        }

        // Preserve the full finite Double range when Decimal cannot represent the argument.
        let total = 100 + percent
        maximumSlowdownRatio = total / 100
        minimumSpeedup = 100 / total
    }
}

struct ComparisonBudgets: ParsableArguments {
    @Option(
        help: "Maximum candidate slowdown (percent). Requires worker intervals on both sides.",
        transform: SlowdownBudget.init(argument:)
    )
    var maxSlowdownPercent: SlowdownBudget?

    var isEnabled: Bool {
        maxSlowdownPercent != nil
    }

    func validateEvidence(baseline: BenchmarkReportSource, candidate: BenchmarkReportSource) throws {
        if maxSlowdownPercent != nil, baseline.timing == nil, candidate.timing == nil {
            throw BenchmarkPlotError("a slowdown budget requires timing evidence in at least one input")
        }
    }
}

/// A decision about the requested budgets. Original collections remain the evidence.
struct GateVerdict: Encodable {
    enum Status: String, Encodable {
        case pass
        case regression
        case inconclusive
    }

    enum SkipReason: String, Encodable {
        case candidateOnly
        case unsupportedOnBothSides

        var text: String {
            switch self {
            case .candidateOnly: "Candidate only"
            case .unsupportedOnBothSides: "Unsupported on both sides"
            }
        }
    }

    struct SkippedCase: Encodable {
        let benchmark: String
        let kind: String
        let reason: SkipReason
    }

    enum Metric: String, Encodable {
        case timing

        var label: String {
            "Timing"
        }
    }

    struct Timing: Encodable {
        let maximumSlowdownRatio: Double
        let slowdownRatio: Double?
        let lowerBound: Double?
        let upperBound: Double?
        let verdict: Status

        private enum CodingKeys: String, CodingKey {
            case maximumSlowdownRatio, slowdownRatio, lowerBound, upperBound
        }

        init(budget: SlowdownBudget, speedup: Double? = nil, workerSpeedupInterval: ClosedRange<Double>? = nil) {
            let limit = budget.minimumSpeedup
            let slowdownBudget = budget.maximumSlowdownRatio
            func slowdown(_ speedup: Double) -> Double {
                if speedup == limit { return slowdownBudget }
                let reciprocal = 1 / speedup
                // Keep a bound on the same side of the budget after rounding the reciprocal.
                return speedup < limit
                    ? max(reciprocal, slowdownBudget.nextUp) : min(reciprocal, slowdownBudget.nextDown)
            }
            maximumSlowdownRatio = slowdownBudget
            slowdownRatio = speedup.map(slowdown)
            lowerBound = workerSpeedupInterval.map { slowdown($0.upperBound) }
            upperBound = workerSpeedupInterval.map { slowdown($0.lowerBound) }
            verdict = if let interval = workerSpeedupInterval, interval.upperBound < limit {
                .regression
            } else if let interval = workerSpeedupInterval, interval.lowerBound >= limit {
                .pass
            } else {
                .inconclusive
            }
        }

        var text: String {
            let ratio = if let lowerBound, let upperBound {
                RatioFormat(lower: lowerBound, upper: upperBound)
            } else {
                RatioFormat()
            }
            func format(_ value: Double) -> String {
                ratio(value, relativeTo: maximumSlowdownRatio)
            }
            let budget = "Slowdown budget \(maximumSlowdownRatio)×"
            guard let slowdownRatio else { return budget }
            let estimate = "candidate ÷ baseline \(format(slowdownRatio))×"
            guard let lowerBound, let upperBound else { return "\(budget) · \(estimate)" }
            return "\(budget) · \(estimate) · 95% worker CI \(format(lowerBound))–\(format(upperBound))×"
        }
    }

    struct Row: Encodable {
        let benchmark: String?
        let metric: Metric
        let status: Status
        let reason: String
        let warnings: [String]
        let timing: Timing

        var evidenceText: String {
            timing.text
        }
    }

    let kind = "criterion-comparison-verdict"
    let schemaVersion = 1
    let baseline: String
    let candidate: String
    let status: Status
    let rows: [Row]
    let skippedCases: [SkippedCase]
    let warnings: [String]

    init(comparison: SavedRunComparison, budgets: ComparisonBudgets, baseline: String, candidate: String) {
        self.baseline = baseline
        self.candidate = candidate
        var rows: [Row] = []
        var skippedCases: [SkippedCase] = []
        var warnings: [String] = []
        if let budget = budgets.maxSlowdownPercent {
            let timing = comparison.sections.compactMap { section -> BenchmarkRunComparison? in
                guard case let .timing(_, _, timing) = section else { return nil }
                return timing
            }.first
            if let warning = timing?.missingEnvironmentObservation { warnings.append(warning.text) }
            skippedCases += timing?.rows.compactMap { row in
                row.gateExclusion.map { SkippedCase(benchmark: row.name, kind: "timing", reason: $0) }
            } ?? []
            rows += Self.timingRows(timing, budget: budget)
        }
        self.rows = rows
        self.skippedCases = skippedCases
        self.warnings = warnings
        status = if rows.contains(where: { $0.status == .regression }) {
            .regression
        } else if rows.contains(where: { $0.status == .inconclusive }) {
            .inconclusive
        } else {
            .pass
        }
    }

    private static func timingRows(_ comparison: BenchmarkRunComparison?, budget: SlowdownBudget) -> [Row] {
        let runNotices = comparison?.notices ?? []
        let rows = comparison?.rows.filter { $0.gateExclusion == nil } ?? []
        guard !rows.isEmpty else {
            return [Row(
                benchmark: nil,
                metric: .timing,
                status: .inconclusive,
                reason: comparison == nil ? "Both inputs must contain complete timing results"
                    : "No eligible timing cases to evaluate",
                warnings: warningTexts(runNotices),
                timing: Timing(budget: budget)
            )]
        }
        return rows.map { row in
            let interval = row.workerLevel ? row.interval : nil
            let timing = Timing(budget: budget, speedup: row.ratio, workerSpeedupInterval: interval)
            let notices = runNotices + row.notices
            let blockers = notices.filter(\.blocksGate).map(\.field)
            let status = blockers.isEmpty ? timing.verdict : .inconclusive
            let reason = if !blockers.isEmpty {
                "Incompatible conditions (\(blockers.joined(separator: ", ")))"
            } else {
                switch status {
                case .pass: "Worker interval is within the budget"
                case .regression: "Worker interval exceeds the budget"
                case .inconclusive where timing.lowerBound != nil: "Worker interval straddles the budget"
                case .inconclusive: (row.workerLevel || row.ratio == nil ? row.status : nil)
                    ?? "Requires at least \(BenchmarkStatistics.minimumWorkerIntervalCount) valid workers on each side"
                }
            }
            return Row(
                benchmark: row.name,
                metric: .timing,
                status: status,
                reason: reason,
                warnings: warningTexts(notices),
                timing: timing
            )
        }
    }

    private static func warningTexts(_ notices: [BenchmarkRunComparison.Notice]) -> [String] {
        notices.filter(\.isWarning).map(\.text)
    }
}
