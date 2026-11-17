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

extension BenchmarkCommand {
    static func render(_ document: BenchmarkDocument) -> String {
        let names = document.benchmarks.map(\.name)
        let labels = Dictionary(uniqueKeysWithValues: document.benchmarks.enumerated().map {
            ($1.id, label($1.name, at: $0, names: names))
        })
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
                label: { labels[$0]! }
            ))
        }

        return blocks.joined(separator: "\n")
    }

    static func label(_ name: String, at index: Int, names: [String]) -> String {
        names.filter { $0 == name }.count > 1 ? "\(name) [occurrence \(index + 1)]" : name
    }

    static func render(
        benchmarks: [BenchmarkRecord],
        comparisons: [BenchmarkComparisonRecord],
        estimates: [BenchmarkComparisonEstimate],
        label: (UUID) -> String
    ) -> String {
        func number(_ value: Double) -> String {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        }

        var rows: [String] = []
        for entry in benchmarks {
            guard let result = entry.result else {
                if case let .unsupported(reason) = entry.outcome {
                    rows.append("\(label(entry.id)): unsupported (\(reason))")
                }
                continue
            }
            let estimate = result.estimate
            if let ns = estimate.nanosecondsPerOperation {
                var row = "\(label(entry.id)): \(number(ns)) ns/op"
                switch estimate.interval {
                case let .available(lower, upper, _):
                    row += " (95% CI \(number(lower))…\(number(upper)))"
                case let .unavailable(reason, _):
                    row += " (CI unavailable: \(reason.rawValue))"
                }
                rows.append(row)
            } else if let reason = estimate.unavailableReason {
                rows.append("\(label(entry.id)): timing unavailable (\(reason.rawValue))")
            }
        }

        for estimate in estimates {
            let comparison = comparisons.first { $0.id == estimate.comparisonID }!
            switch estimate.estimate {
            case let .available(median, lower, upper, rounds, _):
                rows.append(
                    "\(comparison.name): \(label(comparison.baselineID))/\(label(estimate.contenderID)) \(number(median))× (95% CI \(number(lower))…\(number(upper)); \(rounds) rounds)"
                )
            case let .unavailable(reason):
                rows.append("\(comparison.name): \(label(estimate.contenderID)) comparison unavailable (\(reason))")
            }
        }

        return rows.joined(separator: "\n")
    }
}
