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
@testable import CriterionCLI
@testable import CriterionTool
import Foundation
import Testing

private func fixtureResult(
    _ name: String,
    identity: BenchmarkRunIdentity,
    execution: BenchmarkExecution = .synchronous,
    firstBatchThread: BenchmarkThreadRole = .main,
    zero: Bool = false,
    offset: UInt64 = 0,
    slope: Int? = nil,
    sampleSlopes: [Int]? = nil,
    samples sampleCount: Int = 4
) throws -> BenchmarkResult {
    let config = try BenchmarkConfiguration(
        samples: sampleCount,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        warmupIterations: 0,
        statistics: .init(resamples: 30, maximumAttempts: 300)
    )
    let calibration = try MeasurementEngine.calibrate(configuration: config) {
        try .init(iterations: $0, elapsedNanoseconds: 10)
    }
    let multipliers = MeasurementEngine.schedule(config)
    let samples = try multipliers.enumerated().map { index, count in
        try BatchObservation(
            iterations: count,
            elapsedNanoseconds: zero ? 0 : UInt64((sampleSlopes?[index] ?? slope ?? (index + 1) * 10) * count) + offset
        )
    }

    return try MeasurementEngine.finish(
        name: name,
        identity: identity,
        execution: execution,
        firstBatch: .init(thread: firstBatchThread, processThreadCount: 2),
        configuration: config,
        calibration: calibration,
        multipliers: multipliers,
        samples: samples
    )
}

private func fixtureWorkerIdentity() throws -> BenchmarkRunIdentity {
    try JSONDecoder().decode(BenchmarkRunIdentity.self, from: Data("""
    {"runID":"\(UUID())","processID":"\(UUID())","startedAtUnixSeconds":1700000000}
    """.utf8))
}

private func provenance(_ identity: BenchmarkRunIdentity) throws -> BenchmarkProvenance {
    try .init(
        identity: identity,
        operatingSystem: "test Linux",
        architecture: "aarch64",
        logicalProcessorCount: 4,
        processorModel: .known("test CPU"),
        toolchain: .known("Swift build swift-6.3.3-RELEASE"),
        toolchainSource: .buildStamp,
        buildConfiguration: .known("release"),
        sources: [.init(identifier: "criterion", revision: .unavailable(reason: "fixture"), dirty: nil)],
        commandLine: ["bench"]
    )
}

private func document(
    paired: Bool = true,
    zero: Bool = false,
    independent: Bool = false,
    asynchronous: Bool = false,
    samples sampleCount: Int = 4
) throws -> BenchmarkDocument {
    let identity = BenchmarkRunIdentity()
    let base = try fixtureResult("base", identity: identity, zero: zero, samples: sampleCount)
    let execution: BenchmarkExecution = asynchronous ? .asynchronous : .synchronous
    let other = try fixtureResult(
        "other", identity: independent ? .init() : identity, execution: execution, offset: 10, samples: sampleCount
    )
    let records = try [
        BenchmarkRecord(result: base),
        BenchmarkRecord(result: other),
        BenchmarkRecord(unsupported: "unsupported", reason: "missing backend"),
    ]
    if !paired {
        return try .sequential(provenance: provenance(identity), benchmarks: records)
    }

    let rounds = base.samples.indices.map { index in
        BenchmarkComparisonRound(
            multiplier: base.batchMultipliers[index],
            executionOrder: (index.isMultiple(of: 2) ? [base.id, other.id] : [other.id, base.id]).map {
                .init(benchmarkID: $0, sampleIndex: index)
            }
        )
    }
    return try .init(
        provenance: provenance(identity),
        benchmarks: records,
        executionOrder: rounds.flatMap(\.executionOrder),
        comparisons: [.init(name: "algorithm", baselineID: base.id, contenderIDs: [other.id], rounds: rounds)]
    )
}

@Test func timingDiagnosticWarningIncludesRecomputedMatchedRatio() throws {
    let source = try document(samples: 12)
    #expect(source.comparisonEstimates.first?.diagnostics?.ratioShifted == true)
    let bytes = try mutate(source) { json in
        var estimates = try #require(json["comparisonEstimates"] as? [[String: Any]])
        estimates[0].removeValue(forKey: "diagnostics")
        json["comparisonEstimates"] = estimates
    }
    let restored = try JSONDecoder().decode(BenchmarkDocument.self, from: bytes)
    var warnings: [String] = []
    TimingCommand.diagnosticWarnings(restored, view: .detailed) { warnings.append($0) }
    #expect(warnings.count == 1)
    #expect(warnings.first?.contains("matched ratio shifted: 1") == true)
    #expect(warnings.first?.contains("--detailed") == false)
}

private func mutate(_ document: BenchmarkDocument, _ body: (inout [String: Any]) throws -> Void) throws -> Data {
    var value = try #require(JSONSerialization.jsonObject(with: document.json()) as? [String: Any])
    try body(&value)
    return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
}

@Test func timingDocumentKeepsStoredDiagnosticsWithinReplayTolerance() throws {
    let source = try document(samples: 12)
    let timing = try #require(source.benchmarks.first?.result?.timingDiagnostics)
    let matched = try #require(source.comparisonEstimates.first?.diagnostics)
    let batchShift = try #require(timing.relativeBatchShift) + 5e-13
    let ratioShift = matched.logRatioShift + 5e-13
    #expect(batchShift != timing.relativeBatchShift)
    #expect(ratioShift != matched.logRatioShift)

    let bytes = try mutate(source) { json in
        var rows = try #require(json["benchmarks"] as? [[String: Any]])
        var outcome = try #require(rows[0]["outcome"] as? [String: Any])
        var result = try #require(outcome["result"] as? [String: Any])
        var statistics = try #require(result["statistics"] as? [String: Any])
        var diagnostics = try #require(statistics["diagnostics"] as? [String: Any])
        diagnostics["relativeBatchShift"] = batchShift
        statistics["diagnostics"] = diagnostics
        result["statistics"] = statistics
        outcome["result"] = result
        rows[0]["outcome"] = outcome
        json["benchmarks"] = rows

        var estimates = try #require(json["comparisonEstimates"] as? [[String: Any]])
        var ratioDiagnostics = try #require(estimates[0]["diagnostics"] as? [String: Any])
        ratioDiagnostics["logRatioShift"] = ratioShift
        estimates[0]["diagnostics"] = ratioDiagnostics
        json["comparisonEstimates"] = estimates
    }

    let restored = try JSONDecoder().decode(BenchmarkDocument.self, from: bytes)
    #expect(restored.benchmarks.first?.result?.statistics.diagnostics?.relativeBatchShift == batchShift)
    #expect(restored.comparisonEstimates.first?.diagnostics?.logRatioShift == ratioShift)
}

@Test(arguments: [707_108, 707_109])
func savedTimingInfluenceMustMatchReplay(_ largest: Int) throws {
    let configuration = try BenchmarkConfiguration(
        samples: 3,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2, largest],
        warmupIterations: 0,
        statistics: .init(resamples: 30)
    )
    let calibration = try MeasurementEngine.calibrate(configuration: configuration) {
        try .init(iterations: $0, elapsedNanoseconds: 10)
    }
    let multipliers = MeasurementEngine.schedule(configuration)
    let samples = try multipliers.map { count in
        let rate = count == largest ? 200 : 100
        return try BatchObservation(iterations: count, elapsedNanoseconds: UInt64(100 + count * rate))
    }
    let result = try MeasurementEngine.finish(
        name: "influence probe",
        identity: .init(),
        execution: .synchronous,
        firstBatch: .init(thread: .main, processThreadCount: 2),
        configuration: configuration,
        calibration: calibration,
        multipliers: multipliers,
        samples: samples
    )
    let available = largest == 707_108
    #expect((result.timingDiagnostics?.maximumRelativeSlopeChange != nil) == available)
    let encoded = try JSONEncoder().encode(result)
    #expect(try JSONDecoder().decode(BenchmarkResult.self, from: encoded) == result)

    let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let invalidValues: [Double?] = available ? [nil, 0.75] : [0.75]
    for value in invalidValues {
        var mutated = json
        var statistics = try #require(mutated["statistics"] as? [String: Any])
        var diagnostics = try #require(statistics["diagnostics"] as? [String: Any])
        diagnostics["maximumRelativeSlopeChange"] = value
        diagnostics["warnings"] = value == nil ? [] : [TimingDiagnostics.Warning.influentialBatch.rawValue]
        statistics["diagnostics"] = diagnostics
        mutated["statistics"] = statistics
        let bytes = try JSONSerialization.data(withJSONObject: mutated)
        #expect(throws: BenchmarkDocumentError.invalid("statistics disagree with raw observations")) {
            try JSONDecoder().decode(BenchmarkResult.self, from: bytes)
        }
    }
}

@Test func withinWorkerDiagnosticsValidateStoredEvidenceAndRecoverLegacyValues() throws {
    let source = try document(samples: 12)
    let original = try #require(source.benchmarks.first?.result)
    let diagnostic = try #require(original.statistics.diagnostics)
    let ratio = try #require(source.comparisonEstimates.first?.diagnostics)

    for field in ["timing", "ratio"] {
        let invalid = try mutate(source) { json in
            if field == "timing" {
                var rows = try #require(json["benchmarks"] as? [[String: Any]])
                var outcome = try #require(rows[0]["outcome"] as? [String: Any])
                var result = try #require(outcome["result"] as? [String: Any])
                var statistics = try #require(result["statistics"] as? [String: Any])
                var diagnostics = try #require(statistics["diagnostics"] as? [String: Any])
                diagnostics["relativeBatchShift"] = 100
                statistics["diagnostics"] = diagnostics
                result["statistics"] = statistics
                outcome["result"] = result
                rows[0]["outcome"] = outcome
                json["benchmarks"] = rows
            } else {
                var estimates = try #require(json["comparisonEstimates"] as? [[String: Any]])
                var diagnostics = try #require(estimates[0]["diagnostics"] as? [String: Any])
                diagnostics["ratioShifted"] = !ratio.ratioShifted
                estimates[0]["diagnostics"] = diagnostics
                json["comparisonEstimates"] = estimates
            }
        }
        #expect(throws: BenchmarkDocumentError.self) {
            try JSONDecoder().decode(BenchmarkDocument.self, from: invalid)
        }
    }

    var legacyResult = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
    var statistics = try #require(legacyResult["statistics"] as? [String: Any])
    statistics.removeValue(forKey: "diagnostics")
    legacyResult["statistics"] = statistics
    let restored = try JSONDecoder().decode(BenchmarkResult.self, from: JSONSerialization.data(withJSONObject: legacyResult))
    #expect(restored.statistics.diagnostics == nil)
    #expect(restored.timingDiagnostics == diagnostic)

    let legacy = try mutate(source) { json in
        var estimates = try #require(json["comparisonEstimates"] as? [[String: Any]])
        estimates[0].removeValue(forKey: "diagnostics")
        json["comparisonEstimates"] = estimates
    }
    let restoredDocument = try JSONDecoder().decode(BenchmarkDocument.self, from: legacy)
    let estimate = try #require(restoredDocument.comparisonEstimates.first)
    #expect(estimate.diagnostics == nil)
    #expect(estimate.resolvedDiagnostics(baseline: original, contender: source.benchmarks[1].result) == ratio)
}

private func timingDiagnosticFixture(_ shifts: [Int]) throws -> BenchmarkDocument {
    let count = 12
    let records = try shifts.map { shift in
        let slopes = Array(repeating: 100, count: count / 2) + Array(repeating: 100 + shift, count: count / 2)
        return try BenchmarkRecord(result: fixtureResult(
            "shift probe", identity: fixtureWorkerIdentity(), sampleSlopes: slopes, samples: count
        ))
    }
    let references = records.flatMap { record in
        record.result!.samples.indices.map { BenchmarkExecutionReference(benchmarkID: record.id, sampleIndex: $0) }
    }
    return try BenchmarkDocument(
        provenance: provenance(.init()),
        processPolicy: .freshWorkers,
        benchmarks: records,
        executionOrder: references,
        repeatedUnits: shifts.count > 1 ? [.init(repetitions: records.map { [$0.id] })] : nil
    )
}

@Test func timingCommandMarksWithinWorkerDiagnosticsInBothViews() throws {
    let document = try timingDiagnosticFixture([0, 15])
    let compact = TimingCommand.render(document)
    #expect(compact.contains("batch times shifted in 1/2 assessable workers"))
    #expect(!compact.contains("early-to-late residual shift"))
    let detailed = TimingCommand.render(document, view: .detailed)
    #expect(detailed.contains("early-to-late residual shift"))
    #expect(detailed.contains("largest single-batch slope change"))
    #expect(detailed.contains("full interval width"))
    #expect(detailed.contains("outliers 0 mild / 0 severe"))
    var warnings: [String] = []
    TimingCommand.diagnosticWarnings(document) { warnings.append($0) }
    #expect(warnings.count == 1)
    #expect(warnings.first?.contains("batch times shifted: 1") == true)
    #expect(warnings.first?.contains("--detailed") == true)
}

@Test(arguments: [1, 2])
func savedComparisonReportsWithinWorkerWarningsOnTheAffectedSide(_ passes: Int) throws {
    let before = try timingDiagnosticFixture(Array(repeating: 0, count: passes))
    let after = try timingDiagnosticFixture(Array(repeating: 0, count: passes - 1) + [15])
    let scope = passes == 1 ? "results" : "workers"
    let baselineCount = "0/\(passes) assessable \(scope)"
    let candidateCount = "1/\(passes) assessable \(scope)"
    let comparison = try BenchmarkRunComparison(baseline: before, candidate: after)
    let notice = try #require(comparison.rows.first?.notices.first { $0.field == "Within-worker batch times shifted" })
    #expect(notice.baseline == baselineCount)
    #expect(notice.candidate == candidateCount)
    #expect(notice.isWarning)

    let html = try BenchmarkReport.html(
        baseline: .init(name: "baseline.json", data: before.json()),
        candidate: .init(name: "candidate.json", data: after.json())
    )
    #expect(String(decoding: html, as: UTF8.self).contains(
        "Within-worker batch times shifted: \(baselineCount) → \(candidateCount)"
    ))
}

@Test func timingEnvironmentPlacesSharedAndWorkerSpecificNoticesAtTheirScope() throws {
    func run(quota: UInt64, secondMask: String, secondThrottledPeriods: UInt64) throws -> BenchmarkDocument {
        let workers = try ["first", "second"].map { name in
            try BenchmarkRecord(result: fixtureResult(name, identity: fixtureWorkerIdentity(), slope: 20))
        }
        let observations = workers.enumerated().map { index, worker in
            func snapshot(_ periods: UInt64) -> TimingEnvironment.Snapshot {
                let group = TimingEnvironment.Cgroup.Group(
                    id: .init(device: 1, inode: 2),
                    cpuQuota: .known(.init(quotaMicroseconds: quota, periodMicroseconds: 100_000)),
                    throttling: .known(.init(periods: periods, microseconds: periods * 100))
                )
                return .init(linux: .init(
                    sampledThreadCPUList: .known(index == 0 ? "0-3" : secondMask),
                    cgroup: .known(.init(effectiveCPUList: .known("0-3"), groups: [group], ancestorsMayBeHidden: true))
                ))
            }
            return TimingEnvironment(
                identity: worker.result!.identity,
                before: snapshot(0),
                after: snapshot(index == 0 ? 0 : secondThrottledPeriods)
            )
        }
        return try BenchmarkDocument(
            provenance: provenance(.init()),
            processPolicy: .freshWorkers,
            benchmarks: workers,
            executionOrder: workers.flatMap { worker in
                worker.result!.samples.indices.map { .init(benchmarkID: worker.id, sampleIndex: $0) }
            },
            timingEnvironment: observations
        )
    }

    let baseline = try run(quota: 100_000, secondMask: "0-3", secondThrottledPeriods: 0)
    let candidate = try run(quota: 50000, secondMask: "1,3", secondThrottledPeriods: 3)
    let comparison = try BenchmarkRunComparison(baseline: baseline, candidate: candidate)
    let quota = "Visible cgroup CPU quotas"
    let affinity = "Sampled thread CPU list"
    let throttling = "Cgroup CPU throttling was observed during collection"
    #expect(comparison.notices.contains { $0.field == quota && $0.isWarning })
    #expect(!comparison.notices.contains { $0.field == affinity || $0.field == throttling })
    let first = try #require(comparison.rows.first { $0.name == "first" })
    let second = try #require(comparison.rows.first { $0.name == "second" })
    #expect(first.notices.isEmpty)
    #expect(second.notices.map(\.field) == [affinity, throttling])

    var diagnostics: [String] = []
    TimingCommand.environmentWarnings(candidate) { diagnostics.append($0) }
    #expect(diagnostics == ["warning: \(throttling) in 1/2 workers."])
}

@Test func repeatedWorkerDocumentsValidatePlacementAndPassOrder() throws {
    let parent = BenchmarkRunIdentity()
    let processes = try (0 ..< 4).map { _ in try fixtureWorkerIdentity() }
    let records = try processes.enumerated().map { index, identity in
        try BenchmarkRecord(result: fixtureResult(index < 2 ? "a" : "b", identity: identity))
    }
    func references(_ indices: [Int]) -> [BenchmarkExecutionReference] {
        indices.flatMap { index in
            records[index].result!.samples.indices.map { .init(benchmarkID: records[index].id, sampleIndex: $0) }
        }
    }
    let units: [BenchmarkRepeatedUnit] = [
        .init(repetitions: [[records[0].id], [records[1].id]]),
        .init(repetitions: [[records[2].id], [records[3].id]]),
    ]
    let suite = try BenchmarkDocument(
        provenance: provenance(parent),
        processPolicy: .freshWorkers,
        benchmarks: records,
        executionOrder: references([2, 0, 1, 3]),
        repeatedUnits: units
    )
    #expect(suite.workerRepetitions == 2)
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: suite.json()) == suite)

    #expect(throws: BenchmarkDocumentError.invalid("timing passes out of order")) {
        try BenchmarkDocument(
            provenance: suite.provenance,
            processPolicy: .freshWorkers,
            benchmarks: records,
            executionOrder: references([0, 1, 2, 3]),
            repeatedUnits: units
        )
    }
    let incomplete = "repeated timing units must cover every occurrence in declaration and pass order"
    #expect(throws: BenchmarkDocumentError.invalid(incomplete)) {
        let data = try mutate(suite) {
            $0["repeatedUnits"] = [["repetitions": [[records[0].id.uuidString], [records[1].id.uuidString]]]]
        }
        _ = try JSONDecoder().decode(BenchmarkDocument.self, from: data)
    }
}

@Test func workerSummariesKeepSlowWorkersAndCompareByPlacement() throws {
    func run(_ slopes: [Int], name: String = "case") throws -> BenchmarkDocument {
        let parent = BenchmarkRunIdentity()
        let records = try slopes.map { slope in
            let worker = try fixtureWorkerIdentity()
            return try BenchmarkRecord(result: fixtureResult(name, identity: worker, slope: slope))
        }
        return try BenchmarkDocument(
            provenance: provenance(parent),
            processPolicy: .freshWorkers,
            benchmarks: records,
            executionOrder: records.flatMap { record in
                record.result!.samples.indices.map { .init(benchmarkID: record.id, sampleIndex: $0) }
            },
            repeatedUnits: slopes.count > 1 ? [.init(repetitions: records.map { [$0.id] })] : nil
        )
    }

    let baseline = try run([60] + Array(repeating: 20, count: 9))
    let summary = try #require(baseline.workerSummaries?.first)
    #expect(summary.workerCount == 10)
    #expect(summary.median == 20)
    #expect(summary.range == 20 ... 60)
    #expect(summary.interval == 20 ... 20)
    #expect(summary.unusualPasses == [1])
    let encoded = try baseline.json()
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: encoded) == baseline)
    let tampered = try mutate(baseline) { json in
        var summaries = json["workerSummaries"] as! [[String: Any]]
        summaries[0]["unusualPasses"] = []
        json["workerSummaries"] = summaries
    }
    #expect(throws: BenchmarkDocumentError.invalid("worker summaries disagree with timing evidence")) {
        try JSONDecoder().decode(BenchmarkDocument.self, from: tampered)
    }

    let candidate = try run(Array(repeating: 10, count: 10))
    let ratio = try #require(BenchmarkRunComparison(baseline: baseline, candidate: candidate).rows.first)
    #expect(ratio.ratio == 2)
    #expect(ratio.interval == 2 ... 2)
    #expect(ratio.reading == "Worker interval favours candidate")
    #expect(ratio.notices.map(\.field) == ["Unusual worker passes"])

    let single = try run([10])
    let mixed = try #require(BenchmarkRunComparison(baseline: baseline, candidate: single).rows.first)
    #expect(mixed.ratio == 2)
    #expect(mixed.interval == nil)
    #expect(mixed.reading.contains("at least 10 workers on each side"))

    let invalid = try run([0, 20, 20])
    #expect(invalid.workerSummaries?.first?.unavailablePasses == [1])
    #expect(invalid.workerSummaries?.first?.median == nil)
    #expect(try BenchmarkRunComparison(baseline: baseline, candidate: invalid).rows.first?.ratio == nil)

    let compact = TimingCommand.render(baseline)
    #expect(compact.contains("median") && compact.contains("approx. 95% worker CI"))
    #expect(compact.contains("unusual passes 1"))
    #expect(TimingCommand.render(baseline, view: .detailed).contains("case [occurrence 10] [pass 10/10]"))
    let plots = try BenchmarkPlots.make(document: baseline, kinds: [.fit])
    #expect(plots.count == 10)
    let last = try #require(plots.last?.specification)
    #expect(String(decoding: last, as: UTF8.self).contains("\"workerPass\" : 10"))
}

private func matchedWorkerDocument(baselineSlopes: [[Int]], contenderSlope: Int = 10) throws -> BenchmarkDocument {
    var records: [BenchmarkRecord] = []
    var comparisons: [BenchmarkComparisonRecord] = []
    for slopes in baselineSlopes {
        let worker = try fixtureWorkerIdentity()
        let baseline = try fixtureResult("base", identity: worker, sampleSlopes: slopes)
        let contender = try fixtureResult("contender", identity: worker, slope: contenderSlope)
        let rounds = baseline.samples.indices.map { index in
            BenchmarkComparisonRound(
                multiplier: baseline.batchMultipliers[index],
                executionOrder: [baseline.id, contender.id].map { .init(benchmarkID: $0, sampleIndex: index) }
            )
        }
        try records += [BenchmarkRecord(result: baseline), BenchmarkRecord(result: contender)]
        comparisons.append(.init(name: "pair", baselineID: baseline.id, contenderIDs: [contender.id], rounds: rounds))
    }
    return try BenchmarkDocument(
        provenance: provenance(BenchmarkRunIdentity()),
        processPolicy: .freshWorkers,
        benchmarks: records,
        executionOrder: comparisons.flatMap { $0.rounds.flatMap(\.executionOrder) },
        comparisons: comparisons,
        repeatedUnits: [.init(repetitions: comparisons.map { [$0.baselineID] + $0.contenderIDs })]
    )
}

@Test func matchedWorkerSummaryWeightsWorkersEqually() throws {
    let document = try matchedWorkerDocument(baselineSlopes: [[10, 10, 10, 10], [20, 20, 20, 20], [10, 10, 30, 30]])
    let matched = try #require(document.workerSummaries?.first { $0.comparisonID != nil })
    // The median of all twelve round ratios would be 1.5.
    #expect(matched.median == 2)
    #expect(matched.range == 1 ... 2)
    #expect(matched.workerCount == 3)
    #expect(matched.interval == nil)
    #expect(TimingCommand.render(document).contains("2.00× median matched ratio"))
}

@Test(arguments: [-126, -124, 0, 124, 126]) func savedMatchedWorkerFlagsAllowRoundingAtCutoff(offset: Int) throws {
    let peer = 1_000_000_000_000
    let slopes = [peer * 5 / 4 + offset, peer * 2, peer, peer, peer, peer, 0]
    let document = try matchedWorkerDocument(
        baselineSlopes: slopes.map { Array(repeating: $0, count: 4) },
        contenderSlope: peer
    )
    let matched = try #require(document.workerSummaries?.first { $0.comparisonID != nil })
    #expect(matched.unusualPasses == (offset < 0 ? [2] : [1, 2]))
    #expect(matched.unavailablePasses == [7])

    func decode(flags: [Int]) throws -> BenchmarkDocument {
        let bytes = try mutate(document) { json in
            var summaries = try #require(json["workerSummaries"] as? [[String: Any]])
            let index = try #require(summaries.firstIndex { $0["comparisonID"] != nil })
            summaries[index]["unusualPasses"] = flags
            json["workerSummaries"] = summaries
        }
        return try JSONDecoder().decode(BenchmarkDocument.self, from: bytes)
    }

    let savedFlags = offset < 0 ? [1, 2] : [2]
    let mismatch = BenchmarkDocumentError.invalid("worker summaries disagree with timing evidence")
    // At this scale, the 1.25e-10 ratio tolerance allows a difference of 125 ns/op.
    if abs(offset) > 125 {
        #expect(throws: mismatch) { try decode(flags: savedFlags) }
    } else {
        let restored = try decode(flags: savedFlags)
        #expect(restored.workerSummaries?.first { $0.comparisonID != nil }?.unusualPasses == savedFlags)
        #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: restored.json()) == restored)
    }

    for flags in [[1], [1, 2, 3], [1, 1, 2], [2, 1], [0, 1, 2], [1, 2, 7], [1, 2, 8]] {
        #expect(throws: mismatch) { try decode(flags: flags) }
    }
}

@Test func freshWorkerDocumentsValidateProcessPartitionAndTimeline() throws {
    let parent = BenchmarkRunIdentity()
    let individual = try fixtureWorkerIdentity()
    let worker = try fixtureWorkerIdentity()
    let single = try fixtureResult("single", identity: individual, firstBatchThread: .main)
    let a = try fixtureResult("same", identity: worker, firstBatchThread: .secondary)
    let b = try fixtureResult("same", identity: worker, firstBatchThread: .secondary)
    func references(_ result: BenchmarkResult) -> [BenchmarkExecutionReference] {
        result.samples.indices.map { .init(benchmarkID: result.id, sampleIndex: $0) }
    }
    let rounds = zip(references(a), references(b)).enumerated().map { index, pair in
        BenchmarkComparisonRound(multiplier: a.batchMultipliers[index], executionOrder: [pair.0, pair.1])
    }
    let comparison = BenchmarkComparisonRecord(name: "pair", baselineID: a.id, contenderIDs: [b.id], rounds: rounds)
    let records = try [single, a, b].map { try BenchmarkRecord(result: $0) }
    let suite = try BenchmarkDocument(
        provenance: provenance(parent),
        processPolicy: .freshWorkers,
        benchmarks: records,
        executionOrder: references(single) + rounds.flatMap(\.executionOrder),
        comparisons: [comparison]
    )
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: suite.json()) == suite)

    func changeResult(at index: Int, _ change: (inout [String: Any]) throws -> Void) throws -> Data {
        try mutate(suite) { json in
            var benchmarks = json["benchmarks"] as! [[String: Any]]
            var outcome = benchmarks[index]["outcome"] as! [String: Any]
            var measurement = outcome["result"] as! [String: Any]
            try change(&measurement)
            outcome["result"] = measurement
            benchmarks[index]["outcome"] = outcome
            json["benchmarks"] = benchmarks
        }
    }
    func changeProcess(at index: Int, to replacement: BenchmarkRunIdentity) throws -> Data {
        try changeResult(at: index) {
            $0["identity"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(replacement))
        }
    }

    #expect(suite.benchmarks.allSatisfy { $0.result?.firstBatchProcessThreadCount == 2 })
    #expect(throws: BenchmarkDocumentError.invalid("invalid first-batch process thread count")) {
        try JSONDecoder().decode(
            BenchmarkDocument.self,
            from: changeResult(at: 0) { $0["firstBatchProcessThreadCount"] = 0 }
        )
    }

    let freshWorker = "each independent measurement or matched comparison requires a fresh worker identity"
    for (row, identity, message) in [
        (0, parent, freshWorker),
        (0, worker, freshWorker),
        (2, individual, "comparison members must share a worker identity"),
    ] {
        #expect(throws: BenchmarkDocumentError.invalid(message)) {
            try JSONDecoder().decode(BenchmarkDocument.self, from: changeProcess(at: row, to: identity))
        }
    }
    let singleSamples = references(single)
    let interleaved = [singleSamples[0]] + rounds.flatMap(\.executionOrder) + Array(singleSamples.dropFirst())
    #expect(throws: BenchmarkDocumentError.invalid("worker batches must be contiguous in the timeline")) {
        try BenchmarkDocument(
            provenance: suite.provenance,
            processPolicy: .freshWorkers,
            benchmarks: records,
            executionOrder: interleaved,
            comparisons: [comparison]
        )
    }

    let unsupported = try BenchmarkRecord(unsupported: "unsupported", reason: "missing backend")
    let unmatched = BenchmarkComparisonRecord(
        name: "unmatched",
        baselineID: a.id,
        contenderIDs: [unsupported.id, b.id],
        rounds: []
    )
    #expect(throws: BenchmarkDocumentError.invalid(freshWorker)) {
        try BenchmarkDocument(
            provenance: suite.provenance,
            processPolicy: .freshWorkers,
            benchmarks: [records[1], unsupported, records[2]],
            executionOrder: references(a) + references(b),
            comparisons: [unmatched]
        )
    }
}

@Test
func documentsRoundTripRawEvidenceAndExplicitOutcomes() throws {
    for paired in [true, false] {
        let original = try document(paired: paired)
        let decoded = try JSONDecoder().decode(BenchmarkDocument.self, from: original.json())
        #expect(decoded == original)
        #expect(decoded.method.timeUnit == "nanoseconds")
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.benchmarks[0].result?.samples.count == 4)
        #expect(decoded.comparisonEstimates.count == (paired ? 1 : 0))
    }
}

@Test
func pairedEstimatorUsesMedianOfRoundRatiosAndRetainsUnavailable() throws {
    let doc = try document()
    let a = try #require(doc.benchmarks[0].result)
    let b = try #require(doc.benchmarks[1].result)
    let ratios = zip(a.samples, b.samples).map { $0.nanosecondsPerOperation / $1.nanosecondsPerOperation }.sorted()
    guard case let .available(median, lower, upper, rounds, resamples) = doc.comparisonEstimates[0].estimate else {
        Issue.record("expected available ratio")
        return
    }
    #expect(median == BenchmarkStatistics.percentile(ratios, 0.5))
    #expect(lower <= median && upper >= median && rounds == 4 && resamples == 30)
    #expect(
        try median != #require(a.statistics.regression.fit?.slopeNanoseconds)
            / #require(b.statistics.regression.fit?.slopeNanoseconds)
    )

    let unavailable = try document(zero: true)
    guard case .unavailable = unavailable.comparisonEstimates[0].estimate else {
        Issue.record("zero times must not be discarded")
        return
    }
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: unavailable.json()) == unavailable)
}

@Test func comparisonRejectsIndependentRunsAndInconsistentRounds() throws {
    #expect(throws: (any Error).self) { try document(independent: true) }
    #expect(try document(asynchronous: true).benchmarks[1].result?.execution == .asynchronous)

    let doc = try document()
    let sequential = try BenchmarkDocument.sequential(provenance: doc.provenance, benchmarks: doc.benchmarks)
    #expect(sequential.comparisons.isEmpty)
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(
            provenance: doc.provenance,
            benchmarks: doc.benchmarks,
            executionOrder: sequential.executionOrder,
            comparisons: doc.comparisons
        )
    }

    let badRound = BenchmarkComparisonRound(
        multiplier: 999,
        executionOrder: doc.comparisons[0].rounds[0].executionOrder
    )
    let bad = BenchmarkComparisonRecord(
        name: "bad",
        baselineID: doc.benchmarks[0].id,
        contenderIDs: [doc.benchmarks[1].id],
        rounds: [badRound] + doc.comparisons[0].rounds.dropFirst()
    )
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(
            provenance: doc.provenance,
            benchmarks: doc.benchmarks,
            executionOrder: doc.executionOrder,
            comparisons: [bad]
        )
    }
}

@Test func documentRejectsUnsupportedSchemaUnitsAndMissingEvidence() throws {
    let doc = try document()
    let unknown = Data(#"{"schemaVersion": 99}"#.utf8)
    #expect(throws: BenchmarkDocumentError.unsupportedVersion(99)) {
        try JSONDecoder().decode(BenchmarkDocument.self, from: unknown)
    }

    for key in ["provenance", "method", "executionOrder", "benchmarks", "comparisons", "comparisonEstimates"] {
        let data = try mutate(doc) { $0.removeValue(forKey: key) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: data) }
    }

    let units = try mutate(doc) {
        var method = $0["method"] as! [String: Any]
        method["timeUnit"] = "seconds"
        $0["method"] = method
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: units) }
    let missingSource = try mutate(doc) {
        var p = $0["provenance"] as! [String: Any]
        p["sources"] = []
        $0["provenance"] = p
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: missingSource) }
    let missingProcessor = try mutate(doc) {
        var p = $0["provenance"] as! [String: Any]
        p.removeValue(forKey: "processorModel")
        $0["provenance"] = p
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: missingProcessor) }
    let missingThread = try mutate(doc) {
        var benchmarks = $0["benchmarks"] as! [[String: Any]]
        var outcome = benchmarks[0]["outcome"] as! [String: Any]
        var result = outcome["result"] as! [String: Any]
        result.removeValue(forKey: "firstBatchThread")
        outcome["result"] = result
        benchmarks[0]["outcome"] = outcome
        $0["benchmarks"] = benchmarks
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: missingThread) }
}

@Test func documentRejectsAlteredCalibrationSchedulesAndDerivedValues() throws {
    let doc = try document()
    let result = try #require(doc.benchmarks[0].result)
    let encoder = JSONEncoder()

    for path in [
        "statistics",
        "calibration",
        "calibrationObservation",
        "configuration",
        "batchMultipliers",
        "samples",
    ] {
        var raw = try #require(JSONSerialization.jsonObject(with: encoder.encode(result)) as? [String: Any])
        switch path {
        case "statistics":
            var stats = try #require(raw[path] as? [String: Any])
            var descriptive = try #require(stats["descriptive"] as? [String: Any])
            descriptive["mean"] = 999_999
            stats["descriptive"] = descriptive
            raw[path] = stats
        case "calibration":
            var calibration = try #require(raw[path] as? [String: Any])
            calibration["baseIterations"] = 999
            raw[path] = calibration
        case "calibrationObservation":
            var calibration = try #require(raw["calibration"] as? [String: Any])
            var observations = try #require(calibration["observations"] as? [[String: Any]])
            observations[0]["iterations"] = 2
            calibration["observations"] = observations
            raw["calibration"] = calibration
        case "configuration":
            var configuration = try #require(raw[path] as? [String: Any])
            configuration["samples"] = 0
            raw[path] = configuration
        case "batchMultipliers": raw[path] = [2, 2, 2, 2]
        default: raw[path] = []
        }
        let data = try JSONSerialization.data(withJSONObject: raw)
        #expect(throws: BenchmarkDocumentError.self) { try JSONDecoder().decode(BenchmarkResult.self, from: data) }
    }

    let duplicateOrder = doc.executionOrder + [doc.executionOrder[0]]
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: doc.provenance, benchmarks: doc.benchmarks, executionOrder: duplicateOrder)
    }
}

@Test func persistencePublishesCompleteFileAndRefusesReplacement() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("result.json")
    let doc = try document()

    try doc.write(to: destination)
    #expect(try BenchmarkDocument.read(from: destination) == doc)
    let contents = try Data(contentsOf: destination)
    #expect(throws: (any Error).self) { try doc.write(to: destination) }
    #expect(try Data(contentsOf: destination) == contents)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["result.json"])
}

@Test func suiteIdentityIsSharedButDirectCallsAreIndependent() throws {
    let config = try BenchmarkConfiguration(
        samples: 2,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        statistics: .init(resamples: 2)
    )
    let results = try BenchmarkRunner.run(
        [Benchmark("a", setup: { 1 }) { $0 }, Benchmark("b", setup: { 2 }) { $0 }],
        configuration: config
    )
    #expect(results[0].identity == results[1].identity)

    let direct = try BenchmarkRunner.measure("c", configuration: config, setup: { 3 }) { $0 }
    #expect(direct.identity.runID != results[0].identity.runID)
    #expect(direct.identity.processID == results[0].identity.processID)
}

@Test func decodingRejectsTamperedIntervalsRoundsAndComparisonEstimates() throws {
    let doc = try document()
    let record = try #require(doc.benchmarks[0].result)
    let altered = BenchmarkResult(
        id: record.id,
        name: record.name,
        description: record.description,
        comparisonKey: nil,
        workload: nil,
        identity: record.identity,
        execution: record.execution,
        firstBatchThread: record.firstBatchThread,
        firstBatchProcessThreadCount: record.firstBatchProcessThreadCount,
        configuration: record.configuration,
        calibration: record.calibration,
        batchMultipliers: record.batchMultipliers,
        samples: record.samples,
        statistics: .init(
            descriptive: record.statistics.descriptive,
            regression: record.statistics.regression,
            slopeBootstrap: .unavailable(
                .attemptBudgetExhausted,
                diagnostics: .init(requested: 30, accepted: 0, attempted: 0)
            ),
            diagnostics: record.statistics.diagnostics
        )
    )
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(BenchmarkResult.self, from: JSONEncoder().encode(altered))
    }

    let missingEstimates = try mutate(doc) { $0["comparisonEstimates"] = [] }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: missingEstimates) }

    let comparison = doc.comparisons[0]
    let duplicateID = BenchmarkComparisonRound(
        id: comparison.rounds[0].id,
        multiplier: comparison.rounds[1].multiplier,
        executionOrder: comparison.rounds[1].executionOrder
    )
    let rounds = [comparison.rounds[0], duplicateID] + comparison.rounds.dropFirst(2)
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(
            provenance: doc.provenance,
            benchmarks: doc.benchmarks,
            executionOrder: doc.executionOrder,
            comparisons: [.init(
                name: "duplicate",
                baselineID: doc.benchmarks[0].id,
                contenderIDs: [doc.benchmarks[1].id],
                rounds: rounds
            )]
        )
    }

    let reversed = BenchmarkComparisonRound(
        multiplier: comparison.rounds[0].multiplier,
        executionOrder: comparison.rounds[0].executionOrder.reversed()
    )
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(
            provenance: doc.provenance,
            benchmarks: doc.benchmarks,
            executionOrder: doc.executionOrder,
            comparisons: [.init(
                name: "order",
                baselineID: doc.benchmarks[0].id,
                contenderIDs: [doc.benchmarks[1].id],
                rounds: [reversed] + comparison.rounds.dropFirst()
            )]
        )
    }
}

@Test
func comparisonRejectsDifferentConfigurationEvenWithMatchingWorkload() throws {
    let doc = try document()
    let original = try #require(doc.benchmarks[1].result)
    let configuration = try BenchmarkConfiguration(
        samples: 4,
        targetSampleNanoseconds: 2,
        batchMultipliers: [1, 2],
        warmupIterations: 0,
        statistics: .init(resamples: 30, maximumAttempts: 300)
    )
    let different = try MeasurementEngine.collect(
        id: original.id,
        name: original.name,
        identity: doc.provenance.identity,
        configuration: configuration,
        warmup: { _ in }
    ) { try .init(iterations: $0, elapsedNanoseconds: UInt64($0 * 10)) }

    let records = try [doc.benchmarks[0], BenchmarkRecord(result: different)]
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(
            provenance: doc.provenance,
            benchmarks: records,
            executionOrder: doc.executionOrder,
            comparisons: doc.comparisons
        )
    }
}

@Test
func asynchronousDocumentsKeepExecutionBoundariesAndCommonRunIdentity() async throws {
    let config = try BenchmarkConfiguration(
        samples: 2,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        statistics: .init(resamples: 2)
    )
    let results = try await BenchmarkRunner.runAsync([
        Benchmark("sync", setup: { 1 }) { $0 },
        Benchmark("async", setup: { 2 }) { value in
            await Task.yield()
            return value
        },
    ], configuration: config)
    #expect(results[0].identity == results[1].identity)

    let records = try results.map { try BenchmarkRecord(result: $0) }
    let original = try BenchmarkDocument.sequential(provenance: provenance(results[0].identity), benchmarks: records)
    let restored = try JSONDecoder().decode(BenchmarkDocument.self, from: original.json())
    #expect(restored == original)
    #expect(restored.benchmarks.compactMap { $0.result?.execution } == [.synchronous, .asynchronous])
}

@Test
func schemaOneRequiresProcessPolicyAndOccurrenceIDsAndRejectsOtherVersions() throws {
    #expect(throws: BenchmarkDocumentError.unsupportedVersion(0)) {
        try JSONDecoder().decode(BenchmarkDocument.self, from: Data(#"{"schemaVersion":0}"#.utf8))
    }
    #expect(throws: BenchmarkDocumentError.unsupportedVersion(2)) {
        try JSONDecoder().decode(BenchmarkDocument.self, from: Data(#"{"schemaVersion":2}"#.utf8))
    }

    let doc = try document()
    let oldPayload = try mutate(doc) { value in
        value.removeValue(forKey: "processPolicy")
    }
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(BenchmarkDocument.self, from: oldPayload)
    }
    let duplicate = try mutate(doc) { value in
        var rows = value["benchmarks"] as! [[String: Any]]
        rows[1]["id"] = rows[0]["id"]
        value["benchmarks"] = rows
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: duplicate) }
    let unknown = try mutate(doc) { value in
        var order = value["executionOrder"] as! [[String: Any]]
        order[0]["benchmarkID"] = UUID().uuidString
        value["executionOrder"] = order
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: unknown) }
    let missing = try mutate(doc) { value in
        var rows = value["benchmarks"] as! [[String: Any]]
        rows[0].removeValue(forKey: "id")
        value["benchmarks"] = rows
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: missing) }
}

@Test func timingGateUsesClosedBudgetBoundaries() throws {
    let budget = try SlowdownBudget(argument: "15")
    let limit = 100.0 / 115
    let boundary = GateVerdict.Timing(budget: budget, speedup: limit, workerSpeedupInterval: limit ... limit)
    #expect(boundary.verdict == .pass)
    #expect(boundary.lowerBound == boundary.maximumSlowdownRatio)
    #expect(boundary.upperBound == boundary.maximumSlowdownRatio)
    #expect(boundary.slowdownRatio == boundary.maximumSlowdownRatio)
    #expect(GateVerdict.Timing(budget: budget, workerSpeedupInterval: limit ... 1).verdict == .pass)
    #expect(GateVerdict.Timing(budget: budget, workerSpeedupInterval: 0.8 ... limit).verdict == .inconclusive)
    #expect(GateVerdict.Timing(budget: budget, workerSpeedupInterval: 0.8 ... 0.86).verdict == .regression)
    #expect(GateVerdict.Timing(budget: budget, speedup: 0.8).verdict == .inconclusive)

    let decimal = try SlowdownBudget(argument: "7.49")
    let exact = 100_000.0 / 107_490
    let exactlyAtBudget = GateVerdict.Timing(budget: decimal, workerSpeedupInterval: exact ... exact)
    #expect(exactlyAtBudget.verdict == .pass)
    #expect(exactlyAtBudget.upperBound == 1.0749)
}

@Test func timingGatePreservesBudgetPrecisionInTextAndJSON() throws {
    let budget = try SlowdownBudget(argument: "7.6")
    let passing = GateVerdict.Timing(
        budget: budget,
        speedup: 1 / 1.05,
        workerSpeedupInterval: (1 / 1.074) ... (1 / 0.93)
    )
    #expect(passing.verdict == .pass)
    #expect(passing.text.contains("Slowdown budget 1.076×"))
    #expect(passing.text.contains("95% worker CI 0.93–1.07×"))
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(passing))
    let ratios = try #require(json as? [String: Double])
    #expect(ratios["maximumSlowdownRatio"] == 1.076)

    let narrowBudget = try SlowdownBudget(argument: "7.49")
    let crossing = GateVerdict.Timing(
        budget: narrowBudget,
        speedup: 1 / 1.2,
        workerSpeedupInterval: (1 / 1.3) ... (1 / 1.0749512345678912)
    )
    #expect(crossing.verdict == .regression)
    #expect(crossing.text.contains("95% worker CI 1.075–1.30×"))

    let limit = 100.0 / 100.6
    let faster = limit.nextUp
    let slower = limit.nextDown
    let tightBudget = try SlowdownBudget(argument: "0.6")
    let justWithin = GateVerdict.Timing(budget: tightBudget, workerSpeedupInterval: faster ... faster)
    #expect(justWithin.verdict == .pass)
    #expect(try #require(justWithin.upperBound) < justWithin.maximumSlowdownRatio)
    let justBeyond = GateVerdict.Timing(budget: tightBudget, workerSpeedupInterval: slower ... slower)
    #expect(justBeyond.verdict == .regression)
    let regressionJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(justBeyond))
    let regressionRatios = try #require(regressionJSON as? [String: Double])
    #expect(try #require(regressionRatios["lowerBound"]) > justBeyond.maximumSlowdownRatio)
}

@Test func slowdownBudgetAcceptsExistingFiniteNonnegativeInputs() throws {
    let exponential = try SlowdownBudget(argument: "+7.6e0")
    #expect(exponential.maximumSlowdownRatio == 1.076)
    let hexadecimal = try SlowdownBudget(argument: "0x1.ep2")
    #expect(hexadecimal.maximumSlowdownRatio == 1.075)
    let large = try SlowdownBudget(argument: "1e150")
    #expect(large.maximumSlowdownRatio == 1e148)
    #expect(large.minimumSpeedup == 1e-148)
    let tiny = try SlowdownBudget(argument: "1e-150")
    #expect(tiny.maximumSlowdownRatio == 1)
    #expect(tiny.minimumSpeedup == 1)
    for invalid in ["inf", "-1"] {
        #expect(throws: (any Error).self) { try SlowdownBudget(argument: invalid) }
    }
}

@Test func timingGateRequiresEligibleWorkersAndKnownCompatibleConditions() throws {
    func run(
        _ slope: Int,
        name: String = "case",
        workers: Int = 10,
        quota: UInt64? = nil,
        samples: Int = 4,
        observeWithoutQuota: Bool = false,
        sampleSlopes: [Int]? = nil
    ) throws -> BenchmarkDocument {
        let records = try (1 ... workers).map { _ in
            try BenchmarkRecord(result: fixtureResult(
                name,
                identity: fixtureWorkerIdentity(),
                slope: slope,
                sampleSlopes: sampleSlopes,
                samples: samples
            ))
        }
        let environment = if quota != nil || observeWithoutQuota {
            records.map { record in
                let cgroup = TimingEnvironment.Cgroup(
                    effectiveCPUList: .known("0-3"),
                    groups: [.init(
                        id: .init(device: 1, inode: 2),
                        cpuQuota: quota.map { .known(.init(quotaMicroseconds: $0, periodMicroseconds: 100_000)) }
                            ?? .unavailable(reason: "fixture"),
                        throttling: .known(.init(periods: 0, microseconds: 0))
                    )],
                    ancestorsMayBeHidden: false
                )
                let snapshot = TimingEnvironment.Snapshot(linux: .init(
                    sampledThreadCPUList: .known("0-3"), cgroup: .known(cgroup)
                ))
                return TimingEnvironment(identity: record.result!.identity, before: snapshot, after: snapshot)
            }
        } else {
            nil as [TimingEnvironment]?
        }
        return try BenchmarkDocument(
            provenance: provenance(.init()),
            processPolicy: .freshWorkers,
            benchmarks: records,
            executionOrder: records.flatMap { record in
                record.result!.samples.indices.map { .init(benchmarkID: record.id, sampleIndex: $0) }
            },
            repeatedUnits: workers > 1 ? [.init(repetitions: records.map { [$0.id] })] : nil,
            timingEnvironment: environment
        )
    }

    let baseline = try run(100, quota: 100_000)
    let budgets = try ComparisonBudgets.parse(["--max-slowdown-percent", "5"])
    func check(_ candidate: BenchmarkDocument, against reference: BenchmarkDocument? = nil) throws -> GateVerdict {
        try GateVerdict(
            comparison: SavedRunComparison(
                baseline: .init(name: "baseline.json", data: (reference ?? baseline).json()),
                candidate: .init(name: "candidate.json", data: candidate.json()),
                timingGate: true
            ),
            budgets: budgets,
            baseline: "baseline.json",
            candidate: "candidate.json"
        )
    }

    let withinBudget = try check(run(105, observeWithoutQuota: true))
    #expect(withinBudget.status == .pass)
    #expect(withinBudget.rows.first?.timing?.upperBound == 1.05)
    #expect(withinBudget.rows.first?.warnings.contains { $0.contains("CPU quotas") } == true)
    #expect(withinBudget.warnings.isEmpty)
    let regression = try check(run(107, quota: 100_000))
    #expect(regression.status == .regression)
    #expect(regression.rows.first?.timing?.slowdownRatio == 1.07)
    let quotaChanged = try check(run(110, quota: 50000))
    #expect(quotaChanged.status == .inconclusive)
    #expect(quotaChanged.rows.first?.reason.contains("Visible cgroup CPU quotas") == true)
    let parametersChanged = try check(run(100, samples: 8))
    #expect(parametersChanged.status == .inconclusive)
    #expect(parametersChanged.rows.first?.reason.contains("Sample count") == true)
    #expect(try check(run(100, workers: 9)).status == .inconclusive)
    #expect(try check(run(100, workers: 1)).rows.first?.timing?.lowerBound == nil)

    let singleBaseline = try run(100, workers: 1)
    let baselineResult = try #require(singleBaseline.benchmarks.first?.result)
    let firstLargeBatch = try #require(baselineResult.batchMultipliers.firstIndex(of: 2))
    var sampleSlopes = Array(repeating: 100, count: baselineResult.samples.count)
    sampleSlopes[firstLargeBatch] = 1
    let singleCandidate = try run(100, workers: 1, sampleSlopes: sampleSlopes)
    let ordinary = try BenchmarkRunComparison(baseline: singleBaseline, candidate: singleCandidate)
    #expect(ordinary.rows.first?.status == "Interval unavailable (nonpositive bootstrap slope)")
    let singleWorker = try check(singleCandidate, against: singleBaseline)
    #expect(singleWorker.rows.first?.timing?.lowerBound == nil)
    #expect(singleWorker.rows.first?.reason == "Requires at least 10 valid workers on each side")
    let missing = try check(run(100, name: "added"))
    #expect(missing.status == .inconclusive)
    #expect(missing.rows.map(\.benchmark) == ["case"])
    #expect(missing.rows.first?.reason == "Candidate: absent")
    #expect(missing.skippedCases.map(\.benchmark) == ["added"])
    #expect(missing.skippedCases.map(\.reason) == [.candidateOnly])
    func unsupported() throws -> BenchmarkDocument {
        try .sequential(provenance: provenance(.init()), benchmarks: [
            .init(unsupported: "case", reason: "fixture"),
        ])
    }
    let oneSided = try check(unsupported())
    #expect(oneSided.status == .inconclusive && oneSided.rows.count == 1)
    let allSkipped = try check(unsupported(), against: unsupported())
    #expect(allSkipped.status == .inconclusive)
    #expect(allSkipped.rows.map(\.reason) == ["No eligible timing cases to evaluate"])
    #expect(allSkipped.rows.first?.benchmark == nil)
    #expect(allSkipped.skippedCases.map(\.reason) == [.unsupportedOnBothSides])

    let missingEnvironment = try check(run(105))
    #expect(missingEnvironment.warnings == ["Timing environment: recorded → unrecorded"])
    #expect(missingEnvironment.rows.first?.warnings.contains { $0.contains("CPU quotas") } == false)

    let raw = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(regression)) as? [String: Any])
    #expect(raw["kind"] as? String == "criterion-comparison-verdict")
    #expect(raw["schemaVersion"] as? Int == 1)
    #expect(raw["status"] as? String == "regression")
}
