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
    let reduce  = Benchmark("reduce", setup: { Array(0 ..< 1024) }, operation: ReduceSum())
    let loop    = Benchmark("loop", setup: { Array(0 ..< 1024) }, operation: LoopSum())
    let awaited = Benchmark("async/sum", setup: { Array(0 ..< 1024) }, operation: AwaitedSum())

    return try .init(
        benchmarks: [.unsupported("sum/gpu", reason: "example has no GPU backend"), awaited],
        comparisons: [
            .init(
                "sum",
                description: "Sum one array of 1024 integers",
                baseline: reduce,
                contenders: [loop]
            ),
        ]
    )
}
