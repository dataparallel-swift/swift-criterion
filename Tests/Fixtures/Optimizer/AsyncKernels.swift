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
func asyncMix(_ input: UInt64) -> UInt64 {
    let mixed = input &* 0x9E37_79B9_7F4A_7C15
    return mixed ^ (mixed >> 17)
}

struct NativeScalar: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: UInt64) async -> UInt64 {
        asyncMix(input)
    }
}

struct SuspendingScalar: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: UInt64) async -> UInt64 {
        await Task.yield()
        return asyncMix(input)
    }
}

struct NativeArray: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: [UInt64]) async -> [UInt64] {
        await Task.yield()
        return input.map { $0 &* 3 &+ 1 }
    }
}

final class NativePayload {
    let values: [UInt64]
    init(_ values: [UInt64]) {
        self.values = values
    }
}

struct NativeOwned: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: [UInt64]) async -> NativePayload {
        await Task.yield()
        return NativePayload(input.map { $0 &* 3 &+ 1 })
    }
}

public enum NativeFailure: Error { case rejected(UInt64) }

@_silgen_name("native_typed_kernel")
public nonisolated(nonsending) func nativeTypedKernel(_ input: UInt64) async throws(NativeFailure) -> UInt64 {
    await Task.yield()
    if input & (1 << 63) != 0 {
        throw .rejected(input)
    }
    return asyncMix(input)
}

struct NativeTyped: AsyncBenchmarkOperation {
    nonisolated(nonsending) func run(_ input: UInt64) async throws(NativeFailure) -> UInt64 {
        try await nativeTypedKernel(input)
    }
}

@_silgen_name("native_direct")
public nonisolated(nonsending) func nativeDirect(_ input: UInt64, _ configuration: BenchmarkConfiguration) async throws -> BenchmarkResult {
    try await BenchmarkRunner.measureAsync("direct", configuration: configuration, setup: { input }, operation: NativeScalar())
}

@_silgen_name("native_registered")
public func nativeRegistered(_ input: UInt64) -> Benchmark {
    Benchmark("native", setup: { input }, operation: NativeScalar())
}

@_silgen_name("native_suspending")
public func nativeSuspending(_ input: UInt64) -> Benchmark {
    Benchmark("yield", setup: { input }, operation: SuspendingScalar())
}

@_silgen_name("native_closure")
public func nativeClosure(_ input: UInt64) -> Benchmark {
    Benchmark("closure", setup: { input }) { value in
        await Task.yield()
        return asyncMix(value)
    }
}

@_silgen_name("native_typed")
public func nativeTyped(_ input: UInt64) -> Benchmark {
    Benchmark("typed", setup: { input }, operation: NativeTyped())
}

@_silgen_name("native_typed_closure")
public func nativeTypedClosure(_ input: UInt64) -> Benchmark {
    Benchmark("typed-closure", setup: { input }, operation: nativeTypedKernel)
}

@_silgen_name("native_array")
public func nativeArray(_ input: [UInt64]) -> Benchmark {
    Benchmark("array", setup: { input }, operation: NativeArray())
}

@_silgen_name("native_owned")
public func nativeOwned(_ input: [UInt64]) -> Benchmark {
    Benchmark("owned", setup: { input }, operation: NativeOwned())
}

@_silgen_name("native_group")
public nonisolated(nonsending) func nativeGroup(_ input: UInt64, _ configuration: BenchmarkConfiguration) async throws -> [BenchmarkResult] {
    try await BenchmarkRunner.runAsync(BenchmarkGroup("mixed", benchmarks: [
        Benchmark("sync", setup: { input }) { asyncMix($0) }, nativeRegistered(input), nativeSuspending(input),
    ]), configuration: configuration)
}

@_silgen_name("native_suite")
public nonisolated(nonsending) func nativeSuite(_ input: UInt64, _ configuration: BenchmarkConfiguration) async throws -> BenchmarkSuiteResult {
    let contract = try BenchmarkContract(workloadID: "mix", operation: "one mix", execution: .asynchronous, mutationScope: .immutable)
    let suite = try BenchmarkSuite(cases: [
        .init(nativeRegistered(input), contract: contract),
        .init(nativeSuspending(input), contract: contract),
    ], comparisons: [.init("mix", baseline: "native", contenders: ["yield"])])
    return try await BenchmarkRunner.runAsync(suite, configuration: configuration)
}
