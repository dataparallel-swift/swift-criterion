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
    /// Caller-isolated mixed-suite execution, including native async comparison
    /// groups. Sync members retain synchronous timed loops. No tasks or blocking
    /// bridges are created. A partial comparison selection runs independently.
    /// Setup occurs once per selected case; comparison fixtures coexist until
    /// their rounds finish. Any failure/cancellation aborts without partial results.
    static func runAsync(_ suite: BenchmarkSuite, configuration: BenchmarkConfiguration = .standard,
                         comparisonSeed: UInt64? = nil, isolation: isolated (any Actor)? = #isolation,
                         matching: (String) -> Bool = { _ in true }) async throws -> BenchmarkSuiteResult
    {
        let selection = try suite.selection(matching: matching)
        var evidence = SuiteEvidence()
        for unit in selection.units {
            switch unit {
            case let .individual(entry):
                guard let benchmark = entry.benchmark else { try evidence.unsupported(entry); continue }
                let body = try await PreparedSuiteBenchmark.prepare(benchmark, isolation: isolation)
                let result: BenchmarkResult = switch body {
                case let .synchronous(prepared):
                    try collect(name: entry.name, configuration: configuration, identity: evidence.identity,
                                warmup: prepared.warmup, batch: prepared.batch)
                case let .asynchronous(prepared):
                    try await collectAsync(name: entry.name, configuration: configuration, identity: evidence.identity, isolation: isolation,
                                           warmup: prepared.warmup, batch: prepared.batch)
                }
                try evidence.append(result, entry: entry)
                evidence.order += result.samples.indices.map { .init(caseName: entry.name, sampleIndex: $0) }
            case let .comparison(plan, entries):
                var prepared: [PreparedSuiteBenchmark] = []
                var calibration: [CalibrationRecord] = []
                for entry in entries {
                    let body = try await PreparedSuiteBenchmark.prepare(entry.benchmark!, isolation: isolation)
                    prepared.append(body)
                    switch body {
                    case let .synchronous(value):
                        if configuration.warmupIterations > 0 {
                            try MeasurementEngine.perform(entry.name, .warmup) { try value.warmup(configuration.warmupIterations) }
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
                var state = ComparisonCollection(plan: plan, configuration: configuration, seed: comparisonSeed)
                for round in state.memberOrders.indices {
                    for member in state.memberOrders[round] {
                        let count = try MeasurementEngine.iterationCount(base: calibration[member].baseIterations,
                                                                         multiplier: state.multipliers[round], configuration: configuration)
                        let observation: BatchObservation = switch prepared[member] {
                        case let .synchronous(value):
                            try MeasurementEngine.perform(entries[member].name, .measurement) { try value.batch(count) }
                        case let .asynchronous(value):
                            try await MeasurementEngine.performAsync(entries[member].name, .measurement, isolation: isolation) {
                                try await value.batch(count)
                            }
                        }
                        state.record(observation, member: member, round: round)
                    }
                }
                try state.finish(entries: entries, calibration: calibration, configuration: configuration, evidence: &evidence)
            }
        }
        return evidence.finish(selection)
    }

    /// Caller-isolated fixed-count smoke execution of supported selected cases.
    /// Unsupported cases are skipped; no measurements or paired estimates result.
    static func smokeAsync(_ suite: BenchmarkSuite, iterations: Int = 1, isolation: isolated (any Actor)? = #isolation,
                           matching: (String) -> Bool = { _ in true }) async throws
    {
        try await smokeAsync(suite.selection(matching: matching).cases.compactMap(\.benchmark), iterations: iterations, isolation: isolation)
    }
}

enum PreparedSuiteBenchmark {
    case synchronous(PreparedBenchmark)
    case asynchronous(PreparedAsyncBenchmark)

    static func prepare(_ benchmark: Benchmark, isolation: isolated (any Actor)?) async throws -> Self {
        switch benchmark.body {
        case let .synchronous(prepare): try .synchronous(MeasurementEngine.perform(benchmark.name, .setup, prepare))
        case let .asynchronous(prepare): try await .asynchronous(MeasurementEngine.performAsync(benchmark.name, .setup, isolation: isolation, prepare))
        }
    }
}
