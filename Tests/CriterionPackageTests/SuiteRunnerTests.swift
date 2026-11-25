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
import Foundation
import Testing

func suiteConfiguration() throws -> BenchmarkConfiguration {
    try .init(
        samples: 6,
        targetSampleNanoseconds: 10,
        batchMultipliers: [1, 2],
        warmupIterations: 2,
        maximumCalibrationBatches: 2,
        maximumIterationsPerBatch: 8,
        statistics: .init(resamples: 20, maximumAttempts: 200)
    )
}

func suiteProvenance(_ identity: BenchmarkRunIdentity) throws -> BenchmarkProvenance {
    try .init(
        identity: identity,
        operatingSystem: "test",
        architecture: "test",
        logicalProcessorCount: 1,
        processorModel: .unavailable(reason: "fixture"),
        toolchain: .unavailable(reason: "fixture"),
        buildConfiguration: .known("release"),
        sources: [.init(identifier: "criterion", revision: .unavailable(reason: "fixture"), dirty: nil)],
        commandLine: []
    )
}

private final class Trace {
    var setups: [String] = []
    var cleanup: [String] = []
    var samples: [String] = []
    var warmups: [Int] = []
    var live = 0
}

private final class Fixture {
    let trace: Trace

    init(_ trace: Trace) {
        self.trace = trace
        trace.live += 1
    }

    deinit { trace.live -= 1 }
}

private enum Failure: Error, Equatable {
    case operation
    case setup
    case cleanup
}

private func synthetic(
    _ name: String,
    _ trace: Trace,
    async: Bool = false,
    failSample: Int? = nil,
    failSetup: Bool = false,
    failCleanup: Bool = false,
    failWarmup: Bool = false,
    failCalibration: Bool = false,
    cancelPhase: BenchmarkPhase? = nil
) -> Benchmark {
    let prepare = { () throws -> PreparedBenchmark in
        trace.setups.append(name)
        if failSetup {
            throw Failure.setup
        }
        if cancelPhase == .setup {
            withUnsafeCurrentTask { $0?.cancel() }
        }

        let fixture = Fixture(trace)
        var calls = 0
        return PreparedBenchmark(
            warmup: { count in
                _ = fixture.trace
                trace.warmups.append(count)
                if cancelPhase == .warmup {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                if failWarmup {
                    throw Failure.operation
                }
            },
            batch: { count in
                _ = fixture.trace
                let index = calls - 1
                calls += 1
                if index == -1 {
                    if cancelPhase == .calibration {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    if failCalibration {
                        throw Failure.operation
                    }
                }
                if index >= 0 {
                    if cancelPhase == .measurement {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    trace.samples.append(name)
                    if index == failSample {
                        throw Failure.operation
                    }
                }
                return try .init(iterations: count, elapsedNanoseconds: UInt64(count * (name == "base" ? 20 : 10)))
            },
            teardown: {
                trace.cleanup.append(name)
                if cancelPhase == .teardown {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                if failCleanup {
                    throw Failure.cleanup
                }
            }
        )
    }

    if async {
        return Benchmark(name: name, body: .asynchronous {
            let value = try prepare()
            return PreparedAsyncBenchmark(
                warmup: { try value.warmup($0) },
                batch: {
                    await Task.yield()
                    return try value.batch($0)
                },
                teardown: {
                    await Task.yield()
                    try value.teardown()
                }
            )
        })
    }
    return Benchmark(name: name, body: .synchronous(prepare))
}

@Test
func comparisonCollectsActualRoundsAndConstantRatioIntervals() throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(benchmarks: [.unsupported("gpu", reason: "no device")], comparisons: [
        .init(
            "update",
            description: "one update",
            baseline: synthetic("base", trace),
            contenders: [synthetic("other", trace)],
            orderSeed: 17
        ),
    ])
    #expect(trace.setups.isEmpty)

    let result = try BenchmarkRunner.run(suite, configuration: suiteConfiguration())
    #expect(result.benchmarks.map(\.name) == ["gpu", "update/base", "update/other"])
    let names = Dictionary(uniqueKeysWithValues: result.benchmarks.map { ($0.id, $0.name) })
    #expect(
        result.executionOrder.map { names[$0.benchmarkID]!.split(separator: "/").last! }
            == trace.samples.map { Substring($0) }
    )
    #expect(trace.setups == ["base", "other"] && trace.cleanup == ["other", "base"] && trace.live == 0)

    var random = BenchmarkRandom(seed: 17)
    for round in result.comparisons[0].rounds {
        var members = [result.benchmarks[1].id, result.benchmarks[2].id]
        random.shuffle(&members)
        #expect(round.executionOrder.map(\.benchmarkID) == members)
    }

    let doc = try result.document(provenance: suiteProvenance(result.identity))
    guard case let .available(median, lower, upper, count, _) = doc.comparisonEstimates[0].estimate else {
        Issue.record("expected interval")
        return
    }
    #expect(median == 2 && lower == 2 && upper == 2 && count == 6)
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: doc.json()) == doc)
}

@Test
func everyRepeatedPlacementRunsIndependentlyWithoutNameIdentity() throws {
    let trace = Trace()
    let base = synthetic("base", trace)
    let other = synthetic("other", trace)
    let comparison = BenchmarkComparison("same", baseline: base, contenders: [other])
    let suite = try BenchmarkSuite(benchmarks: [base, base], comparisons: [comparison, comparison])

    let result = try BenchmarkRunner.run(suite, configuration: suiteConfiguration())
    #expect(trace.setups.filter { $0 == "base" }.count == 4 && trace.setups.filter { $0 == "other" }.count == 2)
    #expect(trace.cleanup.count == 6 && trace.live == 0 && result.benchmarks.count == 6)
    #expect(Set(result.benchmarks.map(\.id)).count == 6)
    #expect(result.comparisons[0].baselineID != result.comparisons[1].baselineID)
    let doc = try result.document(provenance: suiteProvenance(result.identity))
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: doc.json()) == doc)
}

@Test
func sameDefinitionCanBeBaselineAndContenderInOneComparison() throws {
    let trace = Trace()
    let benchmark = synthetic("repeat", trace)
    let result = try BenchmarkRunner.run(
        BenchmarkSuite(comparisons: [.init(baseline: benchmark, contenders: [benchmark])]),
        configuration: suiteConfiguration()
    )
    #expect(trace.setups == ["repeat", "repeat"] && result.benchmarks[0].id != result.benchmarks[1].id)

    let doc = try result.document(provenance: suiteProvenance(result.identity))
    guard case let .available(median, _, _, _, _) = doc.comparisonEstimates[0].estimate else {
        Issue.record("expected ratio")
        return
    }
    #expect(median == 1)
}

@Test
func partialSelectionAndOrganizationalGroupsDoNotCreatePairs() throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(comparisons: [.init(
        "update",
        baseline: synthetic("base", trace),
        contenders: [synthetic("other", trace)]
    )])
    let result = try BenchmarkRunner.run(
        suite,
        configuration: suiteConfiguration(),
        matching: { $0.hasSuffix("/other") }
    )
    #expect(trace.setups == ["other"] && trace.cleanup == ["other"] && result.comparisons.isEmpty)

    let grouped = try BenchmarkSuite(groups: [.init("group", benchmarks: [synthetic("a", trace)])])
    #expect(grouped.definitions[0].name == "group/a")
    #expect(throws: (any Error).self) {
        try BenchmarkSuite(comparisons: [.init(baseline: synthetic("a", trace), contenders: [])])
    }
}

@Test @MainActor
func mixedComparisonExecutionAndUnsupportedMembersAreRepresented() async throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(comparisons: [.init(
        "mixed",
        baseline: synthetic("base", trace),
        contenders: [synthetic("async", trace, async: true)]
    )])
    #expect(throws: (any Error).self) { try BenchmarkRunner.run(suite, configuration: suiteConfiguration()) }
    #expect(trace.setups.isEmpty)

    let result = try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration(), comparisonSeed: 19)
    #expect(result.benchmarks.compactMap { $0.result?.execution } == [.synchronous, .asynchronous])
    #expect(result.comparisons[0].ordering == .shuffledRoundsV1(seed: 19) && trace.live == 0)
    _ = try result.document(provenance: suiteProvenance(result.identity))

    let unsupported = try BenchmarkSuite(comparisons: [.init(
        baseline: synthetic("base", trace),
        contenders: [.unsupported("gpu", reason: "no device")]
    )])
    let skipped = try await BenchmarkRunner.runAsync(unsupported, configuration: suiteConfiguration())
    let doc = try skipped.document(provenance: suiteProvenance(skipped.identity))
    #expect(doc.comparisons[0].rounds.isEmpty)
    guard case .unavailable = doc.comparisonEstimates[0].estimate else {
        Issue.record("unsupported comparison should be unavailable")
        return
    }
}

@Test
func comparisonFailuresCleanEveryPreparedFixtureAndPreserveErrors() throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(benchmarks: [], comparisons: [.init(
        "failure",
        baseline: synthetic("base", trace, failSample: 0, failCleanup: true),
        contenders: [synthetic("other", trace, failCleanup: true)]
    )])
    do {
        _ = try BenchmarkRunner.run(suite, configuration: suiteConfiguration())
        Issue.record("expected error")
    } catch let failure as BenchmarkCleanupError {
        #expect((failure.primary as? BenchmarkExecutionError)?.phase == .measurement)
        #expect(failure.cleanupFailures.count == 2 && failure.cleanupFailures.allSatisfy { $0.phase == .teardown })
    }
    #expect(trace.cleanup == ["other", "base"] && trace.live == 0)

    let setupTrace = Trace()
    let invalid = try BenchmarkSuite(comparisons: [.init(
        baseline: synthetic("base", setupTrace),
        contenders: [synthetic("other", setupTrace, failSetup: true)]
    )])
    #expect(throws: (any Error).self) { try BenchmarkRunner.run(invalid, configuration: suiteConfiguration()) }
    #expect(setupTrace.cleanup == ["base"] && setupTrace.live == 0)
}

@Test @MainActor
func asyncComparisonCleanupPreservesAllFailuresAndSmokeIsUnmeasured() async throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(
        comparisons: [.init(
            baseline: synthetic("base", trace, async: true, failSample: 0, failCleanup: true),
            contenders: [synthetic("other", trace, async: true, failCleanup: true)]
        )]
    )
    await #expect(throws: BenchmarkCleanupError.self) {
        try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration())
    }
    #expect(trace.cleanup == ["other", "base"] && trace.live == 0)

    let smoke = Trace()
    try await BenchmarkRunner.smokeAsync(
        [synthetic("sync", smoke), synthetic("async", smoke, async: true)],
        iterations: 3
    )
    #expect(smoke.samples.isEmpty && smoke.warmups == [3, 3] && smoke.cleanup == ["sync", "async"] && smoke.live == 0)
}

@Test
func seedReplayRejectsAlteredRoundsEvenWhenTimelineAgrees() throws {
    let trace = Trace()
    let result = try BenchmarkRunner.run(
        BenchmarkSuite(comparisons: [.init(
            baseline: synthetic("base", trace),
            contenders: [synthetic("other", trace)]
        )]),
        configuration: suiteConfiguration()
    )

    let original = result.comparisons[0]
    var rounds = original.rounds
    rounds[0] = .init(
        id: rounds[0].id,
        multiplier: rounds[0].multiplier,
        executionOrder: rounds[0].executionOrder.reversed()
    )
    let altered = BenchmarkComparisonRecord(
        id: original.id,
        name: original.name,
        baselineID: original.baselineID,
        contenderIDs: original.contenderIDs,
        rounds: rounds,
        ordering: original.ordering
    )

    #expect(throws: (any Error).self) {
        try BenchmarkDocument(
            provenance: suiteProvenance(result.identity),
            benchmarks: result.benchmarks,
            executionOrder: rounds.flatMap(\.executionOrder),
            comparisons: [altered]
        )
    }
}

private enum SuiteMode: CaseIterable, Sendable {
    case synchronous
    case synchronousViaAsyncRunner
    case asynchronous
    case mixed

    func isAsync(_ name: String) -> Bool {
        self == .asynchronous || (self == .mixed && name == "other")
    }

    @MainActor
    func run(_ suite: BenchmarkSuite) async throws -> BenchmarkSuiteResult {
        switch self {
        case .synchronous:
            try BenchmarkRunner.run(suite, configuration: suiteConfiguration())
        default:
            try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration())
        }
    }
}

private enum SuiteFailure: CaseIterable, Sendable {
    case setup
    case warmup
    case calibration
    case measurement
    case oneTeardown
    case twoTeardowns

    var phase: BenchmarkPhase {
        switch self {
        case .setup: .setup
        case .warmup: .warmup
        case .calibration: .calibration
        case .measurement: .measurement
        case .oneTeardown, .twoTeardowns: .teardown
        }
    }
}

@Test(arguments: SuiteMode.allCases, SuiteFailure.allCases)
@MainActor
private func comparisonLifecycleFailuresHaveParity(mode: SuiteMode, failure: SuiteFailure) async throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(comparisons: [
        .init(
            "failure",
            baseline: synthetic(
                "base",
                trace,
                async: mode.isAsync("base"),
                failSample: failure == .measurement ? 0 : nil,
                failCleanup: true
            ),
            contenders: [synthetic(
                "other",
                trace,
                async: mode.isAsync("other"),
                failSetup: failure == .setup,
                failCleanup: failure != .oneTeardown,
                failWarmup: failure == .warmup,
                failCalibration: failure == .calibration
            )]
        ),
        .init("later", baseline: synthetic("later", trace), contenders: [synthetic("unused", trace)]),
    ])

    do {
        _ = try await mode.run(suite)
        Issue.record("expected lifecycle failure")
    } catch let error as BenchmarkCleanupError {
        let primary = error.primary as? BenchmarkExecutionError
        if failure.phase == .teardown {
            #expect(primary == nil)
        } else {
            #expect(primary?.phase == failure.phase)
            #expect(primary?.benchmark == (failure == .measurement ? "failure/base" : "failure/other"))
            #expect((primary?.underlying as? Failure) == (failure == .setup ? .setup : .operation))
        }
        let expected = failure == .setup ? ["failure/base"] : ["failure/other", "failure/base"]
        #expect(error.cleanupFailures.map(\.benchmark) == expected)
        #expect(error.cleanupFailures.allSatisfy { $0.phase == .teardown && ($0.underlying as? Failure) == .cleanup })
    } catch let error as BenchmarkExecutionError {
        #expect(failure == .oneTeardown && error.phase == .teardown && error.benchmark == "failure/base")
        #expect((error.underlying as? Failure) == .cleanup)
    }
    #expect(trace.setups == ["base", "other"])
    #expect(trace.cleanup == (failure == .setup ? ["base"] : ["other", "base"]))
    #expect(trace.live == 0)
}

@Test(arguments: SuiteMode.allCases, [BenchmarkPhase.setup, .warmup, .calibration, .measurement, .teardown])
@MainActor
private func comparisonCancellationHasParity(mode: SuiteMode, phase: BenchmarkPhase) async throws {
    let trace = Trace()
    // Cancel on the second preparation, the first member's measurement, or the
    // final teardown. The latter must still prevent a successful return.
    let basePhase: BenchmarkPhase? = [.measurement, .teardown].contains(phase) ? phase : nil
    let otherPhase: BenchmarkPhase? = basePhase == nil ? phase : nil
    let suite = try BenchmarkSuite(comparisons: [
        .init(
            "cancel",
            baseline: synthetic("base", trace, async: mode.isAsync("base"), cancelPhase: basePhase),
            contenders: [synthetic("other", trace, async: mode.isAsync("other"), cancelPhase: otherPhase)]
        ),
        .init("later", baseline: synthetic("later", trace), contenders: [synthetic("unused", trace)]),
    ])

    let task = Task { @MainActor in try await mode.run(suite) }
    do {
        _ = try await task.value
        Issue.record("expected cancellation")
    } catch let error as BenchmarkExecutionError {
        #expect(error.phase == (phase == .setup ? .warmup : phase))
        #expect(error.underlying is CancellationError)
    }
    #expect(trace.setups == ["base", "other"])
    #expect(trace.cleanup == ["other", "base"] && trace.live == 0)
}

@Test @MainActor
private func comparisonCollectionHasParityAcrossExecutionModes() async throws {
    var reference: BenchmarkSuiteResult?
    for mode in SuiteMode.allCases {
        let trace = Trace()
        let suite = try BenchmarkSuite(comparisons: [.init(
            "pair",
            baseline: synthetic("base", trace, async: mode.isAsync("base")),
            contenders: [synthetic("other", trace, async: mode.isAsync("other"))],
            orderSeed: 31
        )])
        let result = try await mode.run(suite)
        let expected = reference ?? result

        for (record, original) in zip(result.benchmarks, expected.benchmarks) {
            let value = try #require(record.result)
            let original = try #require(original.result)
            #expect(value.calibration == original.calibration && value.samples == original.samples)
            #expect(value.batchMultipliers == original.batchMultipliers && value.statistics == original.statistics)
            #expect(
                value.execution
                    == (mode.isAsync(record.name.hasSuffix("/base") ? "base" : "other") ? .asynchronous : .synchronous)
            )
        }

        let names = Dictionary(uniqueKeysWithValues: result.benchmarks.map { ($0.id, $0.name) })
        let expectedNames = Dictionary(uniqueKeysWithValues: expected.benchmarks.map { ($0.id, $0.name) })
        #expect(
            result.executionOrder.map { names[$0.benchmarkID] }
                == expected.executionOrder.map { expectedNames[$0.benchmarkID] }
        )
        #expect(trace.cleanup == ["other", "base"] && trace.live == 0)
        _ = try result.document(provenance: suiteProvenance(result.identity))
        reference = expected
    }
}

@Test(arguments: [false, true]) @MainActor
func suiteProgressFollowsWholeUnitCleanup(async: Bool) async throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(benchmarks: [synthetic("solo", trace, async: async)], comparisons: [
        .init("pair", baseline: synthetic("base", trace, async: async), contenders: [synthetic("other", trace)]),
    ])
    var events: [String] = []
    var completedRecords: [BenchmarkRecord] = []
    var completedEstimates: [BenchmarkComparisonEstimate] = []
    let progress: (BenchmarkProgressEvent) -> Void = { event in
        MainActor.assertIsolated()
        switch event {
        case let .started(name):
            #expect(trace.live == 0)
            events.append("start " + name)
        case let .completed(records, comparison, estimates):
            #expect(trace.live == 0)
            #expect(trace.cleanup.count == completedRecords.count + records.count)
            #expect(comparison?.rounds.count == (records.count == 1 ? nil : 6))
            events.append("done " + (comparison?.name ?? records[0].name))
            completedRecords += records
            completedEstimates += estimates
        }
    }

    let configuration = try suiteConfiguration()
    let result = if async {
        try await BenchmarkRunner.runAsync(suite, configuration: configuration, progress: progress)
    } else {
        try BenchmarkRunner.run(suite, configuration: configuration, progress: progress)
    }

    #expect(events == ["start solo", "done solo", "start pair", "done pair"])
    #expect(completedRecords.map(\.id) == result.benchmarks.map(\.id))
    #expect(
        try completedEstimates == (result.document(provenance: suiteProvenance(result.identity))).comparisonEstimates
    )
}

@Test(arguments: [false, true], ["setup", "measurement", "teardown"]) @MainActor
func suiteProgressStopsOnFailure(async: Bool, phase: String) async throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(benchmarks: [synthetic("solo", trace)], comparisons: [
        .init("failing", baseline: synthetic("base", trace, async: async), contenders: [
            synthetic(
                "bad",
                trace,
                async: async,
                failSample: phase == "measurement" ? 0 : nil,
                failSetup: phase == "setup",
                failCleanup: phase == "teardown"
            ),
        ]),
        .init("later", baseline: synthetic("never", trace), contenders: [synthetic("also never", trace)]),
    ])
    var events: [String] = []
    let progress: (BenchmarkProgressEvent) -> Void = { event in
        MainActor.assertIsolated()
        switch event {
        case let .started(name): events.append("start " + name)
        case let .completed(records, _, _): events.append("done " + records[0].name)
        }
    }

    do {
        if async {
            _ = try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration(), progress: progress)
        } else {
            _ = try BenchmarkRunner.run(suite, configuration: suiteConfiguration(), progress: progress)
        }
        Issue.record("expected suite failure")
    } catch {
        #expect(events == ["start solo", "done solo", "start failing"])
        #expect(!trace.setups.contains("never"))
        #expect(trace.live == 0)
    }
}

@Test(arguments: [BenchmarkPhase.measurement, .teardown]) @MainActor
func cancellationDoesNotCompleteProgressUnit(phase: BenchmarkPhase) async throws {
    let trace = Trace()
    let suite = try BenchmarkSuite(comparisons: [
        .init(
            "cancel",
            baseline: synthetic("base", trace, async: true, cancelPhase: phase),
            contenders: [synthetic("other", trace)]
        ),
        .init("later", baseline: synthetic("never", trace), contenders: [synthetic("also never", trace)]),
    ])
    var events: [String] = []

    let task = Task { @MainActor in
        try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration(), progress: { event in
            switch event {
            case let .started(name): events.append(name)
            case .completed: Issue.record("cancelled unit must not complete")
            }
        })
    }
    await #expect(throws: BenchmarkExecutionError.self) { try await task.value }
    #expect(events == ["cancel"])
    #expect(trace.cleanup == ["other", "base"] && trace.live == 0)
}
