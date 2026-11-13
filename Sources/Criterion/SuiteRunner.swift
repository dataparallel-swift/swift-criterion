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

import Foundation

public extension BenchmarkRunner {
    /// Executes every selected placement independently. Complete comparisons use
    /// shuffled rounds; partial selections run independently. Names may repeat.
    /// Selected async operations are rejected before any setup. Unsupported members
    /// are reported; a comparison containing one has no paired estimate/rounds.
    static func run(
        _ suite: BenchmarkSuite,
        configuration: BenchmarkConfiguration = .standard,
        comparisonSeed: UInt64? = nil,
        matching: (String) -> Bool = { _ in true }
    ) throws -> BenchmarkSuiteResult {
        let selection = try suite.selection(matching: matching)
        try validateSynchronous(selection)
        var evidence = SuiteEvidence()
        for unit in selection.units {
            switch unit {
            case let .individual(entry): try collectIndividual(entry, configuration: configuration, evidence: &evidence)
            case let .comparison(plan, entries):
                if entries.contains(where: { $0.benchmark.unsupportedReason != nil }) {
                    for entry in entries {
                        try collectIndividual(entry, configuration: configuration, evidence: &evidence)
                    }
                    evidence.comparisons.append(comparisonRecord(plan, entries: entries, rounds: [], seed: comparisonSeed))
                    continue
                }
                var prepared: [PreparedBenchmark] = []
                let outcome: Result<Void, any Error>
                do {
                    var calibration: [CalibrationRecord] = []
                    for entry in entries {
                        guard case let .synchronous(prepare) = entry.benchmark.body else {
                            preconditionFailure("validated sync selection")
                        }
                        let body = try BenchmarkPreparation.synchronous(entry.name, prepare)
                        prepared.append(body)
                        if configuration.warmupIterations > 0 {
                            try MeasurementEngine.perform(entry.name, .warmup) {
                                try body.warmup(configuration.warmupIterations)
                            }
                        }
                        try calibration.append(MeasurementEngine.perform(entry.name, .calibration) {
                            try MeasurementEngine.calibrate(configuration: configuration, batch: body.batch)
                        })
                    }
                    var state = ComparisonCollection(
                        entries: entries,
                        configuration: configuration,
                        seed: comparisonSeed ?? plan.orderSeed
                    )
                    for round in state.memberOrders.indices {
                        for member in state.memberOrders[round] {
                            let count = try MeasurementEngine.iterationCount(
                                base: calibration[member].baseIterations,
                                multiplier: state.multipliers[round],
                                configuration: configuration
                            )
                            try state.record(
                                MeasurementEngine.perform(entries[member].name, .measurement) { try prepared[member].batch(count) },
                                member: member,
                                round: round
                            )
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
                        try prepared[index].teardown()
                    } catch {
                        cleanup.append(.init(benchmark: entries[index].name, phase: .teardown, underlying: error))
                    }
                }
                try BenchmarkLifecycle.resolve(outcome, cleanup: cleanup, completionName: plan.name)
            }
        }

        return evidence.finish(selection)
    }

    /// Fixed-count execution without timing/statistics. Every selected occurrence
    /// gets setup and teardown; unsupported definitions are skipped.
    static func smoke(
        _ suite: BenchmarkSuite,
        iterations: Int = 1,
        matching: (String) -> Bool = { _ in true }
    ) throws {
        try validateSmokeIterations(iterations)
        let selection = try suite.selection(matching: matching)
        try validateSynchronous(selection)
        for entry in selection.entries {
            if case let .synchronous(prepare) = entry.benchmark.body {
                let body = try BenchmarkPreparation.synchronous(entry.name, prepare)
                try BenchmarkLifecycle.run(
                    entry.name,
                    body: { try MeasurementEngine.perform(entry.name, .smoke) { try body.warmup(iterations) } },
                    teardown: body.teardown
                )
            }
        }
    }
}

extension BenchmarkRunner {
    static func validateSmokeIterations(_ count: Int) throws {
        guard (1 ... maximumExactIterations).contains(count) else {
            throw BenchmarkError.invalidConfiguration(
                field: .smokeIterations,
                value: "\(count)",
                requirement: "must be in 1...(2^53 - 1)"
            )
        }
    }

    static func validateSynchronous(_ selection: SuiteSelection) throws {
        for entry in selection.entries where entry.benchmark.execution == .asynchronous {
            throw BenchmarkError.requiresAsyncRunner(entry.name)
        }
    }

    static func collectIndividual(
        _ entry: SuiteEntry,
        configuration: BenchmarkConfiguration,
        evidence: inout SuiteEvidence
    ) throws {
        guard case let .synchronous(prepare) = entry.benchmark.body else {
            try evidence.unsupported(entry)
            return
        }

        let body = try BenchmarkPreparation.synchronous(entry.name, prepare)
        let result = try BenchmarkLifecycle.run(
            entry.name,
            body: { try MeasurementEngine.collect(
                id: entry.id,
                name: entry.name,
                description: entry.benchmark.description,
                identity: evidence.identity,
                configuration: configuration,
                warmup: body.warmup,
                batch: body.batch
            ) },
            teardown: body.teardown
        )
        try evidence.append(result)
        evidence.order += result.samples.indices.map { .init(benchmarkID: entry.id, sampleIndex: $0) }
    }
}

func comparisonRecord(
    _ plan: BenchmarkComparison,
    entries: [SuiteEntry],
    rounds: [BenchmarkComparisonRound],
    seed: UInt64?
) -> BenchmarkComparisonRecord {
    .init(
        name: plan.name,
        description: plan.description,
        baselineID: entries[0].id,
        contenderIDs: entries.dropFirst().map(\.id),
        rounds: rounds,
        ordering: .shuffledRoundsV1(seed: seed ?? plan.orderSeed)
    )
}

struct ComparisonCollection {
    let entries: [SuiteEntry]
    let seed: UInt64
    let multipliers: [Int]
    let memberOrders: [[Int]]
    var samples: [[BatchObservation]]
    var order: [BenchmarkExecutionReference] = []
    var rounds: [BenchmarkComparisonRound] = []

    init(
        entries: [SuiteEntry],
        configuration: BenchmarkConfiguration,
        seed: UInt64
    ) {
        self.entries = entries
        self.seed = seed
        self.multipliers = MeasurementEngine.schedule(configuration)

        var random = BenchmarkRandom(seed: seed)
        memberOrders = multipliers.map { _ in
            var indices = Array(entries.indices)
            random.shuffle(&indices)
            return indices
        }
        samples = Array(repeating: [], count: entries.count)
    }

    mutating func record(
        _ observation: BatchObservation,
        member: Int,
        round: Int
    ) {
        samples[member].append(observation)
        order.append(.init(benchmarkID: entries[member].id, sampleIndex: round))
        if member == memberOrders[round].last {
            rounds.append(.init(multiplier: multipliers[round], executionOrder: Array(order.suffix(entries.count))))
        }
    }

    func finish(
        plan: BenchmarkComparison,
        calibration: [CalibrationRecord],
        configuration: BenchmarkConfiguration,
        evidence: inout SuiteEvidence
    ) throws {
        for index in entries.indices {
            try evidence.append(
                MeasurementEngine.finish(
                    id: entries[index].id,
                    name: entries[index].name,
                    description: entries[index].benchmark.description,
                    identity: evidence.identity,
                    execution: entries[index].benchmark.execution!,
                    configuration: configuration,
                    calibration: calibration[index],
                    multipliers: multipliers,
                    samples: samples[index]
                )
            )
        }
        evidence.order += order
        evidence.comparisons.append(comparisonRecord(plan, entries: entries, rounds: rounds, seed: seed))
    }
}
