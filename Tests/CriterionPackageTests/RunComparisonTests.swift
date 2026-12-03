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

@testable import Criterion
@testable import CriterionTool
import Foundation
import Testing

private func comparisonRun(candidate: Bool, workloadCases: Bool = false) throws -> BenchmarkDocument {
    let identity = BenchmarkRunIdentity()
    let configuration = try BenchmarkConfiguration(
        samples: candidate ? 8 : 4,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        warmupIterations: 0,
        statistics: .init(resamples: 16, maximumAttempts: 160)
    )
    let calibration = try MeasurementEngine.calibrate(configuration: configuration) {
        try .init(iterations: $0, elapsedNanoseconds: 10)
    }
    let multipliers = MeasurementEngine.schedule(configuration)

    func measured(
        _ name: String,
        slope: Int,
        key: String? = nil,
        workload: BenchmarkWorkload? = nil
    ) throws -> BenchmarkRecord {
        let result = try MeasurementEngine.finish(
            name: name,
            comparisonKey: key,
            workload: workload,
            identity: identity,
            execution: candidate ? .asynchronous : .synchronous,
            firstBatch: .init(thread: .main, processThreadCount: 1),
            configuration: configuration,
            calibration: calibration,
            multipliers: multipliers,
            samples: multipliers.map { try .init(iterations: $0, elapsedNanoseconds: UInt64(5 + $0 * slope)) }
        )
        return try BenchmarkRecord(result: result)
    }
    var records = try [
        measured("sum/loop", slope: candidate ? 10 : 20),
        measured("sum/large", slope: candidate ? 100_000 : 150_000),
        measured("sum/tiny", slope: candidate ? 100_000 : 3),
        measured("sum/adjacent", slope: candidate ? 1 << 50 : (1 << 50) + 1),
        measured("no-fit", slope: candidate ? 0 : 20),
        BenchmarkRecord(unsupported: "ambiguous", reason: "fixture"),
        BenchmarkRecord(unsupported: candidate ? "added" : "removed", reason: "fixture"),
    ]
    if candidate {
        try records += [
            BenchmarkRecord(unsupported: "GPU", reason: "no GPU"),
            BenchmarkRecord(unsupported: "ambiguous", reason: "fixture"),
        ]
    } else {
        try records.append(measured("GPU", slope: 30))
    }

    if workloadCases {
        let workload = BenchmarkWorkload(
            elementsPerOperation: 10,
            logicalBytesPerOperation: 80,
            settings: ["scratch": "reused", "tasks": "32"]
        )
        try records += [
            measured(candidate ? "renamed" : "original", slope: candidate ? 10 : 20, key: "stable", workload: workload),
            measured(
                "changed",
                slope: candidate ? 10 : 20,
                key: "changed",
                workload: candidate
                    ? .init(elementsPerOperation: 20, settings: ["scratch": "allocated", "shape": "4x5"])
                    : workload
            ),
            measured("one-sided", slope: 20, workload: candidate ? workload : nil),
        ]
    }
    return try .sequential(
        provenance: .init(
            identity: identity,
            operatingSystem: "synthetic Linux",
            architecture: "aarch64",
            logicalProcessorCount: 4,
            processorModel: candidate ? .known("test CPU") : .unavailable(reason: "not recorded"),
            toolchain: .known(candidate ? "Swift <6.3>" : "Swift 6.2"),
            buildConfiguration: .known("release"),
            sources: [
                .init(identifier: "criterion", revision: .known(candidate ? "new" : "old"), dirty: false),
                .init(identifier: "consumer", revision: .unavailable(reason: "not stamped"), dirty: nil),
            ],
            commandLine: ["bench"],
            environment: candidate ? ["PROFILE": "new"] : [:]
        ),
        benchmarks: candidate ? records.reversed() : records
    )
}

@Test func savedRunsCompareUniqueNamesAndReportProvenance() throws {
    let baseline = try comparisonRun(candidate: false)
    let candidate = try comparisonRun(candidate: true)
    let comparison = try BenchmarkRunComparison(baseline: baseline, candidate: candidate)
    let rows = Dictionary(uniqueKeysWithValues: comparison.rows.map { ($0.name, $0) })
    let sum = try #require(rows["sum/loop"])
    #expect(sum.baselineNanoseconds == 20)
    #expect(sum.candidateNanoseconds == 10)
    #expect(sum.ratio == 2)
    #expect(sum.interval == 2 ... 2)
    #expect(sum.baselineText == "20.000 ns" && sum.candidateText == "10.000 ns")
    #expect(sum.ratioText == "2.000×" && sum.intervalText == "2.000–2.000×")
    #expect(sum.notices.map(\.field) == ["Execution mode", "Sample count"])
    let large = try #require(rows["sum/large"])
    #expect(large.baselineText == "150.000 µs" && large.candidateText == "100.000 µs")
    #expect(large.ratioText == "1.500×")
    let tiny = try #require(rows["sum/tiny"])
    #expect(tiny.ratioText == "0.0000300×" && tiny.intervalText == "0.00003–0.00003×")
    // 1 + 2⁻⁵⁰ is too close to 1 for fixed point, so it shows its shortest exact form.
    let adjacent = try #require(rows["sum/adjacent"])
    #expect(adjacent.ratio == 1 + 0x1p-50 && adjacent.ratioText == "1.0000000000000009×")
    #expect(rows["ambiguous"]?.status == "Ambiguous (1 baseline, 2 candidate occurrences)")
    #expect(rows["added"]?.status?.contains("Baseline: absent") == true)
    #expect(rows["removed"]?.status?.contains("Candidate: absent") == true)
    #expect(rows["GPU"]?.status == "Candidate: unsupported (no GPU)")
    #expect(rows["GPU"]?.baselineNanoseconds == 30)
    #expect(rows["no-fit"]?.status == "Candidate: OLS unavailable (nonPositiveSlope)")
    let warnings = comparison.notices.filter(\.isWarning).map(\.field)
    #expect(warnings == ["Processor model", "Toolchain", "Environment PROFILE"])
    #expect(comparison.notices.contains { $0.field == "Source criterion" && !$0.isWarning })
    #expect(comparison.notices.contains { $0.text == "Source consumer: unavailable (not stamped) in both runs" })
    let reversed = try BenchmarkRunComparison(baseline: candidate, candidate: baseline)
    #expect(reversed.rows.first { $0.name == "sum/loop" }?.ratio == 0.5)
    #expect(throws: BenchmarkPlotError.self) { try BenchmarkRunComparison(baseline: baseline, candidate: baseline) }
}

@Test func savedTimingComparesConditionsAndPreservesOneSidedWarnings() throws {
    let before = try comparisonRun(candidate: false)
    let after = try comparisonRun(candidate: true)
    func observed(_ document: BenchmarkDocument, cpuList: String, periods: UInt64) throws -> BenchmarkDocument {
        func snapshot(_ periods: UInt64) -> TimingEnvironment.Snapshot {
            let group = TimingEnvironment.Cgroup.Group(
                id: .init(device: 1, inode: 2),
                cpuQuota: .known(.init(quotaMicroseconds: 50000, periodMicroseconds: 100_000)),
                throttling: .known(.init(periods: periods, microseconds: periods * 100))
            )
            return .init(linux: .init(
                sampledThreadCPUList: .known(cpuList),
                cgroup: .known(.init(effectiveCPUList: .known("0-3"), groups: [group], ancestorsMayBeHidden: true))
            ))
        }
        return try BenchmarkDocument(
            provenance: document.provenance,
            benchmarks: document.benchmarks,
            executionOrder: document.executionOrder,
            timingEnvironment: [
                .init(identity: document.provenance.identity, before: snapshot(0), after: snapshot(periods)),
            ]
        )
    }

    let baseline = try observed(before, cpuList: "0-3", periods: 0)
    let candidate = try observed(after, cpuList: "1,3", periods: 3)
    let both = try BenchmarkRunComparison(baseline: baseline, candidate: candidate)
    let row = try #require(both.rows.first { $0.name == "sum/loop" })
    #expect(both.notices.contains { $0.text == "Sampled thread CPU list: 0-3 → 1,3" && $0.isWarning })
    #expect(both.rows.allSatisfy { row in
        !row.notices.contains { $0.field == "Sampled thread CPU list" || $0.field.contains("Cgroup CPU throttling") }
    })
    #expect(row.ratio != nil)
    let oneSided = try BenchmarkRunComparison(baseline: before, candidate: candidate)
    let warnings = oneSided.notices
    #expect(warnings.contains {
        $0.isWarning && $0.field.contains("Cgroup CPU throttling")
            && $0.baseline == "unrecorded" && $0.candidate == "observed"
    })
    #expect(!warnings.contains { $0.field == "Sampled thread CPU list" })
}

@Test func savedTimingComparesKeysAndRequiresCompatibleDeclaredWorkloads() throws {
    let a = try comparisonRun(candidate: false, workloadCases: true)
    let b = try comparisonRun(candidate: true, workloadCases: true)
    let baseline = try JSONDecoder().decode(BenchmarkDocument.self, from: a.json())
    let candidate = try JSONDecoder().decode(BenchmarkDocument.self, from: b.json())
    #expect(baseline == a)
    #expect(candidate == b)

    let rows = try BenchmarkRunComparison(baseline: baseline, candidate: candidate).rows
    let renamed = try #require(rows.first { $0.name == "original → renamed [key: stable]" })
    #expect(renamed.ratio == 2)
    let result = try #require(baseline.benchmarks.first { $0.comparisonKey == "stable" }?.result)
    #expect(result.workloadTimingRates == ["2 ns/element", "4 logical GB/s"])

    let changed = try #require(rows.first { $0.name == "changed [key: changed]" })
    #expect(changed.ratio == nil && changed.interval == nil)
    #expect(changed.baselineNanoseconds == 20 && changed.candidateNanoseconds == 10)
    #expect(Array(changed.notices.prefix(5).map(\.text)) == [
        "Workload elements per operation: 10 → 20",
        "Workload logical bytes per operation: 80 → unrecorded",
        "Workload scratch: \"reused\" → \"allocated\"",
        "Workload shape: unrecorded → \"4x5\"",
        "Workload tasks: \"32\" → unrecorded",
    ])
    let oneSided = try #require(rows.first { $0.name == "one-sided" })
    #expect(oneSided.ratio == nil)
    #expect(oneSided.notices.first?.text == "Workload metadata: unrecorded → recorded")

    let html = try String(
        decoding: BenchmarkReport.html(
            baseline: .init(name: "baseline.json", data: baseline.json()),
            candidate: .init(name: "candidate.json", data: candidate.json())
        ),
        as: UTF8.self
    )
    #expect(html.contains("Speedup withheld because workload metadata differs"))
    #expect(html.contains("Workload elements per operation: 10 → 20"))
}

@Test func savedRunMatchingKeepsKeysSeparateFromQualifiedNames() {
    let baseline = [
        Benchmark("same name", comparisonKey: "stable") {},
        Benchmark("duplicate", comparisonKey: "duplicate") {},
        Benchmark("another display name", comparisonKey: "duplicate") {},
    ]
    let candidate = [
        Benchmark("same name") {},
        Benchmark("stable") {},
        Benchmark("duplicate", comparisonKey: "duplicate") {},
    ]
    let matches = savedRunMatches(baseline, candidate, name: \.name, key: \.comparisonKey)
    #expect(matches.count == 4)
    #expect(matches.filter { !$0.baseline.isEmpty && !$0.candidate.isEmpty }.map(\.name) == [
        "duplicate [key: duplicate]",
    ])
    #expect(matches.first?.baseline.count == 2)
}

@Test func workloadValidationRunsBeforeSetup() {
    #expect(throws: BenchmarkError.self) {
        try BenchmarkSuite(benchmarks: [Benchmark("invalid key", comparisonKey: " ") {}])
    }
    #expect(throws: BenchmarkError.self) {
        try BenchmarkSuite(benchmarks: [Benchmark("invalid workload", workload: .init(elementsPerOperation: 0)) {}])
    }
    #expect(throws: BenchmarkDocumentError.self) {
        try BenchmarkRecord(unsupported: "unavailable", workload: .init(logicalBytesPerOperation: -1), reason: "fixture")
    }
}

@Test func ratioBootstrapVariesIndependentlyAndRetainsUnavailability() throws {
    let samples = try [(1, 10), (1, 15), (2, 30), (2, 35)].map {
        try BatchObservation(iterations: $0.0, elapsedNanoseconds: UInt64($0.1))
    }
    // The inputs are identical. Resampling pairs across the two runs with the
    // same indices would incorrectly produce a point interval at 1.
    let result = BenchmarkStatistics.unpairedRatioInterval(baseline: samples, candidate: samples)
    guard case let .available(lower, upper) = result else {
        Issue.record("expected an identifiable ratio interval")
        return
    }
    #expect(lower < 1 && upper > 1)
    #expect(BenchmarkStatistics.unpairedRatioInterval(baseline: samples, candidate: samples) == result)

    let decreasing = try [
        BatchObservation(iterations: 1, elapsedNanoseconds: 10),
        BatchObservation(iterations: 2, elapsedNanoseconds: 5),
    ]
    let single = [samples[0]]
    #expect(BenchmarkStatistics.unpairedRatioInterval(baseline: samples, candidate: decreasing) == .nonPositiveSlope)
    #expect(BenchmarkStatistics.unpairedRatioInterval(baseline: samples, candidate: single) == .attemptBudgetExhausted)
}

@Test func savedComparisonHTMLIncludesWarningsAndOriginalEvidence() throws {
    let a = try comparisonRun(candidate: false).json()
    let b = try comparisonRun(candidate: true).json() + Data("\n".utf8)
    let html = try String(
        decoding: BenchmarkReport.html(
            baseline: .init(name: "baseline.json", data: a),
            candidate: .init(name: "candidate.json", data: b)
        ),
        as: UTF8.self
    )
    #expect(html.contains("Provenance warnings"))
    #expect(html.contains("Toolchain: Swift 6.2 → Swift &lt;6.3&gt;"))
    #expect(html.contains("Ambiguous (1 baseline, 2 candidate occurrences)"))
    #expect(html.contains("Interval favours candidate"))
    #expect(html.contains(a.base64EncodedString()))
    #expect(html.contains(b.base64EncodedString()))
    #expect(!html.contains("window.vegaEmbed="))
    #expect(
        try JSONDecoder().decode(BenchmarkDocument.self, from: a).provenance.processorModel
            == .unavailable(reason: "not recorded")
    )
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: b).provenance.processorModel == .known("test CPU"))
}
