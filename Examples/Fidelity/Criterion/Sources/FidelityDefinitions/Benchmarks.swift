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
import FidelityKernels

/// Adapts a shared kernel to Criterion's concrete operation protocol.
struct KernelOperation<Kernel: FidelityKernel>: BenchmarkOperation {
    let kernel: Kernel

    func run(_ input: Kernel.Input) -> Kernel.Output {
        kernel.run(input)
    }
}

/// Every kernel as an individual benchmark under its shared name, plus each
/// decision pair as a matched-round comparison named `compare/<group>` with
/// members `baseline` and `contender`.
///
/// Name filters are substring matches, so `--filter heat/reused-64` selects one
/// individual kernel and `--filter compare/heat-64` selects one comparison.
public func makeFidelityBenchmarks() throws -> BenchmarkSuite {
    var registrar = Registrar()
    visitFidelityKernels(&registrar)

    let comparisons = fidelityComparisons.map { pair in
        BenchmarkComparison(
            "compare/\(pair.group)",
            baseline: registrar.make[pair.baseline]!("baseline"),
            contenders: [registrar.make[pair.contender]!("contender")]
        )
    }
    return try BenchmarkSuite(benchmarks: registrar.individual, comparisons: comparisons)
}

private struct Registrar: FidelityKernelVisitor {
    var individual: [Benchmark] = []
    var make: [String: (String) -> Benchmark] = [:]

    mutating func visit(_ kernel: some FidelityKernel) {
        let operation = KernelOperation(kernel: kernel)
        let definition = { (name: String) in
            Benchmark(
                name,
                setup: {
                    reportFidelityThread(adapter: "criterion", kernel: kernel.name)
                    return kernel.makeInput()
                },
                operation: operation
            )
        }
        individual.append(definition(kernel.name))
        make[kernel.name] = definition
    }
}
