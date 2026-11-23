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
import CriterionReporting
import Foundation

private struct CompareCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "criterion-compare",
        abstract: "Compare saved timing and memory runs by exact benchmark name.",
        discussion: """
        Inputs can be standalone results or timing/memory bundles. Each shared
        measurement kind is compared with its own provenance warnings.
        """
    )

    @Argument(help: .init("Baseline results.", valueName: "baseline.json"), completion: .file(extensions: ["json"]))
    var baseline: String

    @Argument(help: .init("Candidate results.", valueName: "candidate.json"), completion: .file(extensions: ["json"]))
    var candidate: String

    func validate() throws {
        guard !baseline.isEmpty, !candidate.isEmpty else { throw ValidationError("Provide two nonempty input paths.") }
    }

    func run() throws {
        do {
            try compareRuns(baseline: baseline, candidate: candidate)
        } catch {
            let message = "criterion-compare: " + terminalText(String(describing: error))
            FileHandle.standardError.write(Data((message + "\n").utf8))
            throw ExitCode.failure
        }
    }
}

private func terminalText(_ text: String) -> String {
    text.unicodeScalars.map { scalar in
        CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
            ? scalar.escaped(asASCII: true)
            : String(scalar)
    }.joined()
}

private func printTable(_ comparison: BenchmarkRunComparison) {
    let headers = ["Benchmark", "Baseline time/op", "Candidate time/op", "Speedup", "95% CI", "Notes"]
    let rows = comparison.rows.map { row in
        [
            terminalText(row.name),
            row.baselineText,
            row.candidateText,
            row.ratioText,
            row.intervalText,
            terminalText(([row.reading] + row.notices.map { "Warning: " + $0.text }).joined(separator: " · ")),
        ]
    }
    printTable(headers, rows, notesColumn: true)
}

private func printTable(_ headers: [String], _ rows: [[String]], notesColumn: Bool = false) {
    let padded = notesColumn ? Array(headers.indices.dropLast()) : Array(headers.indices)
    let widths = padded.map { column in
        rows.reduce(headers[column].count) { max($0, $1[column].count) }
    }
    for cells in [headers] + rows {
        let columns = widths.enumerated().map { column, width in
            let text = cells[column]
            let padding = String(repeating: " ", count: width - text.count)
            return column == 0 ? text + padding : padding + text
        }
        let suffix = notesColumn && cells.last != "" ? [cells[cells.count - 1]] : []
        print((columns + suffix).joined(separator: "  "))
    }
}

private func compareRuns(baseline baselinePath: String, candidate candidatePath: String) throws {
    let baseline = try BenchmarkReportSource.read(from: URL(fileURLWithPath: baselinePath))
    let candidate = try BenchmarkReportSource.read(from: URL(fileURLWithPath: candidatePath))
    let comparison = try SavedRunComparison(baseline: baseline, candidate: candidate)
    if let missing = comparison.missingEvidence {
        print("Warning: " + missing)
        print()
    }
    for (index, section) in comparison.sections.enumerated() {
        if index > 0 { print() }
        print(section.explanation)
        if index == 0 {
            print("Baseline: " + terminalText(baselinePath))
            print("Candidate: " + terminalText(candidatePath))
        }
        switch section {
        case let .timing(_, _, timing):
            printNotices(timing.notices)
            printTable(timing)
        case let .memory(a, b, memory):
            printNotices(memory.notices)
            if a.status == .incomplete || b.status == .incomplete {
                print("Run status: baseline \(a.status.rawValue) · candidate \(b.status.rawValue)")
                print()
            }
            for row in memory.rows {
                print(terminalText(row.name))
                for note in row.notes {
                    print("  " + terminalText(note))
                }
                if !row.metrics.isEmpty {
                    printTable(["Metric", "Baseline", "Candidate", "Change"], row.metrics.map {
                        [$0.name, $0.baseline, $0.candidate, $0.delta]
                    })
                }
                print()
            }
        }
    }
}

private func printNotices(_ notices: [BenchmarkRunComparison.Notice]) {
    // Warnings belong to the comparison, so they stay in order with it on standard output.
    for notice in notices {
        print((notice.isWarning ? "Warning: " : "") + terminalText(notice.text))
    }
    print()
}

CompareCommand.main()
