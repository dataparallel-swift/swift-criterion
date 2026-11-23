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

/// A validated standalone result or result bundle, with its original bytes for download.
public struct BenchmarkReportSource: Sendable {
    /// Display label only; never interpreted as a URL or HTML.
    public let name: String
    let data: Data
    package let timing: BenchmarkDocument?
    let memory: MemoryDocument?

    /// Validates a timing document, memory document or bundle, retaining exact input.
    /// A bundle must contain one valid document of each kind. Unknown kinds,
    /// unsupported versions and inconsistent evidence throw.
    public init(name: String, data: Data) throws {
        try reportLabel(name)
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: data)
        switch header.kind {
        case nil:
            timing = try decoder.decode(BenchmarkDocument.self, from: data)
            memory = nil
        case "criterion-memory":
            timing = nil
            memory = try MemoryDocument.decode(data)
        case "criterion-bundle":
            let bundle = try decoder.decode(BundlePayload.self, from: data)
            timing = bundle.timing
            memory = bundle.memory
        case let kind?:
            throw BenchmarkPlotError("unknown report document kind: \(kind)")
        }
        self.name = name
        self.data = data
    }

    package static func read(from path: URL) throws -> Self {
        do {
            return try Self(name: path.lastPathComponent, data: Data(contentsOf: path))
        } catch {
            throw BenchmarkPlotError("\(path.path): \(error)")
        }
    }

    var isBundle: Bool {
        timing != nil && memory != nil
    }

    package var needsRenderer: Bool {
        timing?.benchmarks.contains { $0.result != nil } ?? false
    }

    private struct Header: Decodable { let kind: String? }

    private struct BundlePayload: Decodable {
        let timing: BenchmarkDocument
        let memory: MemoryDocument

        enum CodingKeys: CodingKey { case schemaVersion, timing, memory }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let version = try container.decode(Int.self, forKey: .schemaVersion)
            guard version == 1 else {
                throw BenchmarkPlotError("unsupported result bundle schema version: \(version)")
            }

            do {
                guard try container.decode(Header.self, forKey: .timing).kind == nil else {
                    throw BenchmarkPlotError("expected a standalone timing document")
                }
                timing = try container.decode(BenchmarkDocument.self, forKey: .timing)
            } catch {
                throw BenchmarkPlotError("invalid timing document in result bundle: \(error)")
            }
            do {
                memory = try container.decode(MemoryDocument.self, forKey: .memory)
            } catch {
                throw BenchmarkPlotError("invalid memory document in result bundle: \(error)")
            }
        }
    }
}

/// Selects shared measurement kinds and evaluates each using its own comparison rules.
package struct SavedRunComparison {
    package enum Section {
        case timing(BenchmarkDocument, BenchmarkDocument, BenchmarkRunComparison)
        case memory(MemoryDocument, MemoryDocument, MemoryRunComparison)

        var kind: String {
            switch self {
            case .timing: "timing"
            case .memory: "memory"
            }
        }

        package var explanation: String {
            switch self {
            case .timing: runComparisonExplanation
            case .memory: memoryComparisonExplanation
            }
        }
    }

    package let sections: [Section]
    package let missingEvidence: String?

    package init(baseline: BenchmarkReportSource, candidate: BenchmarkReportSource) throws {
        var sections: [Section] = []
        if let a = baseline.timing, let b = candidate.timing {
            try sections.append(.timing(a, b, BenchmarkRunComparison(baseline: a, candidate: b)))
        }
        if let a = baseline.memory, let b = candidate.memory {
            try sections.append(.memory(a, b, MemoryRunComparison(baseline: a, candidate: b)))
        }
        guard !sections.isEmpty else {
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
