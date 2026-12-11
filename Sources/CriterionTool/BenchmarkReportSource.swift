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

/// Validated saved evidence, with its original bytes for download.
struct BenchmarkReportSource: Sendable {
    /// Display label only; never interpreted as a URL or HTML.
    let name: String
    let data: Data
    let timing: BenchmarkDocument?
    let memory: MemoryDocument?
    let diagnostics: [BenchmarkDiagnosticDocument]
    let timingRecovery: BenchmarkTimingRecovery?

    /// Validates a standalone document, a bundle or timing recovery evidence.
    /// Unknown kinds, unsupported versions and inconsistent evidence throw.
    init(name: String, data: Data) throws {
        try reportLabel(name)
        let decoder = JSONDecoder()
        let header = try decoder.decode(BenchmarkResultFile.Header.self, from: data)
        switch header.kind {
        case BenchmarkDiagnosticDocument.documentKind:
            diagnostics = try [decoder.decode(BenchmarkDiagnosticDocument.self, from: data)]
            timingRecovery = nil
            timing = nil
            memory = nil
        case BenchmarkDiagnosticBundle.documentKind:
            diagnostics = try decoder.decode(BenchmarkDiagnosticBundle.self, from: data).profiles
            timingRecovery = nil
            timing = nil
            memory = nil
        case BenchmarkTimingRecovery.documentKind:
            diagnostics = []
            let recovery = try decoder.decode(BenchmarkTimingRecovery.self, from: data)
            timingRecovery = recovery
            timing = recovery.evidence
            memory = nil
        default:
            diagnostics = []
            timingRecovery = nil
            do {
                switch try BenchmarkResultFile.decode(data, header: header) {
                case let .timing(document):
                    timing = document
                    memory = nil
                case let .memory(document):
                    timing = nil
                    memory = document
                case let .bundle(bundle):
                    timing = bundle.timing
                    memory = bundle.memory
                }
            } catch {
                throw BenchmarkPlotError(String(describing: error))
            }
        }
        self.name = name
        self.data = data
    }

    static func read(from path: URL) throws -> Self {
        do {
            return try Self(name: path.lastPathComponent, data: Data(contentsOf: path))
        } catch {
            throw BenchmarkPlotError("\(path.path): \(error)")
        }
    }

    var isBundle: Bool {
        (timing != nil && memory != nil) || diagnostics.count > 1
    }

    var needsRenderer: Bool {
        timing?.benchmarks.contains { $0.result != nil } ?? false
    }
}

/// Selects shared measurement kinds and evaluates each using its own comparison rules.
struct SavedRunComparison {
    enum Section {
        case timing(BenchmarkDocument, BenchmarkDocument, BenchmarkRunComparison)
        case memory(MemoryDocument, MemoryDocument, MemoryRunComparison)

        var kind: String {
            switch self {
            case .timing: "timing"
            case .memory: "memory"
            }
        }

        var explanation: String {
            switch self {
            case .timing: runComparisonExplanation
            case .memory: memoryComparisonExplanation
            }
        }
    }

    let sections: [Section]
    let missingEvidence: String?

    init(
        baseline: BenchmarkReportSource, candidate: BenchmarkReportSource,
        allowMissingEvidence: Bool = false, timingGate: Bool = false
    ) throws {
        if let source = [baseline, candidate].first(where: { $0.timingRecovery != nil }) {
            throw BenchmarkPlotError("\(source.name): saved-run comparison requires complete timing results")
        }
        var sections: [Section] = []
        if let a = baseline.timing, let b = candidate.timing {
            try sections.append(.timing(a, b, BenchmarkRunComparison(baseline: a, candidate: b, timingGate: timingGate)))
        }
        if let a = baseline.memory, let b = candidate.memory {
            try sections.append(.memory(a, b, MemoryRunComparison(baseline: a, candidate: b)))
        }
        guard allowMissingEvidence || !sections.isEmpty else {
            throw BenchmarkPlotError(
                "baseline and candidate share no measurement kind; provide timing or memory evidence on both sides"
            )
        }
        self.sections = sections

        missingEvidence = [
            Self.missing("timing", baseline: baseline.timing != nil, candidate: candidate.timing != nil),
            Self.missing("memory", baseline: baseline.memory != nil, candidate: candidate.memory != nil),
        ].compactMap { $0 }.first
    }

    private static func missing(_ kind: String, baseline: Bool, candidate: Bool) -> String? {
        guard baseline != candidate else { return nil }
        let side = baseline ? "candidate" : "baseline"
        return "Skipped \(kind) comparison because the \(side) has no \(kind) evidence."
    }
}
