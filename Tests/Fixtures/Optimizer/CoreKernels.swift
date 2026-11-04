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

@inline(__always)
func coreMix(_ input: UInt64) -> UInt64 {
    let value = input &* 0x9E37_79B9_7F4A_7C15
    return value ^ (value >> 17)
}

struct CoreScalar: BenchmarkOperation {
    func run(_ input: UInt64) -> UInt64 {
        coreMix(input)
    }
}

@_silgen_name("core_direct")
public func coreDirect(_ input: UInt64, _ configuration: BenchmarkConfiguration) throws -> BenchmarkResult {
    try BenchmarkRunner.measure("direct", configuration: configuration, setup: { input }, operation: coreMix)
}

@_silgen_name("core_direct_concrete")
public func coreDirectConcrete(_ input: UInt64, _ configuration: BenchmarkConfiguration) throws -> BenchmarkResult {
    try BenchmarkRunner.measure("direct-concrete", configuration: configuration, setup: { input }, operation: CoreScalar())
}

@_silgen_name("core_registered_closure")
public func coreRegisteredClosure(_ input: UInt64) -> Benchmark {
    Benchmark("closure", setup: { input }, operation: coreMix)
}

@_silgen_name("core_registered_concrete")
public func coreRegisteredConcrete(_ input: UInt64) -> Benchmark {
    Benchmark("concrete", setup: { input }, operation: CoreScalar())
}

struct CoreArray: BenchmarkOperation {
    func run(_ input: [UInt64]) -> [UInt64] {
        input.map { $0 &* 3 &+ 1 }
    }
}

@_silgen_name("core_registered_array")
public func coreRegisteredArray(_ input: [UInt64]) -> Benchmark {
    Benchmark("array", setup: { input }, operation: CoreArray())
}

final class CorePayload {
    let values: [UInt64]
    init(_ values: [UInt64]) {
        self.values = values
    }
}

struct CoreOwned: BenchmarkOperation {
    func run(_ input: [UInt64]) -> CorePayload {
        CorePayload(input.map { $0 &* 3 &+ 1 })
    }
}

@_silgen_name("core_registered_owned")
public func coreRegisteredOwned(_ input: [UInt64]) -> Benchmark {
    Benchmark("owned", setup: { input }, operation: CoreOwned())
}

@_silgen_name("core_constant")
public func coreConstant() -> Benchmark {
    Benchmark("constant", setup: { UInt64(49) }, operation: CoreScalar())
}

struct ThrowingInput {
    let value: UInt64
    let fails: Bool
}

enum CoreFailure: Error { case expected }

public enum CoreTypedFailure: Error { case rejected(UInt64) }

@inline(never)
@_silgen_name("core_typed_kernel")
public func coreTypedKernel(_ input: UInt64) throws(CoreTypedFailure) -> UInt64 {
    if input & (1 << 63) != 0 {
        throw .rejected(input)
    }
    return coreMix(input)
}

struct CoreTyped: BenchmarkOperation {
    func run(_ input: UInt64) throws(CoreTypedFailure) -> UInt64 {
        try coreTypedKernel(input)
    }
}

@_silgen_name("core_registered_typed")
public func coreRegisteredTyped(_ input: UInt64) -> Benchmark {
    Benchmark("typed", setup: { input }, operation: CoreTyped())
}

@_silgen_name("core_registered_typed_closure")
public func coreRegisteredTypedClosure(_ input: UInt64) -> Benchmark {
    Benchmark("typed-closure", setup: { input }, operation: coreTypedKernel)
}

struct CoreThrowing: BenchmarkOperation {
    func run(_ input: ThrowingInput) throws -> UInt64 {
        if input.fails {
            throw CoreFailure.expected
        }
        return coreMix(input.value)
    }
}

@_silgen_name("core_registered_throwing")
public func coreRegisteredThrowing(_ input: UInt64) -> Benchmark {
    Benchmark("throwing", setup: { ThrowingInput(value: input, fails: false) }, operation: CoreThrowing())
}

@_silgen_name("core_group")
public func coreGroup(_ input: UInt64, _ configuration: BenchmarkConfiguration) throws -> [BenchmarkResult] {
    try BenchmarkRunner.run(BenchmarkGroup("group", benchmarks: [
        coreRegisteredConcrete(input), coreRegisteredClosure(input), coreRegisteredThrowing(input),
    ]), configuration: configuration)
}

@_silgen_name("core_suite")
public func coreSuite(_ input: UInt64, _ configuration: BenchmarkConfiguration) throws -> BenchmarkSuiteResult {
    let contract = try BenchmarkContract(workloadID: "mix", operation: "one mix", execution: .synchronous, mutationScope: .immutable)
    let suite = try BenchmarkSuite(cases: [
        .init(coreRegisteredConcrete(input), contract: contract),
        .init(coreRegisteredClosure(input), contract: contract),
    ], comparisons: [.init("mix", baseline: "concrete", contenders: ["closure"])])
    return try BenchmarkRunner.run(suite, configuration: configuration)
}
