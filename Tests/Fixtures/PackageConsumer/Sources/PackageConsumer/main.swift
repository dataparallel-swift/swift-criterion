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

let configuration = try BenchmarkConfiguration(
    samples: 4, targetSampleNanoseconds: 1, batchMultipliers: [1, 2],
    maximumCalibrationBatches: 2, maximumIterationsPerBatch: 16,
    statistics: .init(resamples: 20, maximumAttempts: 200)
)
let benchmark = Benchmark("sum", setup: { [1, 2, 3] }) { values in values.reduce(0, +) }
try BenchmarkRunner.smoke([benchmark])
let result = try BenchmarkRunner.run([benchmark], configuration: configuration)
precondition(result.count == 1 && result[0].samples.count == 4)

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

print("Criterion and CriterionCLI imported successfully")
