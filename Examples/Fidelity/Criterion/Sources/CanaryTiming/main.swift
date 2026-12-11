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

import CanaryWork
import Criterion
import CriterionCLI
import FidelityKernels
import Foundation

struct ScalarOperation: BenchmarkOperation {
    func run(_ input: UInt64) -> UInt64 {
        canaryScalar(input)
    }
}

struct ArrayOperation: BenchmarkOperation {
    func run(_ input: [UInt64]) -> [UInt64] {
        canaryArray(input)
    }
}

struct KernelOperation<Kernel: FidelityKernel>: BenchmarkOperation {
    let kernel: Kernel

    func run(_ input: Kernel.Input) -> Kernel.Output {
        kernel.run(input)
    }
}

func definition(_ name: String, kernel: some FidelityKernel) -> Benchmark {
    Benchmark(name, setup: { kernel.makeInput() }, operation: KernelOperation(kernel: kernel))
}

func canarySuite() throws -> BenchmarkSuite {
    let churn = definition("order/churn", kernel: AllocationChurn(byteCount: 1000, live: 256))
    let predecessor = definition("order/predecessor", kernel: HeatStencil(size: 256, buffers: .allocated))
    let ordered: [Benchmark] = switch ProcessInfo.processInfo.environment["FIDELITY_CHURN_ORDER"] {
    case nil, "first": [churn, predecessor]
    case "after": [predecessor, churn]
    case let value?: fatalError("unrecognized FIDELITY_CHURN_ORDER: \(value)")
    }
    let benchmarks = ordered + [
        Benchmark("inline/scalar/closure", setup: { scalarInput }) { canaryScalar($0) },
        Benchmark("inline/scalar/concrete", setup: { scalarInput }, operation: ScalarOperation()),
        Benchmark("inline/array/closure", setup: { arrayInput }) { canaryArray($0) },
        Benchmark("inline/array/concrete", setup: { arrayInput }, operation: ArrayOperation()),
        matchedControl("matched/reference/4096", count: 4096),
        matchedControl("matched/reference/8192", count: 8192),
    ]
    return try BenchmarkSuite(
        benchmarks: benchmarks,
        comparisons: [
            BenchmarkComparison(
                "matched/equal",
                baseline: matchedControl("baseline", count: 4096),
                contenders: [matchedControl("contender", count: 4096)]
            ),
            BenchmarkComparison(
                "matched/double",
                baseline: matchedControl("baseline", count: 4096),
                contenders: [matchedControl("contender", count: 8192)]
            ),
        ]
    )
}

func matchedControl(_ name: String, count: Int) -> Benchmark {
    definition(name, kernel: DotProduct(count: count))
}

final class OutputToken {
    let values: [UInt64]

    init(_ values: [UInt64]) {
        self.values = values
    }
}

/// The token owns the returned array. A weak reference detects if the
/// harness kept the previous output alive into the next invocation or teardown.
final class OutputCheck {
    weak var previous: OutputToken?
    private(set) var calls = 0

    func observe(_ output: [UInt64]) -> OutputToken {
        precondition(previous == nil, "prior output retained across operations")
        verifyArray(output)
        calls += 1
        let token = OutputToken(output)
        previous = token
        return token
    }

    func finish() {
        precondition(previous == nil, "final output retained into teardown")
    }
}

struct CheckedArrayOperation: BenchmarkOperation {
    func run(_ check: OutputCheck) -> OutputToken {
        check.observe(canaryArray(arrayInput))
    }
}

struct CheckedScalarOperation: BenchmarkOperation {
    func run(_ input: UInt64) -> UInt64 {
        let result = canaryScalar(input)
        verifyScalar(result)
        return result
    }
}

func verifyOperationResults() throws {
    for (count, expected) in [(4096, 8190.125), (8192, 16384.5)] {
        let dot = DotProduct(count: count)
        precondition(dot.run(dot.makeInput()) == expected, "wrong dot product for \(count) elements")
    }

    let closure = OutputCheck()
    let concrete = OutputCheck()
    let benchmarks = [
        Benchmark("check/scalar/closure", setup: { scalarInput }) { input in
            let output = canaryScalar(input)
            verifyScalar(output)
            return output
        },
        Benchmark("check/scalar/concrete", setup: { scalarInput }, operation: CheckedScalarOperation()),
        Benchmark("check/array/closure", setup: { closure }, teardown: { $0.finish() }) {
            $0.observe(canaryArray(arrayInput))
        },
        Benchmark(
            "check/array/concrete",
            setup: { concrete },
            teardown: { $0.finish() },
            operation: CheckedArrayOperation()
        ),
    ]
    let configuration = try BenchmarkConfiguration(
        samples: 5,
        targetSampleNanoseconds: 100_000,
        warmupIterations: 5,
        statistics: .init(resamples: 20)
    )
    let results = try BenchmarkRunner.run(benchmarks, configuration: configuration)
    precondition(results.map(\.name) == benchmarks.map(\.name), "missing diagnostic results")
    for (name, check) in [("check/array/closure", closure), ("check/array/concrete", concrete)] {
        let result = results.first { $0.name == name }!
        let expected = result.configuration.warmupIterations
            + result.calibration.observations.reduce(0) { $0 + $1.iterations }
            + result.samples.reduce(0) { $0 + $1.iterations }
        precondition(check.calls == expected, "unexpected operation count for \(name)")
    }
    print("verified scalar, array, and dot product results, and output release through both APIs")
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--verify"] {
    try verifyOperationResults()
} else if arguments.count == 2, arguments[0] == "--plain", let canary = InlineCanary(rawValue: arguments[1]) {
    print(canary.plainMedian())
} else {
    await BenchmarkCommand.main(canarySuite)
}
