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

/// Duration precision shared by the command line and HTML report, which each
/// keep their own layout. The unit is the largest that fits. Decimals resolve a
/// positive interval width, up to three or, below one in the unit, up to three
/// significant digits; without a width they take that limit. Estimates keep at
/// least three significant digits below one, so a small estimate never rounds
/// to zero however wide its interval.
package struct DurationFormat: Sendable {
    package let scale: Double
    package let unit: String
    package let decimals: Int

    package init(_ nanoseconds: Double, interval: SlopeBootstrap? = nil) {
        let bounds: ClosedRange<Double>? = if case let .available(lower, upper, _)? = interval, lower <= upper {
            lower ... upper
        } else {
            nil
        }
        self.init(nanoseconds, bounds: bounds)
    }

    package init(_ nanoseconds: Double, bounds: ClosedRange<Double>?) {
        switch nanoseconds.magnitude {
        case 1e9...: (scale, unit) = (1e9, "s")
        case 1e6...: (scale, unit) = (1e6, "ms")
        case 1e3...: (scale, unit) = (1e3, "µs")
        default: (scale, unit) = (1, "ns")
        }

        let limit = max(3, significantDecimals(nanoseconds / scale))
        if let bounds, bounds.upperBound > bounds.lowerBound {
            let (lower, upper) = (bounds.lowerBound, bounds.upperBound)
            decimals = max(0, min(limit, 1 - Int(floor(log10((upper - lower) / scale)))))
        } else {
            decimals = limit
        }
    }

    /// A value such as an interval bound in this format's unit, without the unit.
    package func callAsFunction(_ nanoseconds: Double) -> String {
        fixedPoint(nanoseconds / scale, decimals)
    }

    /// An estimate in this format's unit, without the unit.
    package func estimate(_ nanoseconds: Double) -> String {
        fixedPoint(nanoseconds / scale, max(decimals, significantDecimals(nanoseconds / scale)))
    }
}

package extension BenchmarkWorkerSummary {
    var timingText: String {
        guard let reference = median ?? range?.lowerBound else { return "Timing unavailable · \(details)" }
        let format = DurationFormat(reference, bounds: interval ?? range)
        func bounds(_ value: ClosedRange<Double>) -> String {
            "\(format.estimate(value.lowerBound))–\(format.estimate(value.upperBound)) \(format.unit)/op"
        }
        let center = median.map { "\(format.estimate($0)) \(format.unit)/op median" } ?? "Median unavailable"
        return ([center] + evidence(bounds)).joined(separator: " · ")
    }

    var matchedRatioText: String {
        let format = if let bounds = interval ?? range {
            RatioFormat(lower: bounds.lowerBound, upper: bounds.upperBound)
        } else {
            RatioFormat()
        }
        let center = median.map { "\(format.estimate($0))× median matched ratio" } ?? "Median matched ratio unavailable"
        return ([center] + evidence { "\(format($0.lowerBound))–\(format($0.upperBound))×" }).joined(separator: " · ")
    }

    private func evidence(_ bounds: (ClosedRange<Double>) -> String) -> [String] {
        var statistics: [String] = []
        if let range { statistics.append("observed \(bounds(range))") }
        if let interval {
            statistics.append("approx. 95% worker CI \(bounds(interval))")
        } else if unavailablePasses.isEmpty {
            statistics.append("worker CI requires \(BenchmarkStatistics.minimumWorkerIntervalCount) workers")
        }
        return statistics + [details]
    }

    private var details: String {
        var information = ["\(workerCount) workers"]
        func passes(_ values: [Int]) -> String {
            values.map(String.init).joined(separator: ", ")
        }
        if !unavailablePasses.isEmpty { information.append("estimate unavailable in passes \(passes(unavailablePasses))") }
        if !unusualPasses.isEmpty { information.append("unusual passes \(passes(unusualPasses))") }
        return information.joined(separator: " · ")
    }
}

/// Comparison-ratio precision shared by the command line and HTML report.
/// Decimals resolve a positive interval width with two to four; otherwise three
/// are shown. More decimals keep each displayed ratio nonzero and on its own side
/// of one, so a narrow interval never reads as touching 1×. A ratio too close to
/// 0 or 1 for fixed point shows its shortest exact form. Estimates also keep at
/// least three significant digits below one.
package struct RatioFormat: Sendable {
    package let decimals: Int

    /// A ratio without an interval.
    package init() {
        decimals = 3
    }

    package init(lower: Double, upper: Double) {
        let width = upper > lower ? max(2, min(4, 1 - Int(floor(log10(upper - lower))))) : 3
        decimals = distinctDecimals(upper, from: distinctDecimals(lower, from: width))
    }

    /// An interval bound in this format, without the multiplication sign.
    package func callAsFunction(_ ratio: Double) -> String {
        distinctText(ratio, decimals)
    }

    /// Increase precision when a ratio would appear on the wrong side of a limit.
    package func callAsFunction(_ ratio: Double, relativeTo limit: Double) -> String {
        if ratio == limit { return String(limit) }
        let below = ratio < limit
        for precision in decimals ... max(decimals, maximumDistinctDecimals) {
            let text = distinctText(ratio, precision)
            if let rounded = Double(text), below ? rounded < limit : rounded > limit {
                return text
            }
        }
        return String(ratio)
    }

    /// An estimate in this format, without the multiplication sign.
    package func estimate(_ ratio: Double) -> String {
        distinctText(ratio, distinctDecimals(ratio, from: max(decimals, significantDecimals(ratio))))
    }
}

/// Decimals for three significant digits of a magnitude below one; zero otherwise.
private func significantDecimals(_ value: Double) -> Int {
    let magnitude = value.magnitude
    return magnitude > 0 && magnitude < 1 ? 2 - Int(floor(log10(magnitude))) : 0
}

/// The most decimals the ratio search adds. Twelve separate any ratio at least
/// 10⁻¹² from 0 and 1, and keep ratios below 1000 within the roughly 15
/// significant digits that localized formatting prints on macOS; it pads zeros
/// beyond that.
private let maximumDistinctDecimals = 12

/// The fewest decimals, from `decimals` up to the maximum, at which a ratio that
/// is neither 0 nor 1 no longer displays as either; otherwise `decimals`.
private func distinctDecimals(_ ratio: Double, from decimals: Int) -> Int {
    (decimals ... max(decimals, maximumDistinctDecimals)).first { !readsAsZeroOrOne(ratio, $0) } ?? decimals
}

/// A ratio in fixed point, or its shortest exact form when fixed point would show
/// 0 or 1. Rounding cannot cross 0 or 1, so a fixed-point ratio keeps its side.
private func distinctText(_ ratio: Double, _ decimals: Int) -> String {
    readsAsZeroOrOne(ratio, decimals) ? String(ratio) : fixedPoint(ratio, decimals)
}

private func readsAsZeroOrOne(_ ratio: Double, _ decimals: Int) -> Bool {
    ratio != 0 && ratio != 1 && [0.0, 1.0].contains { fixedPoint($0, decimals) == fixedPoint(ratio, decimals) }
}

private func fixedPoint(_ value: Double, _ decimals: Int) -> String {
    String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
}

package extension BenchmarkResult {
    /// Workload-normalized point estimates for detailed timing displays.
    var workloadTimingRates: [String] {
        guard let workload, let nanoseconds = estimate.nanosecondsPerOperation else { return [] }
        var rates: [String] = []
        func formatted(_ value: Double) -> String {
            String(format: "%.3g", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        if let elements = workload.elementsPerOperation {
            rates.append(formatted(nanoseconds / Double(elements)) + " ns/element")
        }
        if let bytes = workload.logicalBytesPerOperation {
            // Bytes per nanosecond are decimal gigabytes per second.
            rates.append(formatted(Double(bytes) / nanoseconds) + " logical GB/s")
        }
        return rates
    }
}

package extension TimingDiagnostics.Warning {
    var label: String {
        switch self {
        case .batchTimesShifted: "batch times shifted"
        case .influentialBatch: "influential batch"
        }
    }

    func assesses(_ result: TimingDiagnostics) -> Bool {
        switch self {
        case .batchTimesShifted: result.relativeBatchShift != nil
        case .influentialBatch: result.maximumRelativeSlopeChange != nil
        }
    }
}

package extension TimingDiagnostics {
    var details: [String] {
        let shift = relativeBatchShift.map { timingPercent($0, signed: true) } ?? "unavailable"
        let influence = maximumRelativeSlopeChange.map { timingPercent($0) } ?? "unavailable"
        let width = relativeIntervalWidth.map { timingPercent($0) } ?? "unavailable"
        return [
            "early-to-late residual shift \(shift)",
            "largest single-batch slope change \(influence)",
            "full interval width \(width)",
            "outliers \(mildOutliers) mild / \(severeOutliers) severe",
        ]
    }
}

package extension MatchedRatioDiagnostics {
    static var warningLabel: String {
        "matched ratio shifted"
    }

    var detail: String {
        "early-to-late matched ratio change \(timingPercent(expm1(logRatioShift), signed: true))"
    }
}

private func timingPercent(_ fraction: Double, signed: Bool = false) -> String {
    String(format: signed ? "%+.1f%%" : "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), fraction * 100)
}

package struct TimingDiagnosticTally {
    package let label: String
    package let flagged: Int
    package let assessable: Int
    package let recomputed: Int
    private let multipleWorkers: Bool

    init(label: String, flagged: Int, assessable: Int, recomputed: Int, multipleWorkers: Bool) {
        self.label = label
        self.flagged = flagged
        self.assessable = assessable
        self.recomputed = recomputed
        self.multipleWorkers = multipleWorkers
    }

    package var countText: String {
        let source = recomputed == 0 ? "" : " (recomputed for \(recomputed))"
        let scope = multipleWorkers ? "workers" : "results"
        return "\(flagged)/\(assessable) assessable \(scope)\(source)"
    }

    package var text: String {
        "\(label) in \(countText)"
    }
}

package extension BenchmarkDocument.TimingPlacement {
    var diagnosticTallies: [TimingDiagnosticTally] {
        diagnosticTallies(includingUnflagged: false)
    }

    func diagnosticTallies(includingUnflagged: Bool) -> [TimingDiagnosticTally] {
        let diagnostics = records.compactMap { record -> (TimingDiagnostics, Bool)? in
            guard let result = record.result, let evidence = result.timingDiagnostics else { return nil }
            return (evidence, result.statistics.diagnostics == nil)
        }
        return TimingDiagnostics.Warning.allCases.compactMap { warning in
            let assessable = diagnostics.filter { warning.assesses($0.0) }
            let flagged = assessable.count { $0.0.warnings.contains(warning) }
            guard flagged > 0 || (includingUnflagged && !assessable.isEmpty) else { return nil }
            return TimingDiagnosticTally(
                label: warning.label,
                flagged: flagged,
                assessable: assessable.count,
                recomputed: assessable.count { $0.1 },
                multipleWorkers: records.count > 1
            )
        }
    }
}

package extension BenchmarkDocument {
    func matchedRatioDiagnosticTallies() -> [UUID: TimingDiagnosticTally] {
        let estimates = Dictionary(uniqueKeysWithValues: comparisonEstimates.map { ($0.contenderID, $0) })
        let comparisons = Dictionary(uniqueKeysWithValues: comparisons.map { ($0.id, $0) })
        let results = Dictionary(uniqueKeysWithValues: benchmarks.compactMap { row in row.result.map { (row.id, $0) } })
        return Dictionary(uniqueKeysWithValues: timingPlacements.compactMap { placement in
            let diagnostics = placement.records.compactMap { record -> (MatchedRatioDiagnostics, Bool)? in
                guard let estimate = estimates[record.id],
                      let comparison = comparisons[estimate.comparisonID],
                      let evidence = estimate.resolvedDiagnostics(
                          baseline: results[comparison.baselineID], contender: record.result
                      )
                else { return nil }
                return (evidence, estimate.diagnostics == nil)
            }
            let flagged = diagnostics.count { $0.0.ratioShifted }
            guard flagged > 0 else { return nil }
            return (placement.first.id, TimingDiagnosticTally(
                label: MatchedRatioDiagnostics.warningLabel,
                flagged: flagged,
                assessable: diagnostics.count,
                recomputed: diagnostics.count { $0.1 },
                multipleWorkers: placement.records.count > 1
            ))
        })
    }
}
