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

private struct TimingDocument: Decodable {
    struct Benchmark: Decodable {
        var name: String
        var outcome: Outcome
    }

    struct Outcome: Decodable {
        var result: Result
    }

    struct Result: Decodable {
        struct Identity: Decodable {
            var processID: UUID
        }

        struct Statistics: Decodable {
            struct Regression: Decodable {
                struct Fit: Decodable {
                    var slopeNanoseconds: Double
                }

                var status: String
                var fit: Fit
            }

            var regression: Regression
        }

        var identity: Identity
        var statistics: Statistics
    }

    var benchmarks: [Benchmark]
}

private struct MemoryDocument: Decodable {
    struct Record: Decodable {
        var result: Result
    }

    struct Result: Decodable {
        struct Configuration: Decodable {
            var operations: Int
            var warmup: Int
        }

        var name: String
        var configuration: Configuration
        var allocationEvents: String
        var requestedBytes: String
    }

    var status: String
    var records: [Record]
}

private struct EvidenceError: LocalizedError {
    let file: URL
    let explanation: String

    var errorDescription: String? {
        "\(file.lastPathComponent): \(explanation)"
    }
}

private func decode<T: Decodable>(_ type: T.Type, at file: URL) throws -> T {
    do {
        return try JSONDecoder().decode(type, from: Data(contentsOf: file))
    } catch {
        throw EvidenceError(file: file, explanation: String(describing: error))
    }
}

private func timing(at file: URL, names: [String], target: String) throws -> TimingDocument.Result {
    let document = try decode(TimingDocument.self, at: file)
    guard document.benchmarks.map(\.name) == names,
          let result = document.benchmarks.first(where: { $0.name == target })?.outcome.result,
          result.statistics.regression.status == "available",
          result.statistics.regression.fit.slopeNanoseconds > 0
    else {
        throw EvidenceError(file: file, explanation: "unexpected selection, order or unusable timing fit")
    }
    return result
}

private func ns(_ time: Double) -> String {
    String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), time)
}

private func timingRow(_ name: String, _ times: [Double]) -> String {
    let sorted = times.sorted()
    let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    return "| \(name) | \(ns(median)) | \(ns(sorted[0]))–\(ns(sorted[sorted.count - 1])) |"
}

func summarize(_ root: URL, repetitions: Int) throws {
    let churn = "order/churn"
    let predecessor = "order/predecessor"
    let orders: [(String, [String])] = [
        ("alone", [churn]),
        ("first", [churn, predecessor]),
        ("after", [predecessor, churn]),
    ]
    let trials = 1 ... repetitions
    var report = [
        "# Focused fidelity canaries",
        "",
        "## Suite order",
        "",
        "| Churn position | Median ns/op | Process range ns/op | Shared worker |",
        "| --- | ---: | ---: | ---: |",
    ]
    for (position, names) in orders {
        var times: [Double] = []
        var sharedWorkers = 0
        for trial in trials {
            let file = root.appending(path: "trial-\(trial)/order-\(position).json")
            let result = try timing(at: file, names: names, target: churn)
            times.append(result.statistics.regression.fit.slopeNanoseconds)
            if names.contains(predecessor) {
                let other = try timing(at: file, names: names, target: predecessor)
                sharedWorkers += result.identity.processID == other.identity.processID ? 1 : 0
            }
        }
        let shared = position == "alone" ? "—" : "\(sharedWorkers)/\(repetitions)"
        report.append("\(timingRow(position, times)) \(shared) |")
    }

    report += [
        "",
        "## Inlinable operations",
        "",
        "| Operation and path | Median ns/op | Process range ns/op |",
        "| --- | ---: | ---: |",
    ]
    for operation in ["scalar", "array"] {
        for path in ["plain", "linked-plain", "closure", "concrete"] {
            let times = try trials.map { trial in
                let directory = root.appending(path: "trial-\(trial)")
                if path == "plain" || path == "linked-plain" {
                    let file = directory.appending(path: "\(operation)-\(path).txt")
                    let text = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let time = Double(text), time.isFinite, time > 0 else {
                        throw EvidenceError(file: file, explanation: "expected a positive fixed-work time")
                    }
                    return time
                }
                let name = "inline/\(operation)/\(path)"
                let file = directory.appending(path: "\(operation)-\(path).json")
                return try timing(at: file, names: [name], target: name).statistics.regression.fit.slopeNanoseconds
            }
            report.append(timingRow("\(operation)/\(path)", times))
        }
    }

    report += [
        "",
        "## Allocation totals",
        "",
        "| Control | Operations | Events | Expected events | Requested bytes | Expected bytes |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for (control, name, events, bytes) in [
        ("zero", "control/dot-8192", 0, 0),
        ("known", "alloc/bytes-64-live-1", 1000, 64000),
    ] {
        for count in [1, 10, 1000] {
            let file = root.appending(path: "memory-\(control)-\(count).json")
            let document = try decode(MemoryDocument.self, at: file)
            guard document.status == "complete",
                  document.records.count == 1,
                  let result = document.records.first?.result,
                  result.name == name,
                  result.configuration.operations == count,
                  result.configuration.warmup == 1,
                  UInt64(result.allocationEvents) != nil,
                  UInt64(result.requestedBytes) != nil
            else {
                throw EvidenceError(file: file, explanation: "unexpected configuration or incomplete memory result")
            }
            report.append(
                "| \(control) | \(count) | \(result.allocationEvents) | \(events * count) | "
                    + "\(result.requestedBytes) | \(bytes * count) |"
            )
        }
    }
    print(report.joined(separator: "\n"))
}
