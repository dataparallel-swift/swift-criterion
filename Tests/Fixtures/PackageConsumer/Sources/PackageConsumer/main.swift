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

import Criterion
import CriterionTimingCLI
import Foundation

let configuration = try BenchmarkConfiguration(
    samples: 4,
    targetSampleNanoseconds: 1,
    batchMultipliers: [1, 2],
    maximumCalibrationBatches: 2,
    maximumIterationsPerBatch: 16,
    statistics: .init(resamples: 20, maximumAttempts: 200)
)
let benchmark = Benchmark("sum", setup: { [1, 2, 3] }) { values in values.reduce(0, +) }
try BenchmarkRunner.smoke([benchmark])
let result = try BenchmarkRunner.run([benchmark], configuration: configuration)
precondition(result.count == 1 && result[0].samples.count == 4)
let estimate: BenchmarkEstimate = result[0].estimate
if let ns = estimate.nanosecondsPerOperation {
    precondition(ns > 0 && estimate.unavailableReason == nil)
} else {
    precondition(estimate.unavailableReason != nil)
}

precondition(estimate.interval == result[0].statistics.slopeBootstrap)

enum ConsumerFailure: Error, Equatable { case rejected(Int) }
struct TypedOperation: BenchmarkOperation {
    func run(_ input: Int) throws(ConsumerFailure) -> Int {
        if input < 0 {
            throw .rejected(input)
        }
        return input + 1
    }
}

try BenchmarkRunner.smoke([Benchmark("typed", setup: { 1 }, operation: TypedOperation())])
do {
    try BenchmarkRunner.smoke([Benchmark("typed-failure", setup: { -7 }, operation: TypedOperation())])
    preconditionFailure("typed operation should fail")
} catch let error as BenchmarkExecutionError {
    precondition(error.underlying as? ConsumerFailure == .rejected(-7))
}

final class ConsumerState { var calls = 0 }
struct AsyncTypedOperation: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: Int) async throws(ConsumerFailure) -> Int {
        await Task.yield()
        if input < 0 {
            throw .rejected(input)
        }
        return input + 1
    }
}

let state = ConsumerState()
let asynchronous = Benchmark("asynchronous", setup: { state }) { value in
    MainActor.assertIsolated()
    await Task.yield()
    MainActor.assertIsolated()
    value.calls += 1
    return value.calls
}

let mixed = try await BenchmarkRunner.runAsync([benchmark, asynchronous], configuration: configuration)
precondition(mixed.map(\.execution) == [.synchronous, .asynchronous] && state.calls > 0)
let directAsync = try await BenchmarkRunner.measureAsync(
    "typed-async",
    configuration: configuration,
    setup: { 1 },
    operation: AsyncTypedOperation()
)
precondition(directAsync.execution == .asynchronous)
do {
    try await BenchmarkRunner.smokeAsync(
        [Benchmark("typed-async-failure", setup: { -7 }, operation: AsyncTypedOperation())]
    )
    preconditionFailure("typed async operation should fail")
} catch let error as BenchmarkExecutionError {
    precondition(error.underlying as? ConsumerFailure == .rejected(-7))
}

let provenance = try BenchmarkProvenance(
    identity: mixed[0].identity,
    operatingSystem: "Linux",
    architecture: "aarch64",
    logicalProcessorCount: 1,
    processorModel: .unavailable(reason: "consumer fixture"),
    toolchain: .unavailable(reason: "consumer fixture"),
    buildConfiguration: .known("release"),
    sources: [.init(identifier: "criterion", revision: .unavailable(reason: "local dependency"), dirty: nil)],
    commandLine: []
)
let records = try mixed.map { try BenchmarkRecord(result: $0) }
let document = try BenchmarkDocument.sequential(provenance: provenance, benchmarks: records)
let restored = try JSONDecoder().decode(BenchmarkDocument.self, from: document.json())
precondition(restored == document && restored.comparisons.isEmpty)
print("Criterion and CriterionTimingCLI imported successfully")
