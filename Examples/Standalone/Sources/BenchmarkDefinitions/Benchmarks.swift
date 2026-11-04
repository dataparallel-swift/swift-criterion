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

public struct ReduceSum: BenchmarkOperation {
    public init() {}
    public func run(_ input: [Int]) -> Int {
        input.reduce(0, +)
    }
}

public struct LoopSum: BenchmarkOperation {
    public init() {}
    public func run(_ input: [Int]) -> Int {
        var total = 0
        for value in input {
            total += value
        }
        return total
    }
}

public struct AwaitedSum: AsyncBenchmarkOperation {
    public init() {}
    public nonisolated(nonsending) func run(_ input: [Int]) async -> Int {
        await Task.yield()
        return input.reduce(0, +)
    }
}

/// Shared by the timing executable and consumer correctness tests. A future
/// memory executable can import this module without linking CriterionCLI.
public func makeBenchmarks() throws -> BenchmarkSuite {
    let synchronous = try BenchmarkContract(workloadID: "sum-int-1024/v1", operation: "sum one array of 1024 integers",
                                            execution: .synchronous, mutationScope: .immutable)
    let asynchronous = try BenchmarkContract(workloadID: "sum-int-1024/v1", operation: "await yield and sum one array of 1024 integers",
                                             execution: .asynchronous, mutationScope: .immutable)
    let reductions = try BenchmarkCase.group("sum", cases: [
        .init(Benchmark("reduce", setup: { Array(0 ..< 1024) }, operation: ReduceSum()), contract: synchronous),
        .init(Benchmark("loop", setup: { Array(0 ..< 1024) }, operation: LoopSum()), contract: synchronous),
        .init(unsupported: "gpu", contract: synchronous, reason: "example has no GPU backend"),
    ])
    let awaited = try BenchmarkCase(Benchmark("async/sum", setup: { Array(0 ..< 1024) }, operation: AwaitedSum()), contract: asynchronous)
    return try .init(cases: reductions + [awaited], comparisons: [
        .init("sum algorithms", baseline: "sum/reduce", contenders: ["sum/loop"]),
    ])
}
