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

private enum Failure: Error {
    case expected
}

private func smallConfiguration(warmup: Int = 2, calibrationBatches: Int = 2) throws -> BenchmarkConfiguration {
    try .init(
        samples: 4,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        warmupIterations: warmup,
        maximumCalibrationBatches: calibrationBatches,
        maximumIterationsPerBatch: 16,
        statistics: .init(resamples: 20, maximumAttempts: 200)
    )
}

@Test
func deterministicScheduleBalancesEachCompleteBlock() throws {
    let config = try BenchmarkConfiguration(samples: 32, batchMultipliers: [1, 2, 3])
    let schedule = MeasurementEngine.schedule(config)
    #expect(schedule == MeasurementEngine.schedule(config))
    for start in stride(from: 0, to: 30, by: 3) {
        #expect(schedule[start ..< start + 3].sorted() == [1, 2, 3])
    }
    let counts = [1, 2, 3].map { value in schedule.filter { $0 == value }.count }
    #expect(try #require(counts.max()) - #require(counts.min()) <= 1)
    #expect(
        try schedule != MeasurementEngine.schedule(.init(samples: 32, batchMultipliers: [1, 2, 3], scheduleSeed: 42))
    )

    var random = BenchmarkRandom(seed: 0)
    #expect(random.next() == 0xE220_A839_7B1D_CDAF)
    #expect(random.next() == 0x6E78_9E6A_A1B9_65F4)
}

@Test
func calibrationRecordsOnlyMeasuredCountsAndHonorsBothLimits() throws {
    let config = try BenchmarkConfiguration(samples: 4, targetSampleNanoseconds: 1000, batchMultipliers: [1, 2])
    let record = try MeasurementEngine.calibrate(configuration: config) {
        try BatchObservation(iterations: $0, elapsedNanoseconds: UInt64($0 * 10))
    }
    #expect(record.observations.map(\.iterations) == [1, 16, 48, 96])
    #expect(record.baseIterations == 96 && record.targetNanoseconds == 500)
    #expect(record.termination == .targetReached)

    let capped = try BenchmarkConfiguration(
        samples: 2,
        targetSampleNanoseconds: .max,
        batchMultipliers: [1, 2],
        maximumIterationsPerBatch: 20
    )
    let limit = try MeasurementEngine.calibrate(configuration: capped) {
        try BatchObservation(iterations: $0, elapsedNanoseconds: 0)
    }
    #expect(limit.observations.map(\.iterations) == [1, 10])
    #expect(limit.baseIterations == 10 && limit.termination == .iterationLimit)

    let bounded = try BenchmarkConfiguration(
        samples: 2,
        targetSampleNanoseconds: .max,
        batchMultipliers: [1, 2],
        maximumCalibrationBatches: 1
    )
    let budget = try MeasurementEngine.calibrate(configuration: bounded) {
        try BatchObservation(iterations: $0, elapsedNanoseconds: 0)
    }
    #expect(budget.observations.count == 1 && budget.baseIterations == 1 && budget.termination == .batchLimit)
}

@Test
func engineSeparatesWarmupCalibrationAndSamples() throws {
    let config = try BenchmarkConfiguration(
        samples: 6,
        targetSampleNanoseconds: 1000,
        batchMultipliers: [1, 2],
        warmupIterations: 7,
        statistics: .init(resamples: 20)
    )
    var warmups: [Int] = []
    var batches: [Int] = []

    let result = try MeasurementEngine.collect(name: "known", configuration: config, warmup: { warmups.append($0) }) {
        batches.append($0)
        return try BatchObservation(iterations: $0, elapsedNanoseconds: UInt64(5 + 10 * $0))
    }

    #expect(warmups == [7])
    #expect(batches == result.calibration.observations.map(\.iterations) + result.samples.map(\.iterations))
    #expect(result.samples.map(\.iterations) == result.batchMultipliers.map { $0 * result.calibration.baseIterations })
    #expect(result.samples.count == 6)
    #expect(result.statistics.regression.fit?.slopeNanoseconds == 10)
}

@Test
func deferredSetupFilteringFixtureAndOutputLifetimes() throws {
    final class State {
        var setups = 0
        var calls = 0
        var liveOutputs = 0
        var liveInputs = 0
    }

    final class Input {
        let state: State

        init(_ state: State) {
            self.state = state
            state.liveInputs += 1
        }

        deinit { state.liveInputs -= 1 }
    }

    final class Output {
        let state: State

        init(_ state: State) {
            self.state = state
            state.liveOutputs += 1
        }

        deinit { state.liveOutputs -= 1 }
    }

    let state = State()
    let selected = Benchmark("selected", setup: {
        state.setups += 1
        return Input(state)
    }) { input in
        #expect(input.state === state)
        #expect(state.liveOutputs == 0 && state.liveInputs == 1)
        state.calls += 1
        return Output(state)
    }
    let rejected = Benchmark("rejected", setup: { () throws -> Int in throw Failure.expected }) { $0 + 1 }
    let group = BenchmarkGroup("group", benchmarks: [selected, rejected])
    #expect(group.benchmarks.map(\.name) == ["selected", "rejected"])
    #expect(state.setups == 0)

    let config = try smallConfiguration()
    let result = try #require(
        BenchmarkRunner.run(group, configuration: config, matching: { $0 == "group/selected" }).first
    )
    #expect(state.setups == 1)

    let expected
        = config.warmupIterations
        + result.calibration.observations.map(\.iterations).reduce(0, +)
        + result.samples.map(\.iterations).reduce(0, +)
    #expect(state.calls == expected)
    #expect(state.liveOutputs == 0 && state.liveInputs == 0)
    #expect(result.name == "group/selected")
}

@Test
func directNonescapingPathAndUserLoopUnitRemainDistinct() throws {
    var calls = 0
    var updates = 0
    // A nonescaping parameter cannot accidentally be stored by the direct API.
    func direct(operation: (Int) -> Int) throws -> BenchmarkResult {
        try BenchmarkRunner.measure(
            "ten-updates",
            configuration: smallConfiguration(),
            setup: { 10 },
            operation: operation
        )
    }

    let result = try direct { count in
        calls += 1
        for _ in 0 ..< count {
            updates += 1
        }
        return updates
    }

    let expected
        = result.configuration.warmupIterations
        + result.calibration.observations.map(\.iterations).reduce(0, +)
        + result.samples.map(\.iterations).reduce(0, +)
    #expect(calls == expected && updates == 10 * expected)
    #expect(result.samples.allSatisfy {
        $0.nanosecondsPerOperation == Double($0.elapsedNanoseconds) / Double($0.iterations)
    })
}

private struct AddOne: BenchmarkOperation {
    func run(_ input: Int) -> Int {
        input + 1
    }
}

@Test
func concreteOperationAndSmokePathsAreUsable() throws {
    var setups = 0
    let benchmark = Benchmark("concrete", setup: {
        setups += 1
        return 49
    }, operation: AddOne())
    try BenchmarkRunner.smoke([benchmark], iterations: 3)
    #expect(setups == 1)
    #expect(try BenchmarkRunner.run([benchmark], configuration: smallConfiguration()).count == 1)
    #expect(setups == 2)

    let direct = try BenchmarkRunner.measure(
        "direct-concrete",
        configuration: smallConfiguration(),
        setup: { 49 },
        operation: AddOne()
    )
    #expect(direct.samples.count == 4)

    #expect(throws: (any Error).self) { try BenchmarkRunner.smoke([benchmark], iterations: 0) }
    #expect(try BenchmarkRunner.run([benchmark, benchmark], matching: { _ in false }).isEmpty)
    #expect(setups == 2)
}

@Test
func suiteStopsOnSetupOrOperationThrow() throws {
    for failsInSetup in [true, false] {
        var laterSetup = false
        var calls = 0
        let failing = Benchmark("failure", setup: { () throws -> Int in
            if failsInSetup {
                throw Failure.expected
            }
            return 1
        }) { _ throws -> Int in
            calls += 1
            throw Failure.expected
        }
        let later = Benchmark("later", setup: {
            laterSetup = true
            return 1
        }) { $0 }

        do {
            _ = try BenchmarkRunner.run([failing, later], configuration: smallConfiguration())
            Issue.record("execution unexpectedly succeeded")
        } catch let error as BenchmarkExecutionError {
            #expect(error.benchmark == "failure")
            #expect(error.phase == (failsInSetup ? .setup : .warmup))
            #expect(error.underlying is Failure)
        }
        #expect(!laterSetup && calls == (failsInSetup ? 0 : 1))
    }
}

@Test
func incompleteCalibrationAndMeasurementBatchesThrowWithContext() throws {
    for failDuringCalibration in [true, false] {
        var batches = 0
        do {
            _ = try MeasurementEngine.collect(
                name: "failure",
                configuration: smallConfiguration(warmup: 0),
                warmup: { _ in }
            ) {
                batches += 1
                if failDuringCalibration || batches == 2 {
                    throw Failure.expected
                }
                return try BatchObservation(iterations: $0, elapsedNanoseconds: 10)
            }
            Issue.record("execution unexpectedly succeeded")
        } catch let error as BenchmarkExecutionError {
            #expect(error.phase == (failDuringCalibration ? .calibration : .measurement))
            #expect(error.underlying is Failure)
        }
        #expect(batches == (failDuringCalibration ? 1 : 2))
    }
}

@Test
func cooperativeCancellationStopsBeforeFixtureSetup() async {
    let checked = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        var setup = false
        do {
            try BenchmarkRunner.smoke([Benchmark("cancel", setup: {
                setup = true
                return 1
            }) { $0 }])
            return false
        } catch let error as BenchmarkExecutionError {
            return !setup && error.phase == .setup && error.underlying is CancellationError
        } catch { return false }
    }.value
    #expect(checked)
}

@Test
func throwingPartwayThroughMeasurementReleasesOutputsAndFixture() throws {
    final class State {
        var calls = 0
        var inputs = 0
        var outputs = 0
        var releases = 0
    }

    final class Input {
        let state: State

        init(_ state: State) {
            self.state = state
            state.inputs += 1
        }

        deinit { state.inputs -= 1 }
    }

    final class Output {
        let state: State

        init(_ state: State) {
            self.state = state
            state.outputs += 1
        }

        deinit {
            state.outputs -= 1
            state.releases += 1
        }
    }

    let state = State()
    let operation = Benchmark("partial", setup: { Input(state) }) { input throws -> Output in
        input.state.calls += 1
        #expect(state.outputs == 0)
        if state.calls == 3 {
            throw Failure.expected
        }
        return Output(state)
    }

    do {
        _ = try BenchmarkRunner.run([operation], configuration: smallConfiguration(warmup: 0, calibrationBatches: 1))
        Issue.record("incomplete batch succeeded")
    } catch let error as BenchmarkExecutionError {
        #expect(error.phase == .measurement)
    }
    #expect(state.calls == 3 && state.outputs == 0 && state.inputs == 0 && state.releases == 2)
}

@Test
func cancellationDuringTheLastBatchPreventsSuiteSuccess() async {
    let checked = await Task {
        var batches = 0
        do {
            _ = try MeasurementEngine.collect(name: "cancel-last", configuration: .init(
                samples: 2,
                targetSampleNanoseconds: 1,
                batchMultipliers: [1, 2],
                warmupIterations: 0,
                maximumCalibrationBatches: 1,
                statistics: .init(resamples: 20)
            ), warmup: { _ in }) { count in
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
    #expect(checked)
}

@Test
func directSetupErrorsAndInvalidGroupNamesHaveNoOperationEffects() throws {
    func setup() throws -> Int {
        throw Failure.expected
    }

    for concrete in [false, true] {
        do {
            if concrete {
                _ = try BenchmarkRunner.measure("direct", setup: setup, operation: AddOne())
            } else {
                _ = try BenchmarkRunner.measure("direct", setup: setup) { $0 + 1 }
            }
            Issue.record("throwing setup succeeded")
        } catch let error as BenchmarkExecutionError {
            #expect(error.benchmark == "direct" && error.phase == .setup && error.underlying is Failure)
        }
    }

    var setupRan = false
    let invalid = Benchmark("", setup: {
        setupRan = true
        return 1
    }) { $0 }
    #expect(throws: BenchmarkError.invalidName(field: "benchmark name", value: "")) {
        try BenchmarkRunner.run(BenchmarkGroup("group", benchmarks: [invalid]))
    }
    #expect(!setupRan)
}

@Test(arguments: [10, 0, -10])
func headlineEstimateRetainsRegressionAvailability(slope: Int) throws {
    let result = try MeasurementEngine.collect(
        name: "estimate",
        configuration: smallConfiguration(warmup: 0),
        warmup: { _ in }
    ) { count in
        try BatchObservation(iterations: count, elapsedNanoseconds: UInt64(100 + slope * count))
    }

    let estimate = result.estimate
    #expect(estimate.interval == result.statistics.slopeBootstrap)
    if slope > 0 {
        #expect(estimate.nanosecondsPerOperation == Double(slope))
        #expect(estimate.unavailableReason == nil)
        guard case let .available(lower, upper, diagnostics) = estimate.interval else {
            Issue.record("interval unavailable")
            return
        }
        #expect(lower == Double(slope) && upper == Double(slope))
        #expect(diagnostics.accepted == result.configuration.statistics.resamples)
    } else {
        #expect(estimate.nanosecondsPerOperation == nil)
        #expect(estimate.unavailableReason == .nonPositiveSlope)
        #expect(result.statistics.regression.fit?.slopeNanoseconds == Double(slope))
        guard case .unavailable(.regressionUnavailable, _) = estimate.interval else {
            Issue.record("invalid regression has an interval")
            return
        }
    }
}

@Test
func headlineEstimateSurvivesBootstrapBudgetExhaustion() throws {
    let result = try MeasurementEngine.collect(
        name: "limited-bootstrap",
        configuration: .init(
            samples: 2,
            targetSampleNanoseconds: 1,
            batchMultipliers: [1, 2],
            warmupIterations: 0,
            statistics: .init(resamples: 20, maximumAttempts: 20)
        ),
        warmup: { _ in }
    ) { count in
        try BatchObservation(iterations: count, elapsedNanoseconds: UInt64(10 * count))
    }

    #expect(result.estimate.nanosecondsPerOperation == 10)
    #expect(result.estimate.unavailableReason == nil)
    #expect(result.estimate.interval == result.statistics.slopeBootstrap)
    guard case let .unavailable(.attemptBudgetExhausted, diagnostics) = result.estimate.interval else {
        Issue.record("expected an exhausted bootstrap budget")
        return
    }
    #expect(diagnostics.accepted > 0 && diagnostics.accepted < 20)
    #expect(diagnostics.attempted == 20)
}

@Test
func definitionAvailabilitySurvivesQualification() throws {
    let synchronous = Benchmark("sync") { 1 }
    let asynchronous = Benchmark("async") { () async -> Int in 1 }
    let unavailable = Benchmark.unsupported("gpu", reason: "no device")
    let definitions = [synchronous, asynchronous, unavailable]
    let grouped = try BenchmarkRunner.qualified(BenchmarkGroup("group", benchmarks: definitions))
    let suite = try BenchmarkSuite(comparisons: [
        BenchmarkComparison("comparison", baseline: synchronous, contenders: [asynchronous, unavailable]),
    ])

    for qualified in [definitions, grouped, suite.definitions] {
        #expect(qualified.map(\.unsupportedReason) == [nil, nil, "no device"])
        #expect(qualified.map(\.execution) == [.synchronous, .asynchronous, nil])
    }
}
