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

public extension BenchmarkRunner {
    /// Measures selected suite members and comparisons.
    ///
    /// Complete selected comparisons use shuffled matched rounds. Partially selected
    /// comparisons run independently. Unsupported members are recorded; comparisons
    /// containing one have no matched rounds or available ratio estimate.
    ///
    /// Execution inherits caller isolation, including for values that are not
    /// `Sendable`. Synchronous members retain synchronous execution. Cancellation
    /// is checked between batches; awaited operations must cooperate for prompt
    /// cancellation.
    ///
    /// - Parameters:
    ///   - suite: The definitions to select and execute.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - comparisonSeed: Overrides member-order seeds for all comparisons.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    ///   - progress: Optional synchronous notifications outside timing. Completion
    ///     follows successful cleanup. See ``BenchmarkProgressEvent``.
    ///   - matching: Selects names before setup, without constructing input.
    ///     Nil selects every name.
    /// - Returns: Complete evidence for the selected suite.
    /// - Throws: ``BenchmarkError`` for invalid definitions or an empty selection;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
    static func runAsync(
        _ suite: BenchmarkSuite,
        configuration: BenchmarkConfiguration = .standard,
        comparisonSeed: UInt64? = nil,
        isolation: isolated (any Actor)? = #isolation,
        progress: ((BenchmarkProgressEvent) -> Void)? = nil,
        matching: ((String) -> Bool)? = nil
    ) async throws -> BenchmarkSuiteResult {
        let selection = try suite.selection(matching: matching ?? { _ in true })
        var evidence = SuiteEvidence()
        for unit in selection.units {
            progress?(.started(name: unit.name))
            switch unit {
            case let .individual(entry):
                try await collectIndividualAsync(
                    entry,
                    configuration: configuration,
                    evidence: &evidence,
                    isolation: isolation
                )

            case let .comparison(plan, entries):
                if entries.contains(where: { $0.benchmark.unsupportedReason != nil }) {
                    for entry in entries {
                        try await collectIndividualAsync(
                            entry,
                            configuration: configuration,
                            evidence: &evidence,
                            isolation: isolation
                        )
                    }
                    evidence.comparisons.append(
                        comparisonRecord(plan, entries: entries, rounds: [], seed: comparisonSeed)
                    )
                    if let progress {
                        progress(evidence.completion(unit))
                    }
                    continue
                }
                var prepared = PreparedFixtures<PreparedSuiteBenchmark>()
                let outcome: Result<Void, any Error>
                do {
                    var calibration: [CalibrationRecord] = []
                    for entry in entries {
                        let body = try await PreparedSuiteBenchmark.prepare(entry.benchmark, isolation: isolation)
                        prepared.append(body, name: entry.name)
                        try await calibration.append(
                            body.prepare(name: entry.name, configuration: configuration, isolation: isolation)
                        )
                    }
                    var state = ComparisonCollection(
                        entries: entries,
                        configuration: configuration,
                        seed: comparisonSeed ?? plan.orderSeed
                    )
                    for request in try state.batches(calibration: calibration, configuration: configuration) {
                        state.observeFirstBatch(request)
                        let sample = try await prepared[request.member].batch(
                            name: entries[request.member].name,
                            count: request.iterations,
                            isolation: isolation
                        )
                        state.record(sample, member: request.member, round: request.round)
                    }
                    try state.finish(
                        plan: plan,
                        calibration: calibration,
                        configuration: configuration,
                        evidence: &evidence
                    )
                    outcome = .success(())
                } catch {
                    outcome = .failure(error)
                }

                var cleanup = prepared.cleanup()
                while let fixture = cleanup.next() {
                    do {
                        try await fixture.body.teardown(isolation: isolation)
                    } catch {
                        cleanup.record(error, name: fixture.name)
                    }
                }
                try cleanup.resolve(outcome, completionName: plan.name)
            }
            if let progress {
                progress(evidence.completion(unit))
            }
        }

        return evidence.finish(selection)
    }

    /// Runs a fixed number of operations for each selected suite member.
    ///
    /// This checks execution without timing, calibration or statistical analysis.
    /// Unsupported definitions are skipped. Keep correctness assertions in your tests.
    ///
    /// Execution inherits caller isolation, including for values that are not
    /// `Sendable`. Synchronous members retain synchronous execution. Cancellation
    /// is checked between batches; awaited operations must cooperate for prompt
    /// cancellation.
    ///
    /// - Parameters:
    ///   - suite: The definitions to select and execute.
    ///   - iterations: Operations per selected benchmark, in `1...(2^53 - 1)`.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    ///   - matching: Selects names before setup, without constructing input.
    ///     Nil selects every name.
    /// - Throws: ``BenchmarkError`` for invalid definitions or an empty selection;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
    static func smokeAsync(
        _ suite: BenchmarkSuite,
        iterations: Int = 1,
        isolation: isolated (any Actor)? = #isolation,
        matching: ((String) -> Bool)? = nil
    ) async throws {
        try validateSmokeIterations(iterations)
        let selection = try suite.selection(matching: matching ?? { _ in true })
        for entry in selection.entries where entry.benchmark.unsupportedReason == nil {
            let prepared = try await PreparedSuiteBenchmark.prepare(entry.benchmark, isolation: isolation)
            try await BenchmarkLifecycle.runAsync(
                entry.name,
                isolation: isolation,
                body: {
                    switch prepared {
                    case let .synchronous(body):
                        try MeasurementEngine.perform(entry.name, .smoke) {
                            try body.warmup(iterations)
                        }
                    case let .asynchronous(body):
                        try await MeasurementEngine.performAsync(entry.name, .smoke, isolation: isolation) {
                            try await body.warmup(iterations)
                        }
                    }
                },
                teardown: { try await prepared.teardown(isolation: isolation) }
            )
        }
    }
}

extension BenchmarkRunner {
    static func collectIndividualAsync(
        _ entry: SuiteEntry,
        configuration: BenchmarkConfiguration,
        evidence: inout SuiteEvidence,
        isolation: isolated (any Actor)?
    ) async throws {
        guard entry.benchmark.unsupportedReason == nil else {
            try evidence.unsupported(entry)
            return
        }

        let prepared = try await PreparedSuiteBenchmark.prepare(entry.benchmark, isolation: isolation)
        let result = try await BenchmarkLifecycle.runAsync(
            entry.name,
            isolation: isolation,
            body: {
                switch prepared {
                case let .synchronous(body):
                    try MeasurementEngine.collect(
                        id: entry.id,
                        name: entry.name,
                        description: entry.benchmark.description,
                        comparisonKey: entry.benchmark.comparisonKey,
                        workload: entry.benchmark.workload,
                        identity: evidence.identity,
                        configuration: configuration,
                        warmup: body.warmup,
                        batch: body.batch
                    )
                case let .asynchronous(body):
                    try await MeasurementEngine.collectAsync(
                        id: entry.id,
                        name: entry.name,
                        description: entry.benchmark.description,
                        comparisonKey: entry.benchmark.comparisonKey,
                        workload: entry.benchmark.workload,
                        identity: evidence.identity,
                        configuration: configuration,
                        isolation: isolation,
                        warmup: body.warmup,
                        batch: body.batch
                    )
                }
            },
            teardown: { try await prepared.teardown(isolation: isolation) }
        )
        try evidence.appendIndividual(result)
    }
}

enum PreparedSuiteBenchmark {
    case synchronous(PreparedBenchmark)
    case asynchronous(PreparedAsyncBenchmark)

    static func prepare(
        _ benchmark: Benchmark,
        isolation: isolated (any Actor)?
    ) async throws -> Self {
        switch benchmark.body {
        case let .synchronous(prepare): try .synchronous(BenchmarkPreparation.synchronous(benchmark.name, prepare))
        case let .asynchronous(prepare):
            try await .asynchronous(BenchmarkPreparation.asynchronous(benchmark.name, isolation: isolation, prepare))
        case .unsupported: preconditionFailure("unsupported definitions are not prepared")
        }
    }

    func prepare(
        name: String,
        configuration: BenchmarkConfiguration,
        isolation: isolated (any Actor)?
    ) async throws -> CalibrationRecord {
        switch self {
        case let .synchronous(body):
            try MeasurementEngine.prepare(name, configuration: configuration, warmup: body.warmup, batch: body.batch)
        case let .asynchronous(body):
            try await MeasurementEngine.prepareAsync(
                name,
                configuration: configuration,
                isolation: isolation,
                warmup: body.warmup,
                batch: body.batch
            )
        }
    }

    func teardown(isolation _: isolated (any Actor)?) async throws {
        switch self {
        case let .synchronous(body): try body.teardown()
        case let .asynchronous(body): try await body.teardown()
        }
    }

    func batch(name: String, count: Int, isolation: isolated (any Actor)?) async throws -> BatchObservation {
        switch self {
        case let .synchronous(body):
            try MeasurementEngine.perform(name, .measurement) {
                try body.batch(count)
            }
        case let .asynchronous(body):
            try await MeasurementEngine.performAsync(name, .measurement, isolation: isolation) {
                try await body.batch(count)
            }
        }
    }
}
