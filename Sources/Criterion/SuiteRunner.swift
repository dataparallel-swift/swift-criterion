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
    /// Measures selected suite members and comparisons.
    ///
    /// Complete selected comparisons use shuffled matched rounds. Partially selected
    /// comparisons run independently. Unsupported members are recorded; comparisons
    /// containing one have no matched rounds or available ratio estimate.
    ///
    /// Selected asynchronous operations are rejected before any setup runs.
    ///
    /// - Parameters:
    ///   - suite: The definitions to select and execute.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - comparisonSeed: Overrides member-order seeds for all comparisons.
    ///   - progress: Optional synchronous notifications outside timing. Completion
    ///     follows successful cleanup. See ``BenchmarkProgressEvent``.
    ///   - matching: Selects names before setup, without constructing input.
    /// - Returns: Complete evidence for the selected suite.
    /// - Throws: ``BenchmarkError`` for invalid definitions or an empty selection;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
    static func run(
        _ suite: BenchmarkSuite,
        configuration: BenchmarkConfiguration = .standard,
        comparisonSeed: UInt64? = nil,
        progress: ((BenchmarkProgressEvent) -> Void)? = nil,
        matching: (String) -> Bool = { _ in true }
    ) throws -> BenchmarkSuiteResult {
        let selection = try suite.selection(matching: matching)
        try validateSynchronous(selection)
        var evidence = SuiteEvidence()
        for unit in selection.units {
            progress?(.started(name: unit.name))
            switch unit {
            case let .individual(entry): try collectIndividual(entry, configuration: configuration, evidence: &evidence)
            case let .comparison(plan, entries):
                if entries.contains(where: { $0.benchmark.unsupportedReason != nil }) {
                    for entry in entries {
                        try collectIndividual(entry, configuration: configuration, evidence: &evidence)
                    }
                    evidence.comparisons.append(
                        comparisonRecord(plan, entries: entries, rounds: [], seed: comparisonSeed)
                    )
                    if let progress {
                        progress(evidence.completion(unit))
                    }
                    continue
                }
                var prepared = PreparedFixtures<PreparedBenchmark>()
                let outcome: Result<Void, any Error>
                do {
                    var calibration: [CalibrationRecord] = []
                    for entry in entries {
                        guard case let .synchronous(prepare) = entry.benchmark.body else {
                            preconditionFailure("validated sync selection")
                        }
                        let body = try BenchmarkPreparation.synchronous(entry.name, prepare)
                        prepared.append(body, name: entry.name)
                        try calibration.append(MeasurementEngine.prepare(
                            entry.name,
                            configuration: configuration,
                            warmup: body.warmup,
                            batch: body.batch
                        ))
                    }
                    var state = ComparisonCollection(
                        entries: entries,
                        configuration: configuration,
                        seed: comparisonSeed ?? plan.orderSeed
                    )
                    for request in try state.batches(calibration: calibration, configuration: configuration) {
                        state.observeFirstBatch(request)
                        let sample = try MeasurementEngine.perform(entries[request.member].name, .measurement) {
                            try prepared[request.member].batch(request.iterations)
                        }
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
                        try fixture.body.teardown()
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
    /// Selected asynchronous operations are rejected before any setup runs.
    ///
    /// - Parameters:
    ///   - suite: The definitions to select and execute.
    ///   - iterations: Operations per selected benchmark, in `1...(2^53 - 1)`.
    ///   - matching: Selects names before setup, without constructing input.
    /// - Throws: ``BenchmarkError`` for invalid definitions or an empty selection;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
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
                comparisonKey: entry.benchmark.comparisonKey,
                workload: entry.benchmark.workload,
                identity: evidence.identity,
                configuration: configuration,
                warmup: body.warmup,
                batch: body.batch
            ) },
            teardown: body.teardown
        )
        try evidence.appendIndividual(result)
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
    var firstBatches: [FirstBatchObservation?]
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
        firstBatches = Array(repeating: nil, count: entries.count)
    }

    /// Round 0 includes every member, so each member is observed before `finish`.
    mutating func observeFirstBatch(_ batch: Batch) {
        if batch.round == 0 {
            firstBatches[batch.member] = .current()
        }
    }

    struct Batch {
        let member: Int
        let round: Int
        let iterations: Int
    }

    func batches(calibration: [CalibrationRecord], configuration: BenchmarkConfiguration) throws -> [Batch] {
        try memberOrders.indices.flatMap { round in
            try memberOrders[round].map { member in
                try Batch(
                    member: member,
                    round: round,
                    iterations: MeasurementEngine.iterationCount(
                        base: calibration[member].baseIterations,
                        multiplier: multipliers[round],
                        configuration: configuration
                    )
                )
            }
        }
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
                    comparisonKey: entries[index].benchmark.comparisonKey,
                    workload: entries[index].benchmark.workload,
                    identity: evidence.identity,
                    execution: entries[index].benchmark.execution!,
                    firstBatch: firstBatches[index]!,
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
