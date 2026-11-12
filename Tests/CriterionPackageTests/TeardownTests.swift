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

private enum CleanupFailure: Error {
    case setup
    case operation
    case close
}

private struct Identity: BenchmarkOperation {
    func run(_ input: Int) -> Int {
        input
    }
}

private struct AsyncIdentity: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: Int) async -> Int {
        input
    }
}

@Test func directClosureAndConcreteMeasurementsTeardownAfterSuccessAndFailure() throws {
    var closed: [Int] = []
    _ = try BenchmarkRunner.measure(
        "closure",
        configuration: suiteConfiguration(),
        setup: { 1 },
        teardown: { closed.append($0) }
    ) { $0 + 1 }
    _ = try BenchmarkRunner.measure(
        "concrete",
        configuration: suiteConfiguration(),
        setup: { 2 },
        teardown: { closed.append($0) },
        operation: Identity()
    )
    #expect(closed == [1, 2])

    do {
        _ = try BenchmarkRunner.measure(
            "failed",
            configuration: suiteConfiguration(),
            setup: { 3 },
            teardown: {
                closed.append($0)
                throw CleanupFailure.close
            }
        ) { _ throws(CleanupFailure) -> Int in throw .operation }
        Issue.record("expected failure")
    } catch let error as BenchmarkCleanupError {
        #expect((error.primary as? BenchmarkExecutionError)?.phase == .warmup)
        #expect(error.cleanupFailures.count == 1 && error.cleanupFailures[0].underlying is CleanupFailure)
    }
    #expect(closed == [1, 2, 3])

    #expect(throws: (any Error).self) {
        try BenchmarkRunner.measure(
            "setup-failed",
            configuration: suiteConfiguration(),
            setup: { () throws -> Int in throw CleanupFailure.setup },
            teardown: { closed.append($0) },
            operation: Identity()
        )
    }
    #expect(closed == [1, 2, 3])
}

@Test @MainActor func directAsyncClosureAndConcreteMeasurementsPreserveTeardownIsolationAndErrors() async throws {
    var closed: [Int] = []
    _ = try await BenchmarkRunner.measureAsync("closure", configuration: suiteConfiguration(), setup: { 1 }, teardown: {
        MainActor.assertIsolated()
        await Task.yield()
        closed.append($0)
    }) { value in
        await Task.yield()
        return value
    }
    _ = try await BenchmarkRunner.measureAsync(
        "concrete",
        configuration: suiteConfiguration(),
        setup: { 2 },
        teardown: { closed.append($0) },
        operation: AsyncIdentity()
    )

    await #expect(throws: BenchmarkCleanupError.self) {
        try await BenchmarkRunner.measureAsync(
            "failed",
            configuration: suiteConfiguration(),
            setup: { 3 },
            teardown: {
                closed.append($0)
                throw CleanupFailure.close
            }
        ) { _ async throws(CleanupFailure) -> Int in throw .operation }
    }
    #expect(closed == [1, 2, 3])
}

@Test func teardownOnlyFailureAbortsBeforeLaterSetupAndSetupFailureDoesNotTeardown() throws {
    var closed = 0
    var later = false
    let benchmark = Benchmark("first", setup: { 1 }, teardown: { _ in
        closed += 1
        throw CleanupFailure.close
    }) { $0 }
    let next = Benchmark("later", setup: {
        later = true
        return 1
    }) { $0 }
    do {
        _ = try BenchmarkRunner.run([benchmark, next], configuration: suiteConfiguration())
        Issue.record("expected teardown failure")
    } catch let error as BenchmarkExecutionError {
        #expect(error.phase == .teardown && error.benchmark == "first")
    }
    #expect(closed == 1 && !later)

    let invalid = Benchmark(
        "setup",
        setup: { () throws -> Int in throw CleanupFailure.setup },
        teardown: { _ in closed += 1 }
    ) { $0 }
    #expect(throws: (any Error).self) { try BenchmarkRunner.smoke([invalid]) }
    #expect(closed == 1)
}

@Test @MainActor func cancellationDuringSuccessfulSetupStillRunsTeardown() async throws {
    final class State {
        var setups = 0
        var operations = 0
        var closes = 0
        var wasCancelled = false
    }

    for asynchronous in [false, true] {
        let state = State()
        let benchmark = if asynchronous {
            Benchmark("async", setup: {
                await Task.yield()
                state.setups += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return 1
            }, teardown: { _ in
                MainActor.assertIsolated()
                state.closes += 1
                state.wasCancelled = Task.isCancelled
            }) { value in
                state.operations += 1
                return value
            }
        } else {
            Benchmark("sync", setup: {
                state.setups += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return 1
            }, teardown: { _ in
                state.closes += 1
                state.wasCancelled = Task.isCancelled
            }) { value in
                state.operations += 1
                return value
            }
        }

        let task = Task { @MainActor in try await BenchmarkRunner.smokeAsync([benchmark]) }
        await #expect(throws: BenchmarkExecutionError.self) { try await task.value }
        #expect(state.setups == 1 && state.operations == 0 && state.closes == 1 && state.wasCancelled)
    }
}

@Test @MainActor func cancellationInComparisonMeasurementTearsDownEveryMember() async throws {
    final class State {
        var calls = 0
        var closed: [String] = []
        var later = false
    }

    let state = State()
    let first = Benchmark("a", setup: { 1 }, teardown: { _ in state.closed.append("a") }) { value in
        MainActor.assertIsolated()
        await Task.yield()
        state.calls += 1
        if state.calls == 4 {
            withUnsafeCurrentTask { $0?.cancel() }
        }
        return value
    }
    let second = Benchmark("b", setup: { 2 }, teardown: { _ in state.closed.append("b") }) { value in
        await Task.yield()
        return value
    }
    let suite = try BenchmarkSuite(comparisons: [
        .init(baseline: first, contenders: [second]),
        .init(baseline: Benchmark("later", setup: {
            state.later = true
            return 1
        }) { $0 }, contenders: [second]),
    ])

    let task = Task { @MainActor in try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration()) }
    await #expect(throws: BenchmarkExecutionError.self) { try await task.value }
    #expect(state.closed == ["b", "a"] && !state.later)
}

@Test @MainActor func setupFreeDefinitionsAndUnmeasuredTeardownWorkInSmokeRuns() async throws {
    var calls = 0
    var closes = 0
    let benchmark = Benchmark("no-input", teardown: { closes += 1 }) {
        calls += 1
        return calls
    }
    try BenchmarkRunner.smoke([benchmark, benchmark], iterations: 3)
    #expect(calls == 6 && closes == 2)

    let asynchronous = Benchmark("async-no-input", teardown: {
        await Task.yield()
        closes += 1
    }) {
        MainActor.assertIsolated()
        await Task.yield()
        calls += 1
        return calls
    }
    try await BenchmarkRunner.smokeAsync([asynchronous], iterations: 2)
    #expect(calls == 8 && closes == 3)
}

@Test @MainActor func cancellationDuringLastTeardownPreventsSuccessWithoutSkippingCleanup() async throws {
    final class State { var closed = false }

    for comparison in [false, true] {
        let state = State()
        let benchmark = Benchmark("last", setup: { 1 }, teardown: { _ in
            await Task.yield()
            state.closed = true
            withUnsafeCurrentTask { $0?.cancel() }
        }) { value in
            await Task.yield()
            return value
        }
        let suite = try comparison
            ? BenchmarkSuite(comparisons: [.init(baseline: benchmark, contenders: [benchmark])])
            : BenchmarkSuite(benchmarks: [benchmark])

        let task = Task { @MainActor in try await BenchmarkRunner.runAsync(suite, configuration: suiteConfiguration()) }
        do {
            _ = try await task.value
            Issue.record("cancelled teardown must not return success")
        } catch let failure as BenchmarkExecutionError {
            #expect(failure.phase == .teardown && failure.underlying is CancellationError)
        }
        #expect(state.closed)
    }
}
