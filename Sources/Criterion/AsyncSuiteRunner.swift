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
    /// Caller-isolated suite execution. Sync members retain synchronous timed
    /// loops; mixed sync/async comparisons are permitted. Caller owns their meaning.
    /// Every prepared occurrence is torn down, including after throws/cancellation.
    static func runAsync(
        _ suite: BenchmarkSuite,
        configuration: BenchmarkConfiguration = .standard,
        comparisonSeed: UInt64? = nil,
        isolation: isolated (any Actor)? = #isolation,
        matching: (String) -> Bool = { _ in true }
    ) async throws -> BenchmarkSuiteResult {
        let selection = try suite.selection(matching: matching)
        var evidence = SuiteEvidence()
        for unit in selection.units {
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
                    evidence.comparisons.append(comparisonRecord(plan, entries: entries, rounds: [], seed: comparisonSeed))
                    continue
                }
                var prepared: [PreparedSuiteBenchmark] = []
                let outcome: Result<Void, any Error>
                do {
                    var calibration: [CalibrationRecord] = []
                    for entry in entries {
                        let body = try await PreparedSuiteBenchmark.prepare(entry.benchmark, isolation: isolation)
                        prepared.append(body)
                        switch body {
                        case let .synchronous(value):
                            if configuration.warmupIterations > 0 {
                                try MeasurementEngine.perform(entry.name, .warmup) {
                                    try value.warmup(configuration.warmupIterations)
                                }
                            }
                            try calibration.append(MeasurementEngine.perform(entry.name, .calibration) {
                                try MeasurementEngine.calibrate(configuration: configuration, batch: value.batch)
                            })
                        case let .asynchronous(value):
                            if configuration.warmupIterations > 0 {
                                try await MeasurementEngine.performAsync(entry.name, .warmup, isolation: isolation) {
                                    try await value.warmup(configuration.warmupIterations)
                                }
                            }
                            try await calibration.append(MeasurementEngine.performAsync(entry.name, .calibration, isolation: isolation) {
                                try await MeasurementEngine.calibrateAsync(configuration: configuration, isolation: isolation, batch: value.batch)
                            })
                        }
                    }
                    var state = ComparisonCollection(entries: entries, configuration: configuration, seed: comparisonSeed ?? plan.orderSeed)
                    for round in state.memberOrders.indices {
                        for member in state.memberOrders[round] {
                            let count = try MeasurementEngine.iterationCount(
                                base: calibration[member].baseIterations,
                                multiplier: state.multipliers[round],
                                configuration: configuration
                            )
                            let sample = try await prepared[member].batch(name: entries[member].name, count: count, isolation: isolation)
                            state.record(sample, member: member, round: round)
                        }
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

                var cleanup: [BenchmarkExecutionError] = []
                for index in prepared.indices.reversed() {
                    do {
                        try await prepared[index].teardown(isolation: isolation)
                    } catch {
                        cleanup.append(.init(benchmark: entries[index].name, phase: .teardown, underlying: error))
                    }
                }
                try BenchmarkLifecycle.resolve(outcome, cleanup: cleanup, completionName: plan.name)
            }
        }

        return evidence.finish(selection)
    }

    /// Unmeasured fixed-count execution of every supported selected occurrence.
    /// Async teardown inherits caller isolation, including on cancelled tasks.
    static func smokeAsync(
        _ suite: BenchmarkSuite,
        iterations: Int = 1,
        isolation: isolated (any Actor)? = #isolation,
        matching: (String) -> Bool = { _ in true }
    ) async throws {
        try validateSmokeIterations(iterations)
        for entry in try suite.selection(matching: matching).entries where entry.benchmark.unsupportedReason == nil {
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
        try evidence.append(result)
        evidence.order += result.samples.indices.map { .init(benchmarkID: entry.id, sampleIndex: $0) }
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
