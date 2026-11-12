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
import Testing

private func asyncConfiguration(warmup: Int = 1) throws -> BenchmarkConfiguration {
    try .init(
        samples: 4,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        warmupIterations: warmup,
        maximumCalibrationBatches: 1,
        maximumIterationsPerBatch: 8,
        statistics: .init(resamples: 20, maximumAttempts: 200)
    )
}

private final class AsyncState {
    let check: () -> Void
    let taskHash: Int?
    var setups = 0
    var calls = 0
    var inputs = 0
    var outputs = 0
    var destroyed = 0
    var failAt: Int?

    init(check: @escaping () -> Void = {}) {
        self.check = check
        taskHash = withUnsafeCurrentTask { $0?.hashValue }
    }

    func enter() {
        check()
        #expect(withUnsafeCurrentTask { $0?.hashValue } == taskHash)
        #expect(outputs == 0 && inputs == 1)
        calls += 1
    }
}

private final class AsyncInput {
    let state: AsyncState

    init(_ state: AsyncState) {
        self.state = state
        state.inputs += 1
    }

    deinit {
        state.check()
        state.inputs -= 1
    }
}

private final class AsyncOutput {
    let state: AsyncState

    init(_ state: AsyncState) {
        self.state = state
        state.outputs += 1
    }

    deinit {
        state.check()
        state.outputs -= 1
        state.destroyed += 1
    }
}

private enum AsyncFailure: Error, Equatable { case rejected(Int) }

private struct AsyncTokenOperation: AsyncBenchmarkOperation {
    let captured: AsyncState?

    init(captured: AsyncState? = nil) {
        self.captured = captured
    }

    nonisolated(nonsending) func run(_ input: AsyncInput) async throws(AsyncFailure) -> AsyncOutput {
        if let captured {
            #expect(captured === input.state)
        }
        input.state.enter()
        await Task.yield()
        input.state.check()
        if input.state.calls == input.state.failAt {
            throw .rejected(input.state.calls)
        }
        return AsyncOutput(input.state)
    }
}

@Test @MainActor
func asyncDefinitionsPreserveMainActorFixtureTaskAndOutputLifetimes() async throws {
    let state = AsyncState { MainActor.assertIsolated() }
    let benchmark = Benchmark(
        "async",
        setup: {
            MainActor.assertIsolated()
            #expect(state.inputs == 0)
            state.setups += 1
            await Task.yield()
            MainActor.assertIsolated()
            return AsyncInput(state)
        },
        operation: AsyncTokenOperation(captured: state)
    )
    #expect(benchmark.name == "async" && benchmark.execution == .asynchronous && state.setups == 0)

    let config = try asyncConfiguration()
    let results = try await BenchmarkRunner.runAsync(
        BenchmarkGroup("group", benchmarks: [benchmark]),
        configuration: config
    )
    let result = try #require(results.first)
    #expect(result.name == "group/async" && result.execution == .asynchronous)

    let expected
        = config.warmupIterations
        + result.calibration.observations.map(\.iterations).reduce(0, +)
        + result.samples.map(\.iterations).reduce(0, +)
    #expect(state.setups == 1 && state.calls == expected && state.destroyed == expected)
    #expect(state.inputs == 0 && state.outputs == 0)
}

private actor BenchmarkActor {
    func exercise() async throws {
        let state = AsyncState { self.assertIsolated() }
        let cases = [Benchmark("closure", setup: { AsyncInput(state) }) { input in
            input.state.enter()
            await Task.yield()
            self.assertIsolated()
            return AsyncOutput(input.state)
        }, Benchmark("concrete", setup: { AsyncInput(state) }, operation: AsyncTokenOperation())]
        try await BenchmarkRunner.smokeAsync(cases, iterations: 3)
        #expect(state.calls == 6 && state.destroyed == 6 && state.inputs == 0)

        let direct = try await forwardedAsyncMeasure(setup: { AsyncInput(state) }) { input in
            input.state.enter()
            await Task.yield()
            self.assertIsolated()
            return AsyncOutput(input.state)
        }
        #expect(direct.execution == .asynchronous)

        _ = try await BenchmarkRunner.measureAsync(
            "concrete",
            configuration: asyncConfiguration(),
            setup: { AsyncInput(state) },
            operation: AsyncTokenOperation()
        )
        #expect(state.inputs == 0 && state.outputs == 0 && state.calls == state.destroyed)
    }
}

private func forwardedAsyncMeasure<Input, Failure: Error>(
    isolation: isolated (any Actor)? = #isolation,
    setup: nonisolated(nonsending) () async throws -> Input,
    operation: nonisolated(nonsending) (Input) async throws(Failure) -> some Any
) async throws -> BenchmarkResult {
    // Parameters are nonescaping: this fails to compile if the direct path
    // ever starts storing setup/operation for implementation convenience.
    try await BenchmarkRunner.measureAsync(
        "forwarded",
        configuration: asyncConfiguration(),
        isolation: isolation,
        setup: setup,
        operation: operation
    )
}

@Test func customActorAndNonescapingAsyncPathsAcceptNonSendableValues() async throws {
    try await BenchmarkActor().exercise()
}

@Test @MainActor func mixedSuitesSelectBeforeSetupAndKeepSyncExecution() async throws {
    var syncSetups = 0
    var asyncSetups = 0
    let sync = Benchmark("sync", setup: {
        syncSetups += 1
        return 1
    }) { $0 + 1 }
    let async = Benchmark("async", setup: {
        asyncSetups += 1
        return 1
    }) { value in
        await Task.yield()
        return value + 1
    }
    #expect(sync.execution == .synchronous && async.execution == .asynchronous)

    #expect(throws: BenchmarkError.requiresAsyncRunner("async")) {
        try BenchmarkRunner.run([sync, async], configuration: asyncConfiguration())
    }
    #expect(throws: BenchmarkError.requiresAsyncRunner("async")) { try BenchmarkRunner.smoke([sync, async]) }
    #expect(syncSetups == 0 && asyncSetups == 0)

    let onlySync = try BenchmarkRunner.run(
        [sync, async],
        configuration: asyncConfiguration(),
        matching: { $0 == "sync" }
    )
    #expect(onlySync.map(\.execution) == [.synchronous] && asyncSetups == 0)

    let mixed = try await BenchmarkRunner.runAsync([sync, async], configuration: asyncConfiguration())
    #expect(mixed.map(\.name) == ["sync", "async"])
    #expect(mixed.map(\.execution) == [.synchronous, .asynchronous])
    #expect(syncSetups == 2 && asyncSetups == 1)

    try await BenchmarkRunner.smokeAsync([sync, async], matching: { _ in false })
    #expect(syncSetups == 2 && asyncSetups == 1)
}

@Test @MainActor func asyncCollectorUsesIdenticalCalibrationScheduleAndAnalysisPolicy() async throws {
    let config = try BenchmarkConfiguration(
        samples: 6,
        targetSampleNanoseconds: 1000,
        batchMultipliers: [1, 2],
        warmupIterations: 7,
        statistics: .init(resamples: 20)
    )
    var warmup: [Int] = []
    var batches: [Int] = []

    let async = try await MeasurementEngine.collectAsync(name: "known", configuration: config, warmup: {
        warmup.append($0)
        await Task.yield()
    }) {
        batches.append($0)
        await Task.yield()
        return try BatchObservation(iterations: $0, elapsedNanoseconds: UInt64(5 + 10 * $0))
    }
    let sync = try MeasurementEngine.collect(name: "known", configuration: config, warmup: { _ in }) {
        try BatchObservation(iterations: $0, elapsedNanoseconds: UInt64(5 + 10 * $0))
    }

    #expect(warmup == [7])
    #expect(batches == async.calibration.observations.map(\.iterations) + async.samples.map(\.iterations))
    #expect(async.calibration == sync.calibration && async.samples == sync.samples)
    #expect(async.batchMultipliers == sync.batchMultipliers && async.statistics == sync.statistics)
    #expect(async.execution == .asynchronous && sync.execution == .synchronous)

    let capped = try await MeasurementEngine.calibrateAsync(configuration: .init(
        samples: 2,
        targetSampleNanoseconds: .max,
        batchMultipliers: [1, 2],
        maximumIterationsPerBatch: 20
    )) { try BatchObservation(iterations: $0, elapsedNanoseconds: 0) }
    #expect(capped.observations.map(\.iterations) == [1, 10] && capped.termination == .iterationLimit)
}

@Test @MainActor func asyncFailuresAbortSuiteWithPhaseAndReleaseState() async throws {
    for phase in [BenchmarkPhase.setup, .warmup, .calibration, .measurement] {
        let state = AsyncState { MainActor.assertIsolated() }
        state.failAt = phase == .measurement ? 3 : 1
        var later = false
        let benchmark = Benchmark("failure", setup: {
            await Task.yield()
            if phase == .setup {
                throw AsyncFailure.rejected(0)
            }
            return AsyncInput(state)
        }, operation: AsyncTokenOperation())
        let next = Benchmark("later", setup: {
            later = true
            return 1
        }) { $0 }

        do {
            _ = try await BenchmarkRunner.runAsync(
                [benchmark, next],
                configuration: asyncConfiguration(warmup: phase == .warmup ? 1 : 0)
            )
            Issue.record("incomplete async execution succeeded")
        } catch let error as BenchmarkExecutionError {
            #expect(error.benchmark == "failure" && error.phase == phase)
            #expect(error.underlying as? AsyncFailure == .rejected(phase == .setup ? 0 : state.calls))
        }
        #expect(!later && state.inputs == 0 && state.outputs == 0)
        #expect(state.destroyed == max(0, state.calls - 1))
    }
}

private nonisolated(nonsending) func typedAsyncKernel(_ input: Int) async throws(AsyncFailure) -> Int {
    await Task.yield()
    if input < 0 {
        throw .rejected(input)
    }
    return input + 1
}

private struct NeverAsync: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: Int) async -> Int {
        input + 1
    }
}

private struct UntypedAsync: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: Int) async throws -> Int {
        try await typedAsyncKernel(input)
    }
}

@Test func typedAsyncRepetitionAndFailureInferenceRemainConcrete() async throws {
    func requireFailure<Operation: AsyncBenchmarkOperation>(_: Operation, _: Operation.Failure.Type) {}

    requireFailure(AsyncTokenOperation(), AsyncFailure.self)
    requireFailure(NeverAsync(), Never.self)
    requireFailure(UntypedAsync(), (any Error).self)

    nonisolated(nonsending) func repeated(_ input: Int) async throws(AsyncFailure) {
        try await AsyncOperationLoop.repeatOperations(input, iterations: 3, operation: typedAsyncKernel)
    }
    do {
        try await repeated(-7)
        Issue.record("typed async loop succeeded")
    } catch { #expect(error == .rejected(-7)) }

    let result = try await BenchmarkRunner.measureAsync(
        "never",
        configuration: asyncConfiguration(),
        setup: { 1 },
        operation: NeverAsync()
    )
    #expect(result.execution == .asynchronous)

    let untyped = Benchmark("untyped", setup: { 1 }, operation: UntypedAsync())
    try await BenchmarkRunner.smokeAsync([untyped])
    let typed = Benchmark("typed", setup: { -7 }, operation: typedAsyncKernel)
    do {
        try await BenchmarkRunner.smokeAsync([typed])
        Issue.record("typed async closure succeeded")
    } catch let error as BenchmarkExecutionError {
        #expect(error.phase == .smoke && error.underlying as? AsyncFailure == .rejected(-7))
    }
}

@Test @MainActor func asyncCancellationBeforeSetupAndDuringLastBatchAborts() async {
    let checked = await Task { @MainActor in
        withUnsafeCurrentTask { $0?.cancel() }
        var setup = false
        do {
            try await BenchmarkRunner.smokeAsync([Benchmark("cancel", setup: {
                setup = true
                return 1
            }) { value in
                await Task.yield()
                return value
            }])
            return false
        } catch let error as BenchmarkExecutionError {
            return !setup && error.phase == .setup && error.underlying is CancellationError
        } catch { return false }
    }.value
    #expect(checked)

    let finalBatch = await Task { @MainActor in
        var batches = 0
        do {
            _ = try await MeasurementEngine.collectAsync(name: "cancel-last", configuration: .init(
                samples: 2,
                targetSampleNanoseconds: 1,
                batchMultipliers: [1, 2],
                warmupIterations: 0,
                maximumCalibrationBatches: 1,
                statistics: .init(resamples: 20)
            ), warmup: { _ in }) { count in
                await Task.yield()
                batches += 1
                if batches == 3 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return try BatchObservation(iterations: count, elapsedNanoseconds: 10)
            }
            return false
        } catch let error as BenchmarkExecutionError {
            return batches == 3 && error.phase == .measurement && error.underlying is CancellationError
        } catch { return false }
    }.value
    #expect(finalBatch)
}

@Test @MainActor func cancellationInsideSuspendingOperationReleasesFixtureAndStopsSuite() async {
    let checked = await Task { @MainActor in
        let state = AsyncState { MainActor.assertIsolated() }
        var later = false
        let operation = Benchmark("cooperative", setup: { AsyncInput(state) }) { input async throws -> AsyncOutput in
            input.state.enter()
            await Task.yield()
            withUnsafeCurrentTask { $0?.cancel() }
            try Task.checkCancellation()
            return AsyncOutput(input.state)
        }

        do {
            try await BenchmarkRunner.smokeAsync([operation, Benchmark("later", setup: {
                later = true
                return 1
            }) { $0 }])
            return false
        } catch let error as BenchmarkExecutionError {
            return error.phase == .smoke && error.underlying is CancellationError
                && state.calls == 1 && state.inputs == 0 && state.outputs == 0 && !later
        } catch { return false }
    }.value
    #expect(checked)
}

@Test func explicitActorParameterPreservesNonSendableSetupAndOperations() async throws {
    let actor = BenchmarkActor()
    let result = try await BenchmarkRunner.measureAsync(
        "explicit-actor",
        configuration: asyncConfiguration(),
        isolation: actor,
        setup: {
            actor.assertIsolated()
            return AsyncInput(AsyncState { actor.assertIsolated() })
        }
    ) { input in
        input.state.enter()
        await Task.yield()
        actor.assertIsolated()
        return AsyncOutput(input.state)
    }
    #expect(result.execution == .asynchronous)
}
