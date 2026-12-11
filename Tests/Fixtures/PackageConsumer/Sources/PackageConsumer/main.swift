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
import CriterionCLI
import Foundation

func checkResultFiles(_ paths: [String]) throws {
    precondition(paths.count == 3)
    let timingURL = URL(fileURLWithPath: paths[0])
    let memoryURL = URL(fileURLWithPath: paths[1])
    let bundleURL = URL(fileURLWithPath: paths[2])
    let timingData = try Data(contentsOf: timingURL)
    let memoryData = try Data(contentsOf: memoryURL)
    let bundleData = try Data(contentsOf: bundleURL)

    let timing = try BenchmarkDocument.read(from: timingURL)
    let memory = try MemoryDocument.read(from: memoryURL)
    let bundle = try BenchmarkResultBundle.read(from: bundleURL)
    precondition(timing.benchmarks.map(\.name) == ["first", "later", "gpu"])
    precondition(memory.status == .complete && memory.records.map(\.descriptor.name) == ["first"])
    precondition(bundle.timing.benchmarks.map(\.name) == ["first"])
    precondition(bundle.memory.status == .complete && bundle.memory.records.map(\.descriptor.name) == ["first"])

    let decodedTiming = try BenchmarkDocument.decode(timingData)
    let decodedMemory = try MemoryDocument.decode(memoryData)
    let decodedBundle = try BenchmarkResultBundle.decode(bundleData)
    precondition(timing == decodedTiming && memory == decodedMemory && bundle == decodedBundle)
    for (url, data, expected) in [
        (timingURL, timingData, BenchmarkResultFile.timing(timing)),
        (memoryURL, memoryData, BenchmarkResultFile.memory(memory)),
        (bundleURL, bundleData, BenchmarkResultFile.bundle(bundle)),
    ] {
        let fromFile = try BenchmarkResultFile.read(from: url)
        let fromData = try BenchmarkResultFile.decode(data)
        precondition(fromFile == expected && fromData == expected)
    }
}

if CommandLine.arguments.count > 1 {
    try checkResultFiles(Array(CommandLine.arguments.dropFirst()))
    print("Validated timing, memory and bundled results")
    exit(0)
}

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
print("Criterion and CriterionCLI imported successfully")
