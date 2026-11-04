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

/// A concrete native async operation. Invocation inherits the caller's actor;
/// Input, Output and the operation need not be Sendable. Explicit executor hops
/// chosen inside the operation remain part of its measured work.
public protocol AsyncBenchmarkOperation {
    associatedtype Input
    associatedtype Output
    /// Preserved through awaited repetition, including `Never` for a
    /// nonthrowing method. Host callbacks widen only a failed batch's error.
    associatedtype Failure: Error
    nonisolated(nonsending) func run(_ input: Input) async throws(Failure) -> Output
}

public extension Benchmark {
    /// Declares an async case with deferred, caller-isolated setup. Setup runs
    /// once for a selected case, outside timing. Every operation is awaited to
    /// its return. When returning tasks/tickets, await their underlying work
    /// inside the operation if completion defines the measured unit.
    /// Typed failures stay concrete through repetition. Captured state and
    /// reference-input mutation remain the caller's responsibility.
    @inlinable
    init<Input, Failure: Error>(
        _ name: String,
        setup: nonisolated(nonsending) @escaping () async throws -> Input,
        operation: nonisolated(nonsending) @escaping (Input) async throws(Failure) -> some Any
    ) {
        self.name = name
        body = .asynchronous {
            let input = try await setup()
            return PreparedAsyncBenchmark(
                warmup: { try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation) }
            )
        }
    }

    /// Concrete async operation route. Uses the same fixture/measurement contract
    /// as the async closure initializer, with a specialization opportunity.
    @inlinable
    init<Operation: AsyncBenchmarkOperation>(
        _ name: String,
        setup: nonisolated(nonsending) @escaping () async throws -> Operation.Input,
        operation: Operation
    ) {
        self.name = name
        body = .asynchronous {
            let input = try await setup()
            return PreparedAsyncBenchmark(
                warmup: { try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation.run) },
                batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation.run) }
            )
        }
    }
}

@usableFromInline
struct PreparedAsyncBenchmark {
    @usableFromInline let warmup: nonisolated(nonsending) (Int) async throws -> Void
    @usableFromInline let batch: nonisolated(nonsending) (Int) async throws -> BatchObservation

    @usableFromInline
    init(warmup: nonisolated(nonsending) @escaping (Int) async throws -> Void,
         batch: nonisolated(nonsending) @escaping (Int) async throws -> BatchObservation)
    {
        self.warmup = warmup
        self.batch = batch
    }
}

public extension BenchmarkRunner {
    /// Direct nonescaping async setup/operation path. Inherits caller isolation
    /// by default, including for non-Sendable fixtures and outputs. Setup and
    /// analysis are outside timing; suspension/resumption, output observation
    /// and release are inside. No blocking bridge or per-operation Task is used.
    @inlinable
    static func measureAsync<Input, Failure: Error>(
        _ name: String, configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        setup: nonisolated(nonsending) () async throws -> Input,
        operation: nonisolated(nonsending) (Input) async throws(Failure) -> some Any
    ) async throws -> BenchmarkResult {
        guard !name.isEmpty else { throw BenchmarkError.invalidBenchmarkNames }
        let identity = BenchmarkRunIdentity()
        let input: Input
        do {
            try Task.checkCancellation()
            input = try await setup()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }
        return try await collectAsync(name: name, configuration: configuration, identity: identity, isolation: isolation,
                                      warmup: { try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                                      batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation) })
    }

    /// Direct concrete async operation path with nonescaping setup, using the
    /// same caller-isolation and measured boundary as the closure path.
    @inlinable
    static func measureAsync<Operation: AsyncBenchmarkOperation>(
        _ name: String, configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        setup: nonisolated(nonsending) () async throws -> Operation.Input,
        operation: Operation
    ) async throws -> BenchmarkResult {
        guard !name.isEmpty else { throw BenchmarkError.invalidBenchmarkNames }
        let identity = BenchmarkRunIdentity()
        let input: Operation.Input
        do {
            try Task.checkCancellation()
            input = try await setup()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }
        return try await collectAsync(name: name, configuration: configuration, identity: identity, isolation: isolation,
                                      warmup: { try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation.run) },
                                      batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation.run) })
    }

    /// Executes selected sync/async cases sequentially on the caller's isolation
    /// context. Sync cases retain their synchronous path. Names are validated
    /// before selection; setup/operation failure or cancellation aborts the suite
    /// with context and no partial results. Cancellation is checked between
    /// batches; operations must cooperate for prompt cancellation while awaiting.
    static func runAsync(
        _ benchmarks: [Benchmark], configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        matching: (String) -> Bool = { _ in true }
    ) async throws -> [BenchmarkResult] {
        let identity = BenchmarkRunIdentity()
        var results: [BenchmarkResult] = []
        for benchmark in try selected(benchmarks, matching: matching) {
            switch benchmark.body {
            case let .synchronous(prepare):
                let prepared = try MeasurementEngine.perform(benchmark.name, .setup, prepare)
                try results.append(collect(name: benchmark.name, configuration: configuration, identity: identity,
                                           warmup: prepared.warmup, batch: prepared.batch))
            case let .asynchronous(prepare):
                let prepared = try await MeasurementEngine.performAsync(benchmark.name, .setup, isolation: isolation, prepare)
                let result = try await collectAsync(name: benchmark.name, configuration: configuration, identity: identity, isolation: isolation,
                                                    warmup: prepared.warmup, batch: prepared.batch)
                results.append(result)
            }
        }
        return results
    }

    /// Executes an organizational group using qualified names. Cases remain
    /// sequential; this does not establish matched comparison rounds.
    static func runAsync(
        _ group: BenchmarkGroup, configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        matching: (String) -> Bool = { _ in true }
    ) async throws -> [BenchmarkResult] {
        try await runAsync(qualified(group), configuration: configuration, isolation: isolation, matching: matching)
    }

    /// Fixed-count mixed-suite execution without timing/calibration/analysis.
    /// Awaits async operations to completion, preserving caller isolation.
    static func smokeAsync(
        _ benchmarks: [Benchmark], iterations: Int = 1,
        isolation: isolated (any Actor)? = #isolation,
        matching: (String) -> Bool = { _ in true }
    ) async throws {
        guard (1 ... maximumExactIterations).contains(iterations) else {
            throw BenchmarkError.invalidConfiguration("smoke iterations must be in 1...2^53")
        }
        for benchmark in try selected(benchmarks, matching: matching) {
            switch benchmark.body {
            case let .synchronous(prepare):
                let prepared = try MeasurementEngine.perform(benchmark.name, .setup, prepare)
                try MeasurementEngine.perform(benchmark.name, .smoke) { try prepared.warmup(iterations) }
            case let .asynchronous(prepare):
                let prepared = try await MeasurementEngine.performAsync(benchmark.name, .setup, isolation: isolation, prepare)
                try await MeasurementEngine.performAsync(benchmark.name, .smoke, isolation: isolation) {
                    try await prepared.warmup(iterations)
                }
            }
        }
    }
}

extension BenchmarkRunner {
    @usableFromInline
    static func collectAsync(
        name: String, configuration: BenchmarkConfiguration, identity: BenchmarkRunIdentity = .init(), isolation: isolated (any Actor)? = #isolation,
        warmup: nonisolated(nonsending) (Int) async throws -> Void,
        batch: nonisolated(nonsending) (Int) async throws -> BatchObservation
    ) async throws -> BenchmarkResult {
        try await MeasurementEngine.collectAsync(name: name, configuration: configuration, identity: identity, isolation: isolation,
                                                 warmup: warmup, batch: batch)
    }
}
