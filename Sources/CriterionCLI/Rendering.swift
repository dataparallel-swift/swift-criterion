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
        func number(_ value: Double) -> String {
            String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        let records = Dictionary(uniqueKeysWithValues: document.benchmarks.map { ($0.id, $0) })
        func label(_ id: UUID) -> String {
            let record = records[id]!
            if document.benchmarks.filter({ $0.name == record.name }).count > 1 {
                return "\(record.name) [occurrence \(document.benchmarks.firstIndex(where: { $0.id == id })! + 1)]"
            }
            return record.name
        }
        var rows: [String] = []
        for entry in document.benchmarks {
            guard let result = entry.result else {
                if case let .unsupported(reason) = entry.outcome {
                    rows.append("\(label(entry.id)): unsupported (\(reason))")
                }
                continue
            }
            switch result.statistics.regression {
            case let .available(fit):
                var row = "\(label(entry.id)): \(number(fit.slopeNanoseconds)) ns/op"
                switch result.statistics.slopeBootstrap {
                case let .available(lower, upper, _):
                    row += " (95% CI \(number(lower))…\(number(upper)))"
                case let .unavailable(reason, _):
                    row += " (CI unavailable: \(reason.rawValue))"
                }
                rows.append(row)
            case let .unavailable(reason, _):
                rows.append("\(label(entry.id)): timing unavailable (\(reason.rawValue))")
            }
        }
        for estimate in document.comparisonEstimates {
            let comparison = document.comparisons.first { $0.id == estimate.comparisonID }!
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
