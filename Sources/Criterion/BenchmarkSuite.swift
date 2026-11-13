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

/// Explicit request for matched rounds. Members are definitions, not names to
/// resolve. Every placement executes independently, including repeated values.
/// The caller owns whether members perform meaningfully comparable work.
public struct BenchmarkComparison {
    public let name: String
    public let baseline: Benchmark
    public let contenders: [Benchmark]
    public let description: String?
    public let orderSeed: UInt64

    public init(
        _ name: String = "comparison",
        description: String? = nil,
        baseline: Benchmark,
        contenders: [Benchmark],
        orderSeed: UInt64 = 0xD1B5_4A32_D192_ED03
    ) {
        self.name = name
        self.baseline = baseline
        self.contenders = contenders
        self.description = description
        self.orderSeed = orderSeed
    }

    var members: [Benchmark] {
        [baseline] + contenders
    }
}

/// Optional suite container. Arrays suffice for ordinary library/CLI execution.
/// Names are labels, not identities: repeated definitions/names are executed as
/// declared without deduplication or warnings. Groups qualify labels only.
public struct BenchmarkSuite {
    public let benchmarks: [Benchmark]
    public let comparisons: [BenchmarkComparison]

    /// Validates nonblank labels/reasons, nonempty suites and comparisons with
    /// at least one contender. Throws BenchmarkError for invalid definitions.
    /// Does not run setup or judge workload equivalence.
    public init(
        benchmarks: [Benchmark] = [],
        groups: [BenchmarkGroup] = [],
        comparisons: [BenchmarkComparison] = []
    ) throws {
        self.benchmarks = try benchmarks + groups.flatMap { try BenchmarkRunner.qualified($0) }
        self.comparisons = comparisons

        guard !self.benchmarks.isEmpty || !comparisons.isEmpty else {
            throw BenchmarkError.invalidDefinition("empty suite")
        }
        for comparison in comparisons {
            try validateBenchmarkName(comparison.name, field: "comparison name")
            guard !comparison.contenders.isEmpty else {
                throw BenchmarkError.invalidDefinition(
                    "comparison \(String(reflecting: comparison.name)) requires a contender"
                )
            }
        }
        for benchmark in self.benchmarks + comparisons.flatMap(\.members) {
            try validateBenchmarkDefinition(benchmark)
        }
    }

    /// Flattened labels for selection/listing. Repeated labels are retained.
    public var definitions: [Benchmark] {
        benchmarks + comparisons.flatMap { comparison in
            comparison.members.map { $0.qualified(comparison.name) }
        }
    }

    func selection(matching: (String) -> Bool) throws -> SuiteSelection {
        var units: [SuiteUnit] = []
        for benchmark in benchmarks where matching(benchmark.name) {
            units.append(.individual(.init(benchmark)))
        }
        for comparison in comparisons {
            let entries = comparison.members.map { SuiteEntry($0.qualified(comparison.name)) }
            let selected = entries.filter { matching($0.benchmark.name) }
            if selected.count == entries.count {
                units.append(.comparison(comparison, entries))
            } else {
                units += selected.map(SuiteUnit.individual)
            }
        }

        let entries = units.flatMap { unit -> [SuiteEntry] in
            switch unit {
            case let .individual(entry): [entry]
            case let .comparison(_, entries): entries
            }
        }
        guard !entries.isEmpty else { throw BenchmarkError.noBenchmarksSelected }
        return .init(entries: entries, units: units)
    }
}

extension Benchmark {
    func qualified(_ prefix: String) -> Self {
        Self(
            name: "\(prefix)/\(name)",
            description: description,
            unsupportedReason: unsupportedReason,
            body: body
        )
    }
}

struct SuiteEntry {
    let id = UUID()
    let benchmark: Benchmark

    init(_ benchmark: Benchmark) {
        self.benchmark = benchmark
    }

    var name: String {
        benchmark.name
    }
}

struct SuiteSelection {
    let entries: [SuiteEntry]
    let units: [SuiteUnit]
}

enum SuiteUnit {
    case individual(SuiteEntry)
    case comparison(BenchmarkComparison, [SuiteEntry])
}

/// Complete returned evidence. Occurrence IDs distinguish repeated labels.
public struct BenchmarkSuiteResult: Sendable {
    public let identity: BenchmarkRunIdentity
    public let benchmarks: [BenchmarkRecord]
    public let executionOrder: [BenchmarkExecutionReference]
    public let comparisons: [BenchmarkComparisonRecord]

    public func document(provenance: BenchmarkProvenance) throws -> BenchmarkDocument {
        try requireDocument(provenance.identity == identity, "suite provenance identity mismatch")
        return try .init(
            provenance: provenance,
            benchmarks: benchmarks,
            executionOrder: executionOrder,
            comparisons: comparisons
        )
    }
}

struct SuiteEvidence {
    let identity = BenchmarkRunIdentity()
    var records: [UUID: BenchmarkRecord] = [:]
    var order: [BenchmarkExecutionReference] = []
    var comparisons: [BenchmarkComparisonRecord] = []

    mutating func append(_ result: BenchmarkResult) throws {
        records[result.id] = try .init(result: result)
    }

    mutating func appendIndividual(_ result: BenchmarkResult) throws {
        try append(result)
        order += result.samples.indices.map { .init(benchmarkID: result.id, sampleIndex: $0) }
    }

    mutating func unsupported(_ entry: SuiteEntry) throws {
        records[entry.id] = try .init(
            id: entry.id,
            unsupported: entry.name,
            description: entry.benchmark.description,
            reason: entry.benchmark.unsupportedReason!
        )
    }

    func finish(_ selection: SuiteSelection) -> BenchmarkSuiteResult {
        BenchmarkSuiteResult(
            identity: identity,
            benchmarks: selection.entries.map { records[$0.id]! },
            executionOrder: order,
            comparisons: comparisons
        )
    }
}
