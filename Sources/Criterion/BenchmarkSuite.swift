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

/// A deferred benchmark and its workload contract, or an unsupported case.
public struct BenchmarkCase {
    public let name: String
    public let contract: BenchmarkContract
    let benchmark: Benchmark?
    public let unsupportedReason: String?

    /// Requires a nonblank name and matching execution mode. Does not run setup.
    public init(_ benchmark: Benchmark, contract: BenchmarkContract) throws {
        try requireText(benchmark.name, "benchmark name")
        try requireDocument(benchmark.execution == contract.execution, "execution contract mismatch")
        name = benchmark.name; self.contract = contract; self.benchmark = benchmark; unsupportedReason = nil
    }

    /// An unsupported backend is listed and reported without executing work.
    public init(unsupported name: String, contract: BenchmarkContract, reason: String) throws {
        try requireText(name, "benchmark name"); try requireText(reason, "unsupported reason")
        self.name = name; self.contract = contract; benchmark = nil; unsupportedReason = reason
    }

    /// Qualifies names as `group/case`. This is organization, without pairing.
    public static func group(_ name: String, cases: [Self]) throws -> [Self] {
        try requireText(name, "group name")
        return try cases.map { entry in
            if let benchmark = entry.benchmark {
                return try Self(Benchmark(name: "\(name)/\(entry.name)", body: benchmark.body), contract: entry.contract)
            }
            return try Self(unsupported: "\(name)/\(entry.name)", contract: entry.contract, reason: entry.unsupportedReason!)
        }
    }
}

/// Explicit intent to collect complete shuffled rounds. The seed controls member
/// order separately from the configuration's multiplier and bootstrap seeds.
public struct BenchmarkComparisonPlan: Sendable {
    public let name: String
    public let baseline: String
    public let contenders: [String]
    public let orderSeed: UInt64
    public init(_ name: String, baseline: String, contenders: [String], orderSeed: UInt64 = 0xD1B5_4A32_D192_ED03) {
        self.name = name; self.baseline = baseline; self.contenders = contenders; self.orderSeed = orderSeed
    }

    var members: [String] {
        [baseline] + contenders
    }
}

/// Shared registration for library and executable runners. Construction validates
/// names and comparison membership/contracts without setting up fixtures.
public struct BenchmarkSuite {
    public let cases: [BenchmarkCase]
    public let comparisons: [BenchmarkComparisonPlan]

    /// Requires nonempty, uniquely named cases and comparisons. Comparison
    /// members must be supported, distinct, share an explicit mutation/workload/
    /// execution contract, and belong to at most one comparison.
    public init(cases: [BenchmarkCase], comparisons: [BenchmarkComparisonPlan] = []) throws {
        try requireDocument(!cases.isEmpty && Set(cases.map(\.name)).count == cases.count, "suite requires unique nonempty cases")
        try requireDocument(Set(comparisons.map(\.name)).count == comparisons.count, "duplicate comparison names")
        let records = Dictionary(uniqueKeysWithValues: cases.map { ($0.name, $0) })
        var assigned = Set<String>()
        for plan in comparisons {
            try requireText(plan.name, "comparison name")
            try requireDocument(!plan.contenders.isEmpty && Set(plan.members).count == plan.members.count, "comparison requires distinct members")
            guard let baseline = records[plan.baseline], baseline.contract.mutationScope != .unspecified else {
                throw BenchmarkDocumentError.incompatibleComparison("comparison needs a baseline and explicit mutation scope")
            }
            for name in plan.members {
                guard let entry = records[name], entry.benchmark != nil, entry.contract == baseline.contract else {
                    throw BenchmarkDocumentError.incompatibleComparison("comparison requires supported members with equal contracts")
                }
                try requireDocument(assigned.insert(name).inserted, "case belongs to multiple comparisons")
            }
        }
        self.cases = cases; self.comparisons = comparisons
    }

    func selection(matching: (String) -> Bool) throws -> SuiteSelection {
        let selected = cases.filter { matching($0.name) }
        try requireDocument(!selected.isEmpty, "no benchmark cases selected")
        let names = Set(selected.map(\.name))
        let active = comparisons.filter { Set($0.members).isSubset(of: names) }
        var visited = Set<String>()
        var units: [SuiteUnit] = []
        let records = Dictionary(uniqueKeysWithValues: selected.map { ($0.name, $0) })
        for entry in selected where !visited.contains(entry.name) {
            if let plan = active.first(where: { $0.members.contains(entry.name) }) {
                units.append(.comparison(plan, plan.members.map { records[$0]! }))
                visited.formUnion(plan.members)
            } else {
                units.append(.individual(entry)); visited.insert(entry.name)
            }
        }
        return SuiteSelection(cases: selected, units: units)
    }
}

struct SuiteSelection { let cases: [BenchmarkCase]; let units: [SuiteUnit] }
enum SuiteUnit { case individual(BenchmarkCase), comparison(BenchmarkComparisonPlan, [BenchmarkCase]) }

/// Complete suite evidence independent of provenance discovery and output files.
public struct BenchmarkSuiteResult: Sendable {
    public let identity: BenchmarkRunIdentity
    public let cases: [BenchmarkCaseRecord]
    public let executionOrder: [BenchmarkExecutionReference]
    public let comparisons: [BenchmarkComparison]

    /// Requires provenance for this run. Performs document consistency checks
    /// and statistical comparison analysis; never performs filesystem IO.
    public func document(provenance: BenchmarkProvenance) throws -> BenchmarkDocument {
        try requireDocument(provenance.identity == identity, "suite provenance identity mismatch")
        return try .init(provenance: provenance, cases: cases, executionOrder: executionOrder, comparisons: comparisons)
    }
}

struct SuiteEvidence {
    let identity = BenchmarkRunIdentity()
    var cases: [String: BenchmarkCaseRecord] = [:]
    var order: [BenchmarkExecutionReference] = []
    var comparisons: [BenchmarkComparison] = []

    mutating func append(_ result: BenchmarkResult, entry: BenchmarkCase) throws {
        cases[entry.name] = try BenchmarkCaseRecord(result: result, contract: entry.contract)
    }

    mutating func unsupported(_ entry: BenchmarkCase) throws {
        cases[entry.name] = try .init(unsupported: entry.name, contract: entry.contract, reason: entry.unsupportedReason!)
    }

    func finish(_ selection: SuiteSelection) -> BenchmarkSuiteResult {
        .init(identity: identity, cases: selection.cases.map { cases[$0.name]! }, executionOrder: order, comparisons: comparisons)
    }
}
