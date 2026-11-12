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

private enum KernelFailure: Error, Equatable { case rejected(Int) }

private func kernel(_ input: Int) throws(KernelFailure) -> Int {
    if input < 0 {
        throw .rejected(input)
    }
    return input + 1
}

private struct TypedKernel: BenchmarkOperation {
    func run(_ input: Int) throws(KernelFailure) -> Int {
        try kernel(input)
    }
}

private struct NonthrowingKernel: BenchmarkOperation {
    func run(_ input: Int) -> Int {
        input + 1
    }
}

private struct UntypedKernel: BenchmarkOperation {
    func run(_ input: Int) throws -> Int {
        try kernel(input)
    }
}

@Test func failureAssociatedTypeAndInnerLoopPreserveTypedThrows() throws {
    func requireFailure<Operation: BenchmarkOperation>(_: Operation, _: Operation.Failure.Type) {}
    requireFailure(TypedKernel(), KernelFailure.self)
    requireFailure(NonthrowingKernel(), Never.self)
    requireFailure(UntypedKernel(), (any Error).self)

    func repeatTyped(_ input: Int) throws(KernelFailure) {
        try OperationLoop.repeatOperations(input, iterations: 3, operation: kernel)
    }
    do {
        try repeatTyped(-7)
        Issue.record("typed loop unexpectedly succeeded")
    } catch {
        // This equality requires KernelFailure, not an any Error cast.
        #expect(error == .rejected(-7))
    }
    try repeatTyped(1)
}

@Test func typedOperationsWorkAcrossPublicPathsAndRetainFailurePayloads() throws {
    let config = try BenchmarkConfiguration(
        samples: 2,
        targetSampleNanoseconds: 1,
        batchMultipliers: [1, 2],
        warmupIterations: 0,
        maximumCalibrationBatches: 1,
        maximumIterationsPerBatch: 2,
        statistics: .init(resamples: 20, maximumAttempts: 200)
    )

    for input in [1, -7] {
        let closure = Benchmark("typed-closure", setup: { input }, operation: kernel)
        let concrete = Benchmark("typed-concrete", setup: { input }, operation: TypedKernel())
        let paths: [() throws -> Void] = [
            { _ = try BenchmarkRunner.run([closure], configuration: config) },
            { _ = try BenchmarkRunner.run([concrete], configuration: config) },
            {
                _ = try BenchmarkRunner.measure(
                    "typed-direct",
                    configuration: config,
                    setup: { input },
                    operation: kernel
                )
            },
            { _ = try BenchmarkRunner.measure(
                "typed-direct-concrete",
                configuration: config,
                setup: { input },
                operation: TypedKernel()
            ) },
            { try BenchmarkRunner.smoke([closure]) },
            { try BenchmarkRunner.smoke([concrete]) },
        ]

        for (index, path) in paths.enumerated() {
            do {
                try path()
                #expect(input > 0)
            } catch let error as BenchmarkExecutionError {
                #expect(input < 0)
                #expect(error.phase == (index < 4 ? .calibration : .smoke))
                #expect(error.underlying as? KernelFailure == .rejected(input))
            }
        }
    }
}
