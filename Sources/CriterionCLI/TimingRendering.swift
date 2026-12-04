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

extension TimingCommand {
    static func render(_ document: BenchmarkDocument, view: BenchmarkArguments.View = .compact) -> String {
        guard document.repeatedUnits == nil else {
            let summary = renderWorkerSummaries(document)
            if view == .compact { return summary }
            return summary + "\n\nWithin-process evidence\n" + renderMeasurements(document, view: view)
        }
        return renderMeasurements(document, view: view)
    }

    private static func renderWorkerSummaries(_ document: BenchmarkDocument) -> String {
        let placements = document.timingPlacements
        let names = placements.map(\.first.name)
        let labels = placements.indices.map { label(names[$0], at: $0, names: names) }
        let width = labels.map(\.count).max() ?? 0
        var rows = zip(placements, labels).map { placement, label in
            let padding = String(repeating: " ", count: width - label.count + 2)
            let estimate = placement.summary?.timingText ?? "unsupported: \(placement.first.unsupportedReason!)"
            return label + padding + estimate + warningSuffix(placement.diagnosticTallies.map(\.text))
        }
        let labelsByID = Dictionary(uniqueKeysWithValues: zip(placements.map(\.first.id), labels))
        let matched = Dictionary(grouping: document.workerSummaries ?? [], by: \.comparisonID)
        let ratioTallies = document.matchedRatioDiagnosticTallies()
        for comparison in document.firstPassComparisons {
            if comparison.rounds.isEmpty {
                rows.append("\(comparison.name): matched comparison unavailable (unsupported member)")
            }
            for summary in matched[comparison.id] ?? [] {
                let pair = "\(labelsByID[summary.benchmarkID]!) vs \(labelsByID[comparison.baselineID]!)"
                let warning = ratioTallies[summary.benchmarkID].map { warningSuffix([$0.text]) } ?? ""
                rows.append("\(comparison.name): \(pair): \(summary.matchedRatioText)\(warning)")
            }
        }
        return rows.joined(separator: "\n")
    }

    private static func renderMeasurements(_ document: BenchmarkDocument, view: BenchmarkArguments.View) -> String {
        let names = document.benchmarks.map(\.name)
        var labels = Dictionary(uniqueKeysWithValues: document.benchmarks.enumerated().map {
            ($1.id, label($1.name, at: $0, names: names))
        })
        for (id, pass) in document.passByOccurrence {
            labels[id]! += " [pass \(pass)/\(document.workerRepetitions)]"
        }
        let nameWidth = labels.values.map(\.count).max() ?? 0
        let records = Dictionary(uniqueKeysWithValues: document.benchmarks.map { ($0.id, $0) })

        var rendered = Set<UUID>()
        var blocks: [String] = []
        for record in document.benchmarks where !rendered.contains(record.id) {
            let comparison = document.comparisons.first { $0.baselineID == record.id }
            let members = comparison.map { [$0.baselineID] + $0.contenderIDs } ?? [record.id]
            rendered.formUnion(members)
            blocks.append(render(
                benchmarks: members.map { records[$0]! },
                comparisons: comparison.map { [$0] } ?? [],
                estimates: document.comparisonEstimates.filter { $0.comparisonID == comparison?.id },
                view: view,
                nameWidth: nameWidth,
                label: { labels[$0]! }
            ))
        }

        return blocks.joined(separator: "\n")
    }

    private static func warningSuffix(_ warnings: [String]) -> String {
        warnings.isEmpty ? "" : " [\(warnings.joined(separator: " · "))]"
    }

    static func diagnosticWarnings(
        _ document: BenchmarkDocument, view: BenchmarkArguments.View = .compact, emit: (String) -> Void
    ) {
        let rowWarnings = document.benchmarks.compactMap { $0.result?.timingDiagnostics?.warnings }.flatMap { $0 }
        var counts = TimingDiagnostics.Warning.allCases.compactMap { warning -> String? in
            let count = rowWarnings.count { $0 == warning }
            return count > 0 ? "\(warning.label): \(count)" : nil
        }
        let ratios = document.matchedRatioDiagnosticTallies().values.reduce(0) { $0 + $1.flagged }
        if ratios > 0 { counts.append("\(MatchedRatioDiagnostics.warningLabel): \(ratios)") }
        guard !counts.isEmpty else { return }
        let hint = view == .compact
            ? "Use --detailed or inspect sample order and residuals with criterion plot."
            : "Inspect sample order and residuals with criterion plot."
        emit("warning: within-worker timing diagnostics (\(counts.joined(separator: " · "))). " + hint)
    }

    static func label(_ name: String, at index: Int, names: [String]) -> String {
        names.filter { $0 == name }.count > 1 ? "\(name) [occurrence \(index + 1)]" : name
    }

    static func render(
        benchmarks: [BenchmarkRecord],
        comparisons: [BenchmarkComparisonRecord],
        estimates: [BenchmarkComparisonEstimate],
        view: BenchmarkArguments.View,
        nameWidth: Int,
        label: (UUID) -> String
    ) -> String {
        func number(_ value: Double, _ decimals: Int = 3) -> String {
            String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), value)
        }

        var rows: [String] = []
        for entry in benchmarks {
            let name = label(entry.id)
            let prefix = view == .compact
                ? name + String(repeating: " ", count: max(0, nameWidth - name.count) + 2)
                : "  time          "
            guard let result = entry.result else {
                if case let .unsupported(reason) = entry.outcome {
                    rows.append(
                        view == .compact ? "\(prefix)unsupported: \(reason)" : "\(name)\n  unsupported   \(reason)\n"
                    )
                }
                continue
            }
            if view == .detailed {
                rows.append(name)
            }
            let estimate = result.estimate
            let diagnostics = result.timingDiagnostics
            if let ns = estimate.nanosecondsPerOperation {
                let duration = DurationFormat(ns, interval: estimate.interval)
                let time = duration.estimate(ns)
                let padding = view == .compact ? String(repeating: " ", count: max(0, 9 - time.count)) : ""
                var row = "\(prefix)\(padding)\(time) \(duration.unit)/op"
                switch estimate.interval {
                case let .available(lower, upper, _):
                    row += " (95% CI \(duration(lower))–\(duration(upper)), "
                        + "±\(number(100 * (upper - lower) / 2 / ns, 1))%)"
                case let .unavailable(reason, _):
                    row += " (CI unavailable: \(reason.rawValue))"
                }
                rows.append(row + warningSuffix(diagnostics?.warnings.map(\.label) ?? []))
            } else if let reason = estimate.unavailableReason {
                rows.append("\(prefix)timing unavailable (\(reason.rawValue))")
            }
            if view == .detailed {
                let rates = result.workloadTimingRates
                if !rates.isEmpty {
                    rows.append("  workload      " + rates.joined(separator: " · "))
                }
                let statistics = result.statistics
                if let fit = statistics.regression.fit {
                    let rSquared = fit.rSquared.map {
                        String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), $0)
                    } ?? "unavailable"
                    let intercept = DurationFormat(fit.interceptNanoseconds)
                    rows.append(
                        "  fit           R² \(rSquared); "
                            + "intercept \(intercept(fit.interceptNanoseconds)) \(intercept.unit)"
                    )
                } else {
                    rows.append("  fit           unavailable")
                }
                let summary = statistics.descriptive
                let batch = DurationFormat(summary.median)
                rows.append(
                    "  batch \(batch.unit)/op   median \(batch(summary.median)); "
                        + "p10–p90 \(batch(summary.p10))–\(batch(summary.p90))"
                )
                let deviation = summary.standardDeviation.map { batch($0) } ?? "unavailable"
                rows.append("                mean \(batch(summary.mean)); std dev \(deviation)")
                let levels = Set(result.samples.map(\.iterations)).count
                rows.append("  collection    \(summary.count) samples; \(levels) iteration levels")
                if let diagnostics {
                    for (index, detail) in diagnostics.details.enumerated() {
                        rows.append((index == 0 ? "  diagnostics   " : "                ") + detail)
                    }
                    if statistics.diagnostics == nil { rows.append("                recomputed from raw batches") }
                }
                rows.append("")
            }
        }

        for estimate in estimates {
            let comparison = comparisons.first { $0.id == estimate.comparisonID }!
            let pair = "\(label(estimate.contenderID)) vs \(label(comparison.baselineID))"
            let diagnostics = estimate.resolvedDiagnostics(
                baseline: benchmarks.first { $0.id == comparison.baselineID }?.result,
                contender: benchmarks.first { $0.id == estimate.contenderID }?.result
            )
            let warning = diagnostics?.ratioShifted == true ? warningSuffix([MatchedRatioDiagnostics.warningLabel]) : ""
            switch estimate.estimate {
            case let .available(median, lower, upper, rounds, _):
                // Baseline time ÷ contender time; above one favours the contender.
                let ratio = RatioFormat(lower: lower, upper: upper)
                // A slowdown reads as the reciprocal factor, so its precision comes from the reciprocal interval.
                let slowdown = RatioFormat(lower: 1 / upper, upper: 1 / lower)
                let reading = if lower <= 1, upper >= 1 {
                    "no detectable difference"
                } else if lower > 1 {
                    "contender \(ratio.estimate(median))× faster"
                } else {
                    "contender \(slowdown.estimate(1 / median))× slower"
                }
                rows.append(
                    "\(comparison.name): \(pair): \(ratio.estimate(median))× "
                        + "(95% CI \(ratio(lower))–\(ratio(upper)); "
                        + "\(rounds) rounds), \(reading)\(warning)"
                )
                if view == .detailed, let diagnostics {
                    let source = estimate.diagnostics == nil ? " (recomputed from raw rounds)" : ""
                    rows.append("  diagnostics   " + diagnostics.detail + source)
                }
            case let .unavailable(reason):
                rows.append("\(comparison.name): \(pair): comparison unavailable (\(reason))")
            }
        }

        return rows.joined(separator: "\n")
    }
}
