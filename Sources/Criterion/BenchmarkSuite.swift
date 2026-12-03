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

/// A baseline and contenders to measure together in matched rounds.
///
/// Each member is a definition, so no name lookup is required. Reusing a definition
/// requests another independent run. The caller decides whether the work is
/// meaningfully comparable. See <doc:ComparingBenchmarks>.
public struct BenchmarkComparison {
    /// The display name of the comparison.
    public let name: String
    /// The reference implementation for each within-round ratio.
    public let baseline: Benchmark
    /// The implementations compared with the baseline.
    public let contenders: [Benchmark]
    /// An optional description of the work being compared.
    public let description: String?
    /// The seed used to shuffle members within each comparison round.
    public let orderSeed: UInt64

    /// Creates a comparison definition without preparing its members.
    ///
    /// The suite initializer validates the definition. The caller decides whether
    /// its members perform meaningfully comparable work.
    ///
    /// - Parameters:
    ///   - name: A comparison label containing non-whitespace text.
    ///   - description: An optional description of the work being compared.
    ///   - baseline: The reference benchmark for within-round ratios.
    ///   - contenders: At least one benchmark to compare with the baseline.
    ///   - orderSeed: The deterministic seed for shuffling member order.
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

/// An independent benchmark or a whole comparison: the unit of collection order.
package enum BenchmarkCollectionUnit {
    case independent(Benchmark)
    case comparison(BenchmarkComparison)

    /// The benchmark or comparison label.
    package var name: String {
        switch self {
        case let .independent(benchmark): benchmark.name
        case let .comparison(comparison): comparison.name
        }
    }

    /// Member definitions, with comparison members qualified by the comparison name.
    package var definitions: [Benchmark] {
        switch self {
        case let .independent(benchmark): [benchmark]
        case let .comparison(comparison): comparison.members.map { $0.qualified(comparison.name) }
        }
    }
}

/// A collection of independent benchmarks, groups and explicit comparisons.
///
/// Arrays suffice for independent execution. A suite additionally requests matched
/// comparisons and retains unsupported records. Names are labels, so repeated
/// definitions run as declared without deduplication or warnings.
public struct BenchmarkSuite {
    /// Independent benchmark definitions in declaration order.
    public let benchmarks: [Benchmark]
    /// Explicit comparisons, each owning its member definitions.
    public let comparisons: [BenchmarkComparison]

    /// Creates and validates a suite without running setup.
    ///
    /// This checks labels and structure, but does not judge workload equivalence.
    /// Definitions run in array order, followed by group members, then comparisons.
    ///
    /// - Parameters:
    ///   - benchmarks: Independent benchmark definitions.
    ///   - groups: Independent definitions with names prefixed by their group name.
    ///   - comparisons: Baselines and contenders to collect in matched rounds.
    /// - Throws: ``BenchmarkError`` for an empty suite, blank labels or unsupported
    ///   reasons, invalid workload counts, or a comparison without contenders.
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

    /// The definitions in selection order, with group and comparison name prefixes.
    ///
    /// Repeated definitions and labels are retained; setup remains deferred.
    public var definitions: [Benchmark] {
        collectionUnits.flatMap(\.definitions)
    }

    /// Independent benchmarks followed by comparisons, in the order runners collect them.
    package var collectionUnits: [BenchmarkCollectionUnit] {
        benchmarks.map(BenchmarkCollectionUnit.independent) + comparisons.map(BenchmarkCollectionUnit.comparison)
    }

    /// Creates a suite from units taken in collection order, such as a selection.
    package init(units: [BenchmarkCollectionUnit]) throws {
        var benchmarks: [Benchmark] = []
        var comparisons: [BenchmarkComparison] = []
        for unit in units {
            switch unit {
            case let .independent(benchmark): benchmarks.append(benchmark)
            case let .comparison(comparison): comparisons.append(comparison)
            }
        }
        try self.init(benchmarks: benchmarks, comparisons: comparisons)
    }

    func selection(matching: (String) -> Bool) throws -> SuiteSelection {
        var units: [SuiteUnit] = []
        for unit in collectionUnits {
            let entries = unit.definitions.map(SuiteEntry.init)
            let selected = entries.filter { matching($0.benchmark.name) }
            switch unit {
            case let .comparison(comparison) where selected.count == entries.count:
                units.append(.comparison(comparison, entries))
            default:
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
            comparisonKey: comparisonKey,
            workload: workload,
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

/// Complete evidence returned by a successful suite run.
///
/// Result IDs distinguish separate executions even when display names repeat.
/// See <doc:DefinitionsAndLifecycle> for the definition-to-occurrence model.
public struct BenchmarkSuiteResult: Sendable {
    /// The identity shared by all results from this collection.
    public let identity: BenchmarkRunIdentity
    /// Measured and unsupported records in declaration order.
    public let benchmarks: [BenchmarkRecord]
    /// The actual order of measured batches across the suite.
    public let executionOrder: [BenchmarkExecutionReference]
    /// Explicit comparisons, each owning its member definitions.
    public let comparisons: [BenchmarkComparisonRecord]

    /// Builds a validated document from this suite's evidence.
    ///
    /// - Parameter provenance: Build and environment evidence with this run's identity.
    /// - Returns: A document including comparison estimates derived from raw rounds.
    /// - Throws: ``BenchmarkDocumentError`` if provenance or evidence is inconsistent.
    public func document(provenance: BenchmarkProvenance) throws -> BenchmarkDocument {
        try document(provenance: provenance, timingEnvironment: nil)
    }

    package func document(
        provenance: BenchmarkProvenance,
        timingEnvironment: [TimingEnvironment]?
    ) throws -> BenchmarkDocument {
        try requireDocument(provenance.identity == identity, "suite provenance identity mismatch")
        return try .init(
            provenance: provenance,
            benchmarks: benchmarks,
            executionOrder: executionOrder,
            comparisons: comparisons,
            timingEnvironment: timingEnvironment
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
            comparisonKey: entry.benchmark.comparisonKey,
            workload: entry.benchmark.workload,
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
