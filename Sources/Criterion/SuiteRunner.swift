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
    /// Executes selected cases on the synchronous path. Full comparison groups
    /// use shuffled matched rounds; a partial selection runs independently.
    /// All selected async cases are rejected before setup. Failures abort the
    /// entire suite. Returned cases retain declaration order, while the timeline
    /// records actual batch order. comparisonSeed overrides each plan's order seed.
    static func run(_ suite: BenchmarkSuite, configuration: BenchmarkConfiguration = .standard,
                    comparisonSeed: UInt64? = nil, matching: (String) -> Bool = { _ in true }) throws -> BenchmarkSuiteResult
    {
        let selection = try suite.selection(matching: matching)
        _ = try synchronousCases(selection.cases.compactMap(\.benchmark), matching: { _ in true })
        var evidence = SuiteEvidence()
        for unit in selection.units {
            switch unit {
            case let .individual(entry):
                guard let benchmark = entry.benchmark else { try evidence.unsupported(entry); continue }
                guard case let .synchronous(prepare) = benchmark.body else { preconditionFailure("validated synchronous selection") }
                let prepared = try MeasurementEngine.perform(entry.name, .setup, prepare)
                let result = try collect(name: entry.name, configuration: configuration, identity: evidence.identity,
                                         warmup: prepared.warmup, batch: prepared.batch)
                try evidence.append(result, entry: entry)
                evidence.order += result.samples.indices.map { .init(caseName: entry.name, sampleIndex: $0) }
            case let .comparison(plan, entries):
                var prepared: [PreparedBenchmark] = []
                var calibration: [CalibrationRecord] = []
                for entry in entries {
                    guard case let .synchronous(prepare) = entry.benchmark!.body else { preconditionFailure("validated synchronous selection") }
                    let body = try MeasurementEngine.perform(entry.name, .setup, prepare)
                    prepared.append(body)
                    if configuration.warmupIterations > 0 {
                        try MeasurementEngine.perform(entry.name, .warmup) { try body.warmup(configuration.warmupIterations) }
                    }
                    try calibration.append(MeasurementEngine.perform(entry.name, .calibration) {
                        try MeasurementEngine.calibrate(configuration: configuration, batch: body.batch)
                    })
                }
                var state = ComparisonCollection(plan: plan, configuration: configuration, seed: comparisonSeed)
                for round in state.memberOrders.indices {
                    for member in state.memberOrders[round] {
                        let count = try MeasurementEngine.iterationCount(base: calibration[member].baseIterations,
                                                                         multiplier: state.multipliers[round], configuration: configuration)
                        let observation = try MeasurementEngine.perform(entries[member].name, .measurement) { try prepared[member].batch(count) }
                        state.record(observation, member: member, round: round)
                    }
                }
                try state.finish(entries: entries, calibration: calibration, configuration: configuration, evidence: &evidence)
            }
        }
        return evidence.finish(selection)
    }

    /// Suite smoke execution skips unsupported cases and pairing, without
    /// timing or statistics. Selection and async rejection precede all setup.
    static func smoke(_ suite: BenchmarkSuite, iterations: Int = 1, matching: (String) -> Bool = { _ in true }) throws {
        try smoke(suite.selection(matching: matching).cases.compactMap(\.benchmark), iterations: iterations)
    }
}

struct ComparisonCollection {
    let plan: BenchmarkComparisonPlan
    let seed: UInt64
    let multipliers: [Int]
    let memberOrders: [[Int]]
    var samples: [[BatchObservation]]
    var order: [BenchmarkExecutionReference] = []
    var rounds: [BenchmarkComparisonRound] = []

    init(plan: BenchmarkComparisonPlan, configuration: BenchmarkConfiguration, seed: UInt64?) {
        self.plan = plan; self.seed = seed ?? plan.orderSeed
        multipliers = MeasurementEngine.schedule(configuration)
        var random = BenchmarkRandom(seed: self.seed)
        memberOrders = multipliers.map { _ in
            var members = Array(plan.members.indices); random.shuffle(&members); return members
        }
        samples = Array(repeating: [], count: plan.members.count)
    }

    mutating func record(_ observation: BatchObservation, member: Int, round: Int) {
        samples[member].append(observation)
        order.append(.init(caseName: plan.members[member], sampleIndex: round))
        if member == memberOrders[round].last {
            rounds.append(.init(multiplier: multipliers[round], executionOrder: Array(order.suffix(plan.members.count))))
        }
    }

    func finish(entries: [BenchmarkCase], calibration: [CalibrationRecord], configuration: BenchmarkConfiguration,
                evidence: inout SuiteEvidence) throws
    {
        for index in entries.indices {
            let result = try MeasurementEngine.finish(name: entries[index].name, identity: evidence.identity,
                                                      execution: entries[index].contract.execution, configuration: configuration,
                                                      calibration: calibration[index], multipliers: multipliers, samples: samples[index])
            try evidence.append(result, entry: entries[index])
        }
        evidence.order += order
        evidence.comparisons.append(.init(name: plan.name, baseline: plan.baseline, contenders: plan.contenders,
                                          rounds: rounds, ordering: .shuffledRoundsV1(seed: seed)))
    }
}
