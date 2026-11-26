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
@testable import CriterionTimingCommand
import Foundation
import Testing

@Test
func configurationDiagnosticsIdentifyEveryFailedCondition() throws {
    typealias Field = BenchmarkError.ConfigurationField
    let cases: [(Field, String, String, () throws -> Void)] = [
        (.batchMultipliers, "[1]", "at least two", { _ = try BenchmarkConfiguration(batchMultipliers: [1]) }),
        (.batchMultipliers, "[1, 1]", "distinct", { _ = try BenchmarkConfiguration(batchMultipliers: [1, 1]) }),
        (.batchMultipliers, "[0, 2]", "positive", { _ = try BenchmarkConfiguration(batchMultipliers: [0, 2]) }),
        (.samples, "3", "multipliers (5)", { _ = try BenchmarkConfiguration(samples: 3) }),
        (.targetSampleNanoseconds, "0", "positive", { _ = try BenchmarkConfiguration(targetSampleNanoseconds: 0) }),
        (.maximumCalibrationBatches, "0", "1...(2^53 - 1)", {
            _ = try BenchmarkConfiguration(maximumCalibrationBatches: 0)
        }),
        (.maximumIterationsPerBatch, "1", "multiplier (5)", {
            _ = try BenchmarkConfiguration(maximumIterationsPerBatch: 1)
        }),
        (.maximumIterationsPerBatch, "9007199254740993", "2^53", {
            _ = try BenchmarkConfiguration(maximumIterationsPerBatch: (1 << 53) + 1)
        }),
        (.warmupIterations, "-1", "nonnegative", { _ = try BenchmarkConfiguration(warmupIterations: -1) }),
        (.warmupIterations, "11", "limit (10)", {
            _ = try BenchmarkConfiguration(warmupIterations: 11, maximumIterationsPerBatch: 10)
        }),
        (.resamples, "0", "1...(2^53 - 1)", { _ = try StatisticsConfiguration(resamples: 0) }),
        (.maximumAttempts, "9", "resamples (10)", {
            _ = try StatisticsConfiguration(resamples: 10, maximumAttempts: 9)
        }),
        (.smokeIterations, "0", "1...(2^53 - 1)", { try BenchmarkRunner.smoke([], iterations: 0) }),
    ]

    for (expectedField, expectedValue, requirementFragment, operation) in cases {
        do {
            try operation()
            Issue.record("invalid configuration succeeded: \(expectedField)")
        } catch let BenchmarkError.invalidConfiguration(field, value, requirement) {
            #expect(field == expectedField && value == expectedValue)
            #expect(requirement.contains(requirementFragment))
            #expect(
                String(describing: BenchmarkError.invalidConfiguration(field: field, value: value, requirement: requirement))
                    == "\(field.rawValue) (\(value)) \(requirement)"
            )
        }
    }

    // Boundary values remain accepted.
    _ = try BenchmarkConfiguration(
        samples: 2,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        warmupIterations: 2,
        maximumCalibrationBatches: 1,
        maximumIterationsPerBatch: 2
    )
    _ = try StatisticsConfiguration(resamples: 1, maximumAttempts: 1)
}

private struct ErrorTestOperation: BenchmarkOperation {
    func run(_ input: Int) -> Int {
        input
    }
}

private struct ErrorTestAsyncOperation: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: Int) async -> Int {
        input
    }
}

@Test @MainActor
func blankLabelsFailEveryExecutionPathBeforeSetup() async throws {
    var setups = 0
    func setup() -> Int {
        setups += 1
        return 1
    }

    for name in ["", " \n\t", "\u{2003}"] {
        let expected = BenchmarkError.invalidName(field: "benchmark name", value: name)
        #expect(throws: expected) { try BenchmarkRunner.measure(name, setup: setup) { $0 } }
        #expect(throws: expected) { try BenchmarkRunner.measure(name, setup: setup, operation: ErrorTestOperation()) }
        await #expect(throws: expected) { try await BenchmarkRunner.measureAsync(name, setup: setup) { $0 } }
        await #expect(throws: expected) {
            try await BenchmarkRunner.measureAsync(name, setup: setup, operation: ErrorTestAsyncOperation())
        }
        let invalid = Benchmark(name, setup: setup) { $0 }
        let group = BenchmarkGroup("group", benchmarks: [invalid])
        #expect(throws: expected) { try BenchmarkRunner.run(group, matching: { _ in false }) }
        await #expect(throws: expected) { try await BenchmarkRunner.runAsync(group, matching: { _ in false }) }
        #expect(throws: expected) { try BenchmarkRunner.smoke([invalid], matching: { _ in false }) }
        await #expect(throws: expected) { try await BenchmarkRunner.smokeAsync([invalid], matching: { _ in false }) }
        #expect(throws: expected) { try BenchmarkSuite(groups: [group]) }
        #expect(throws: BenchmarkError.invalidName(field: "group name", value: name)) {
            try BenchmarkRunner.run(BenchmarkGroup(name, benchmarks: [Benchmark("valid", setup: setup) { $0 }]))
        }
        await #expect(throws: BenchmarkError.invalidName(field: "group name", value: name)) {
            try await BenchmarkRunner.runAsync(
                BenchmarkGroup(name, benchmarks: [Benchmark("valid", setup: setup) { $0 }])
            )
        }
    }
    #expect(setups == 0)

    let spaced = Benchmark(" valid ", setup: setup) { $0 }
    try BenchmarkRunner.smoke([spaced], matching: { $0 == " valid " })
    #expect(setups == 1)
}

@Test @MainActor
func definitionAndSelectionFailuresAreRuntimeErrors() async throws {
    let benchmark = Benchmark("valid") { 1 }
    #expect(throws: BenchmarkError.invalidDefinition("empty suite")) { try BenchmarkSuite() }
    #expect(throws: BenchmarkError.invalidDefinition("comparison \"comparison\" requires a contender")) {
        try BenchmarkSuite(comparisons: [.init(baseline: benchmark, contenders: [])])
    }
    #expect(throws: BenchmarkError.invalidName(field: "comparison name", value: " \n")) {
        try BenchmarkSuite(comparisons: [.init(" \n", baseline: benchmark, contenders: [benchmark])])
    }

    let unsupported = Benchmark.unsupported("gpu", reason: " ")
    #expect(throws: BenchmarkError.self) { try BenchmarkSuite(benchmarks: [unsupported]) }
    #expect(throws: BenchmarkError.self) { try BenchmarkRunner.run([unsupported], matching: { _ in false }) }

    let suite = try BenchmarkSuite(benchmarks: [benchmark])
    #expect(throws: BenchmarkError.noBenchmarksSelected) { try BenchmarkRunner.run(suite, matching: { _ in false }) }
    await #expect(throws: BenchmarkError.noBenchmarksSelected) {
        try await BenchmarkRunner.runAsync(suite, matching: { _ in false })
    }
    #expect(throws: BenchmarkError.noBenchmarksSelected) { try BenchmarkRunner.smoke(suite, matching: { _ in false }) }
    await #expect(throws: BenchmarkError.noBenchmarksSelected) {
        try await BenchmarkRunner.smokeAsync(suite, matching: { _ in false })
    }
    #expect(try BenchmarkRunner.run([benchmark], matching: { _ in false }).isEmpty)
    #expect(try await BenchmarkRunner.runAsync([benchmark], matching: { _ in false }).isEmpty)
}

@Test
func decodingSemanticErrorsRemainDistinctFromMalformedJSON() throws {
    let decoder = JSONDecoder()
    #expect(throws: BenchmarkDocumentError.self) {
        try decoder.decode(
            StatisticsConfiguration.self,
            from: Data(#"{"resamples":0,"maximumAttempts":1,"seed":"0"}"#.utf8)
        )
    }
    #expect(throws: BenchmarkDocumentError.self) {
        try decoder.decode(BatchObservation.self, from: Data(#"{"iterations":0,"elapsedNanoseconds":"1"}"#.utf8))
    }

    for json in [#"{"iterations":"one","elapsedNanoseconds":"1"}"#, #"{"iterations":1}"#, "{"] {
        #expect(throws: DecodingError.self) { try decoder.decode(BatchObservation.self, from: Data(json.utf8)) }
    }

    var configuration = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(BenchmarkConfiguration.standard)) as? [String: Any]
    )
    configuration["samples"] = 3
    #expect(throws: BenchmarkDocumentError.self) {
        try decoder.decode(BenchmarkConfiguration.self, from: JSONSerialization.data(withJSONObject: configuration))
    }
}

@Test
func commandConfigurationErrorsUseFlagNames() async throws {
    let suite = try BenchmarkSuite(benchmarks: [Benchmark("example") { 1 }])
    for (arguments, fragment) in [
        (["--samples", "3"], "--samples (3) must be at least the number of batch multipliers (5)"),
        (["--warmup=-1"], "--warmup (-1) must be nonnegative"),
        (["--max-calibration-batches", "0"], "--max-calibration-batches (0) must be in 1...(2^53 - 1)"),
        (["--max-iterations", "1"], "--max-iterations (1) must be at least"),
        (["--resamples", "0"], "--resamples (0) must be in 1...(2^53 - 1)"),
        (
            ["--resamples", "10", "--bootstrap-attempts", "9"],
            "--bootstrap-attempts (9) must be at least the requested resamples (10)"
        ),
    ] {
        do {
            _ = try await TimingCommand.run(suite, arguments: arguments)
            Issue.record("invalid command succeeded")
        } catch let error as BenchmarkCommandError {
            #expect(error.description.contains(fragment))
            #expect(!error.description.contains("invalidConfiguration("))
        }
    }
}

@Test
func executionAndCleanupDescriptionsRetainFailureContext() {
    let underlying = BenchmarkError.invalidObservation("example")
    let error = BenchmarkExecutionError(benchmark: "sum", phase: .measurement, underlying: underlying)
    #expect(String(describing: error) == "sum failed during measurement: invalid observation: example")
    #expect(error.underlying as? BenchmarkError == underlying)

    let cleanup = BenchmarkExecutionError(benchmark: "sum", phase: .teardown, underlying: underlying)
    let aggregate = BenchmarkCleanupError(primary: error, cleanupFailures: [cleanup])
    #expect(aggregate.description.contains(error.description))
    #expect(aggregate.description.contains("sum teardown: invalid observation: example"))

    #expect(
        String(describing: BenchmarkDocumentError.unsupportedVersion(99))
            == "unsupported benchmark document schema version: 99"
    )
}
