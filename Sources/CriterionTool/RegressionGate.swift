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

    @Option(help: "Maximum extra allocation events per measured operation (decimal).")
    var maxExtraAllocationsPerOperation: AllocationAllowance?

    @Option(help: "Maximum extra requested bytes per measured operation (decimal).")
    var maxExtraBytesPerOperation: AllocationAllowance?

    var isEnabled: Bool {
        maxSlowdownPercent != nil || hasAllocationBudget
    }

    var hasAllocationBudget: Bool {
        maxExtraAllocationsPerOperation != nil || maxExtraBytesPerOperation != nil
    }

    func validateEvidence(baseline: BenchmarkReportSource, candidate: BenchmarkReportSource) throws {
        if maxSlowdownPercent != nil, baseline.timing == nil, candidate.timing == nil {
            throw BenchmarkPlotError("a slowdown budget requires timing evidence in at least one input")
        }
        if hasAllocationBudget, baseline.memory == nil, candidate.memory == nil {
            throw BenchmarkPlotError("an allocation budget requires memory evidence in at least one input")
        }
    }
}

/// Exact per-operation allowance parsed from a nonnegative decimal.
struct AllocationAllowance: ExpressibleByArgument {
    let text: String
    private let whole: UInt64
    private let fraction: UInt64
    private let scale: UInt64

    init?(argument: String) {
        let parts = argument.split(separator: ".", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48 ... 57).contains($0) } }),
              let whole = UInt64(parts[0])
        else { return nil }
        var fractionalDigits = parts.count == 2 ? parts[1] : ""
        while fractionalDigits.last == "0" {
            fractionalDigits.removeLast()
        }
        guard fractionalDigits.count <= 19,
              let scale = UInt64("1" + String(repeating: "0", count: fractionalDigits.count))
        else { return nil }
        self.whole = whole
        self.fraction = UInt64(fractionalDigits) ?? 0
        self.scale = scale
        self.text = fractionalDigits.isEmpty ? String(whole) : "\(whole).\(fractionalDigits)"
    }

    func contains(increase: UInt64, operations: UInt64) -> Bool {
        let (quotient, remainder) = increase.quotientAndRemainder(dividingBy: operations)
        if quotient != whole { return quotient < whole }
        // Compare the remaining fractions using exact two-word products.
        return remainder.multipliedFullWidth(by: scale) <= fraction.multipliedFullWidth(by: operations)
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
        case allocationEvents
        case requestedBytes

        var label: String {
            switch self {
            case .timing: "Timing"
            case .allocationEvents: "Allocation events/op"
            case .requestedBytes: "Requested bytes/op"
            }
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

    struct Allocation: Encodable {
        let maximumIncreasePerOperation: String
        let baselineTotal: String?
        let candidateTotal: String?
        let operations: String?
        let deltaTotal: String?
        private let changePerOperation: String?

        private enum CodingKeys: String, CodingKey {
            case maximumIncreasePerOperation, baselineTotal, candidateTotal, operations, deltaTotal
        }

        init(allowance: AllocationAllowance, baseline: UInt64? = nil, candidate: UInt64? = nil, operations: UInt64? = nil) {
            maximumIncreasePerOperation = allowance.text
            baselineTotal = baseline.map(String.init)
            candidateTotal = candidate.map(String.init)
            self.operations = operations.map(String.init)
            if let baseline, let candidate, let operations {
                let negative = candidate < baseline
                let magnitude = negative ? baseline - candidate : candidate - baseline
                let sign = negative ? "-" : ""
                deltaTotal = "\(sign)\(magnitude)"
                var divisor = operations
                var remainder = magnitude % operations
                while remainder != 0 {
                    (divisor, remainder) = (remainder, divisor % remainder)
                }
                let numerator = magnitude / divisor
                let denominator = operations / divisor
                changePerOperation = denominator == 1 ? "\(sign)\(numerator)" : "\(sign)\(numerator)/\(denominator)"
            } else {
                deltaTotal = nil
                changePerOperation = nil
            }
        }

        var text: String {
            let budget = "Increase budget \(maximumIncreasePerOperation) per operation"
            return changePerOperation.map { "\(budget) · observed change \($0) per operation" } ?? budget
        }
    }

    struct Row: Encodable {
        let benchmark: String?
        let metric: Metric
        let status: Status
        let reason: String
        let warnings: [String]
        let timing: Timing?
        let allocation: Allocation?

        var evidenceText: String {
            timing?.text ?? allocation?.text ?? ""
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
        let allocationBudgets: [(Metric, AllocationAllowance?, KeyPath<MemoryAllocationResult, UInt64>)] = [
            (.allocationEvents, budgets.maxExtraAllocationsPerOperation, \.allocationEvents),
            (.requestedBytes, budgets.maxExtraBytesPerOperation, \.requestedBytes),
        ]
        if budgets.hasAllocationBudget {
            let memory = comparison.sections.compactMap { section -> MemoryRunComparison? in
                guard case let .memory(_, _, memory) = section else { return nil }
                return memory
            }.first
            skippedCases += memory?.rows.compactMap { row in
                row.gateExclusion.map { SkippedCase(benchmark: row.name, kind: "memory", reason: $0) }
            } ?? []
            for (metric, allowance, key) in allocationBudgets {
                if let allowance { rows += Self.allocationRows(memory, metric: metric, allowance: allowance, key: key) }
            }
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
                timing: Timing(budget: budget),
                allocation: nil
            )]
        }
        return rows.map { row in
            let interval = row.workerLevel ? row.interval : nil
            let timing = Timing(budget: budget, speedup: row.ratio, workerSpeedupInterval: interval)
            let missingStamp = comparison?.missingToolchainBuildStamp
            let notices = runNotices + row.notices
            let incompatibility = incompatibilityReason(notices, missingBuildStamp: missingStamp)
            let status = incompatibility == nil ? timing.verdict : .inconclusive
            let reason = if let incompatibility {
                incompatibility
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
                timing: timing,
                allocation: nil
            )
        }
    }

    private static func allocationRows(
        _ comparison: MemoryRunComparison?,
        metric: Metric,
        allowance: AllocationAllowance,
        key: KeyPath<MemoryAllocationResult, UInt64>
    ) -> [Row] {
        let runNotices = comparison?.notices ?? []
        let rows = comparison?.rows.filter { $0.gateExclusion == nil } ?? []
        guard !rows.isEmpty else {
            return [Row(
                benchmark: nil,
                metric: metric,
                status: .inconclusive,
                reason: comparison == nil ? "Both inputs must contain memory results"
                    : "No eligible allocation cases to evaluate",
                warnings: warningTexts(runNotices),
                timing: nil,
                allocation: Allocation(allowance: allowance)
            )]
        }
        return rows.map { row in
            let evidence = row.allocation
            let runStamp = comparison?.missingToolchainBuildStamp
            let workerStamp = evidence?.missingWorkerBuildStamp
            let notices = runNotices + (evidence?.workerNotices ?? [])
            let baseline = evidence?.baseline?[keyPath: key]
            let candidate = evidence?.candidate?[keyPath: key]
            let operations = evidence?.comparable == true
                ? evidence?.baseline.map { UInt64($0.configuration.operations) } : nil
            let status: Status
            let reason: String
            if let incompatibility = incompatibilityReason(
                notices,
                missingBuildStamp: runStamp,
                missingWorkerBuildStamp: workerStamp
            ) {
                status = .inconclusive
                reason = incompatibility
            } else if let baseline, let candidate, let operations {
                let withinBudget = candidate <= baseline || allowance.contains(
                    increase: candidate - baseline, operations: operations
                )
                status = withinBudget ? .pass : .regression
                reason = withinBudget ? "Observed increase is within the budget" : "Observed increase exceeds the budget"
            } else {
                status = .inconclusive
                reason = row.notes.first ?? "Allocation evidence is unavailable"
            }
            return Row(
                benchmark: row.name,
                metric: metric,
                status: status,
                reason: reason,
                warnings: warningTexts(notices),
                timing: nil,
                allocation: Allocation(allowance: allowance, baseline: baseline, candidate: candidate, operations: operations)
            )
        }
    }

    private static func incompatibilityReason(
        _ notices: [BenchmarkRunComparison.Notice],
        missingBuildStamp: MissingToolchainBuildStamp?,
        missingWorkerBuildStamp: MissingToolchainBuildStamp? = nil
    ) -> String? {
        var reasons: [String] = []
        if let missingBuildStamp {
            reasons.append(missingBuildStamp.reason())
        }
        if let missingWorkerBuildStamp, missingWorkerBuildStamp != missingBuildStamp {
            reasons.append(missingWorkerBuildStamp.reason(scope: "allocation worker "))
        }
        let blockers = notices.filter(\.blocksGate).map(\.field)
        if !blockers.isEmpty {
            reasons.append("Incompatible conditions (\(blockers.joined(separator: ", ")))")
        }
        return reasons.isEmpty ? nil : reasons.joined(separator: ". ")
    }

    private static func warningTexts(_ notices: [BenchmarkRunComparison.Notice]) -> [String] {
        notices.filter(\.isWarning).map(\.text)
    }
}
