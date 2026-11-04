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

private func suiteConfiguration() throws -> BenchmarkConfiguration {
    try .init(samples: 6, targetSampleNanoseconds: 10, batchMultipliers: [1, 2], warmupIterations: 2,
              maximumCalibrationBatches: 2, maximumIterationsPerBatch: 8, statistics: .init(resamples: 20, maximumAttempts: 200))
}

private func suiteContract(_ execution: BenchmarkExecution = .synchronous) throws -> BenchmarkContract {
    try .init(workloadID: "integer/v1", operation: "one integer update", execution: execution, mutationScope: .immutable)
}

private func suiteProvenance(_ identity: BenchmarkRunIdentity) throws -> BenchmarkProvenance {
    try .init(identity: identity, operatingSystem: "test", architecture: "test", logicalProcessorCount: 1,
              toolchain: .unavailable(reason: "fixture"), buildConfiguration: .known("release"),
              sources: [.init(identifier: "criterion", revision: .unavailable(reason: "fixture"), dirty: nil)], commandLine: [])
}

private final class CollectionTrace {
    var setups: [String] = []
    var warmups: [(String, Int)] = []
    var batches: [BenchmarkExecutionReference] = []
    var iterations: [String: [Int]] = [:]
    var live = 0
}

private final class FixtureLifetime {
    let trace: CollectionTrace
    init(_ trace: CollectionTrace) {
        self.trace = trace; trace.live += 1
    }

    deinit { trace.live -= 1 }
}

private enum SuiteFailure: Error { case expected }
private func syntheticCase(_ name: String, trace: CollectionTrace, asynchronous: Bool = false, failSample: Int? = nil) throws -> BenchmarkCase {
    let prepare = {
        trace.setups.append(name)
        let fixture = FixtureLifetime(trace)
        var calls = 0
        return PreparedBenchmark(warmup: { count in
            _ = fixture.trace
            trace.warmups.append((name, count))
        }, batch: { count in
            _ = fixture.trace
            let index = calls - 1 // Calibration is the first call.
            calls += 1
            if index >= 0 {
                trace.batches.append(.init(caseName: name, sampleIndex: index))
                if index == failSample {
                    throw SuiteFailure.expected
                }
            }
            trace.iterations[name, default: []].append(count)
            return try .init(iterations: count, elapsedNanoseconds: UInt64(count * (name == "base" ? 20 : 10)))
        })
    }
    let benchmark = if asynchronous {
        Benchmark(name: name, body: .asynchronous {
            let value = prepare()
            return PreparedAsyncBenchmark(warmup: { try value.warmup($0) }, batch: {
                await Task.yield()
                return try value.batch($0)
            })
        })
    } else {
        Benchmark(name: name, body: .synchronous(prepare))
    }
    return try .init(benchmark, contract: suiteContract(asynchronous ? .asynchronous : .synchronous))
}

@Test func synchronousSuiteCollectsActualSeededRoundsAndReleasesFixtures() throws {
    let trace = CollectionTrace()
    let suite = try BenchmarkSuite(cases: [syntheticCase("other", trace: trace), syntheticCase("base", trace: trace),
                                           .init(unsupported: "gpu", contract: suiteContract(), reason: "no device")],
                                   comparisons: [.init("update", baseline: "base", contenders: ["other"], orderSeed: 17)])
    #expect(trace.setups.isEmpty)
    let result = try BenchmarkRunner.run(suite, configuration: suiteConfiguration())
    #expect(result.cases.map(\.name) == ["other", "base", "gpu"])
    #expect(result.executionOrder == trace.batches)
    #expect(trace.setups == ["base", "other"])
    #expect(trace.warmups.map(\.1) == [2, 2] && trace.live == 0)
    var random = BenchmarkRandom(seed: 17)
    for round in result.comparisons[0].rounds {
        var members = ["base", "other"]; random.shuffle(&members)
        #expect(round.executionOrder.map(\.caseName) == members)
    }
    let document = try result.document(provenance: suiteProvenance(result.identity))
    guard case let .available(median, lower, upper, rounds, _) = document.comparisonEstimates[0].estimate else {
        Issue.record("constant ratios should have an estimate"); return
    }
    #expect(median == 2 && lower == 2 && upper == 2 && rounds == 6)
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: document.json()) == document)
}

@Test func partialComparisonSelectionRunsIndependentlyWithoutUnselectedSetup() throws {
    let trace = CollectionTrace()
    let suite = try BenchmarkSuite(cases: [syntheticCase("base", trace: trace), syntheticCase("other", trace: trace)],
                                   comparisons: [.init("update", baseline: "base", contenders: ["other"])])
    let result = try BenchmarkRunner.run(suite, configuration: suiteConfiguration(), matching: { $0 == "other" })
    #expect(trace.setups == ["other"] && trace.live == 0)
    #expect(result.comparisons.isEmpty && result.cases.count == 1)
    #expect(result.executionOrder == trace.batches)
    #expect(throws: (any Error).self) { try BenchmarkRunner.run(suite, matching: { _ in false }) }
}

@Test @MainActor func nativeAsyncComparisonPreservesIsolationAndUsesTheSameRoundPolicy() async throws {
    let trace = CollectionTrace()
    let suite = try BenchmarkSuite(cases: [syntheticCase("base", trace: trace, asynchronous: true),
                                           syntheticCase("other", trace: trace, asynchronous: true)],
                                   comparisons: [.init("async", baseline: "base", contenders: ["other"])])
    #expect(throws: (any Error).self) { try BenchmarkRunner.run(suite, configuration: suiteConfiguration()) }
    #expect(trace.setups.isEmpty)
    let result = try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration(), comparisonSeed: 19)
    MainActor.assertIsolated()
    #expect(result.executionOrder == trace.batches && trace.live == 0)
    #expect(result.comparisons[0].ordering == .shuffledRoundsV1(seed: 19))
    let document = try result.document(provenance: suiteProvenance(result.identity))
    #expect(document.cases.allSatisfy { $0.result?.execution == .asynchronous })
}

@Test func comparisonFailureAbortsRemainingWorkAndReleasesAllFixtures() throws {
    let trace = CollectionTrace()
    let suite = try BenchmarkSuite(cases: [syntheticCase("base", trace: trace, failSample: 1),
                                           syntheticCase("other", trace: trace), syntheticCase("later", trace: trace)],
                                   comparisons: [.init("update", baseline: "base", contenders: ["other"])])
    do {
        _ = try BenchmarkRunner.run(suite, configuration: suiteConfiguration())
        Issue.record("expected failure")
    } catch let error as BenchmarkExecutionError {
        #expect(error.benchmark == "base" && error.phase == .measurement)
        #expect(error.underlying is SuiteFailure)
    }
    #expect(!trace.setups.contains("later") && trace.live == 0)
    #expect(trace.batches.last == .init(caseName: "base", sampleIndex: 1))
}

@Test @MainActor func asyncComparisonFailureAndSmokeHaveDistinctBoundaries() async throws {
    let trace = CollectionTrace()
    let suite = try BenchmarkSuite(cases: [syntheticCase("base", trace: trace, asynchronous: true, failSample: 0),
                                           syntheticCase("other", trace: trace, asynchronous: true),
                                           syntheticCase("later", trace: trace)],
                                   comparisons: [.init("async", baseline: "base", contenders: ["other"])])
    await #expect(throws: (any Error).self) { try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration()) }
    #expect(!trace.setups.contains("later") && trace.live == 0)
    let smokeTrace = CollectionTrace()
    let smokeSuite = try BenchmarkSuite(cases: [syntheticCase("a", trace: smokeTrace),
                                                syntheticCase("b", trace: smokeTrace, asynchronous: true),
                                                .init(unsupported: "gpu", contract: suiteContract(), reason: "no backend")])
    try await BenchmarkRunner.smokeAsync(smokeSuite, iterations: 3)
    #expect(smokeTrace.setups == ["a", "b"] && smokeTrace.warmups.map(\.1) == [3, 3])
    #expect(smokeTrace.batches.isEmpty && smokeTrace.iterations.isEmpty && smokeTrace.live == 0)
}

@Test func suiteRegistrationRejectsInvalidComparisonContractsWithoutSetup() throws {
    let trace = CollectionTrace()
    let a = try syntheticCase("base", trace: trace)
    let b = try syntheticCase("other", trace: trace, asynchronous: true)
    #expect(throws: (any Error).self) { try BenchmarkSuite(cases: [a, a]) }
    #expect(throws: (any Error).self) {
        try BenchmarkSuite(cases: [a, b], comparisons: [.init("invalid", baseline: "base", contenders: ["other"])])
    }
    let grouped = try BenchmarkCase.group("group", cases: [a])
    #expect(grouped[0].name == "group/base" && trace.setups.isEmpty)
}

@Test func seededRoundEvidenceRejectsAlteredChronologyEvenWhenTimelineMatches() throws {
    let trace = CollectionTrace()
    let suite = try BenchmarkSuite(cases: [syntheticCase("base", trace: trace), syntheticCase("other", trace: trace)],
                                   comparisons: [.init("update", baseline: "base", contenders: ["other"], orderSeed: 17)])
    let result = try BenchmarkRunner.run(suite, configuration: suiteConfiguration())
    let original = result.comparisons[0]
    var rounds = original.rounds
    rounds[0] = .init(id: rounds[0].id, multiplier: rounds[0].multiplier, executionOrder: rounds[0].executionOrder.reversed())
    let altered = BenchmarkComparison(id: original.id, name: original.name, baseline: original.baseline, contenders: original.contenders,
                                      rounds: rounds, ordering: original.ordering)
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: suiteProvenance(result.identity), cases: result.cases,
                              executionOrder: rounds.flatMap(\.executionOrder), comparisons: [altered])
    }
}

@Test @MainActor func cancellationInAsyncComparisonAbortsSuiteAndReleasesFixtures() async throws {
    final class State { var live = 0; var calls = 0; var later = false }
    final class Input {
        let state: State
        init(_ state: State) {
            self.state = state; state.live += 1
        }

        deinit { state.live -= 1 }
    }
    let state = State()
    let contract = try suiteContract(.asynchronous)
    let suite = try BenchmarkSuite(cases: [
        .init(Benchmark("base", setup: { Input(state) }) { input in
            MainActor.assertIsolated()
            await Task.yield()
            MainActor.assertIsolated()
            input.state.calls += 1
            // One warmup, one calibration, then the first measurement batch.
            if input.state.calls == 4 {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return input.state.calls
        }, contract: contract),
        .init(Benchmark("other", setup: { Input(state) }) { input in
            await Task.yield(); return input.state.calls
        }, contract: contract),
        .init(Benchmark("later", setup: { state.later = true; return 1 }) { $0 }, contract: suiteContract()),
    ], comparisons: [.init("cancel", baseline: "base", contenders: ["other"])])
    let task = Task { @MainActor in try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration()) }
    do { _ = try await task.value; Issue.record("expected cancellation") }
    catch let failure as BenchmarkExecutionError {
        #expect(failure.phase == .measurement && failure.underlying is CancellationError)
    }
    #expect(state.live == 0 && !state.later)
}
