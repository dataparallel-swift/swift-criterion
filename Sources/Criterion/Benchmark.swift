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

import Foundation

/// A concrete operation supports specialization after heterogeneous benchmark
/// registration. Its input and output remain statically typed; it performs one
/// declared unit of work, without a harness repetition loop.
public protocol BenchmarkOperation {
    associatedtype Input
    associatedtype Output
    /// Preserved through the operation loop; host execution wraps a failure
    /// only after it leaves that loop. Nonthrowing operations infer `Never`.
    associatedtype Failure: Error
    func run(_ input: Input) throws(Failure) -> Output
}

/// One executable or unsupported definition. Setup is deferred until selected,
/// runs once per placement, and supplies input reused through warmup/calibration/
/// samples. Returning output lets the harness observe it without value erasure.
/// Copies/repeated declarations request independent executions, not shared samples.
public struct Benchmark {
    public let name: String
    /// Optional description of one complete invocation, including any internal loop.
    public let description: String?
    public let unsupportedReason: String?

    @usableFromInline
    let body: BenchmarkBody

    /// Nil for unsupported definitions; otherwise derived from the operation.
    public var execution: BenchmarkExecution? {
        switch body {
        case .synchronous: .synchronous
        case .asynchronous: .asynchronous
        case .unsupported: nil
        }
    }

    /// Setup/teardown are excluded from timing. After successful setup, teardown
    /// runs exactly once on success, failure or cancellation, before the next
    /// independent case. Comparison fixtures coexist until their rounds finish.
    /// A teardown failure aborts the suite; simultaneous failures are retained in
    /// BenchmarkCleanupError. Setup failure does not invoke teardown.
    /// Failures stay typed through repetition and are wrapped after leaving the batch.
    /// Reference-input mutation remains caller-owned; no per-operation reset occurs.
    @inlinable
    public init<Input, Failure: Error>(
        _ name: String,
        description: String? = nil,
        setup: @escaping () throws -> Input,
        teardown: @escaping (Input) throws -> Void = { _ in },
        operation: @escaping (Input) throws(Failure) -> some Any
    ) {
        self.name = name
        self.description = description
        self.unsupportedReason = nil
        self.body = .synchronous {
            let input = try setup()
            return PreparedBenchmark(
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation) },
                teardown: { try teardown(input) }
            )
        }
    }

    /// Concrete-operation alternative supporting compiler-dependent specialization.
    /// Uses the same lifecycle as the closure initializer; conformance is optional.
    @inlinable
    public init<Operation: BenchmarkOperation>(
        _ name: String,
        description: String? = nil,
        setup: @escaping () throws -> Operation.Input,
        teardown: @escaping (Operation.Input) throws -> Void = { _ in },
        operation: Operation
    ) {
        self.name = name
        self.description = description
        unsupportedReason = nil
        body = .synchronous {
            let input = try setup()
            return PreparedBenchmark(
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation.run) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation.run) },
                teardown: { try teardown(input) }
            )
        }
    }

    /// Convenience for an operation without prepared input. Observation and
    /// output release remain measured; optional teardown remains unmeasured.
    @inlinable
    public init<Failure: Error>(
        _ name: String,
        description: String? = nil,
        teardown: @escaping () throws -> Void = {},
        operation: @escaping () throws(Failure) -> some Any
    ) {
        self.init(
            name,
            description: description,
            setup: { () },
            teardown: { _ in try teardown() },
            operation: { (_: Void) throws(Failure) in try operation() }
        )
    }

    /// An explicitly unavailable implementation, listed/reported without setup.
    public static func unsupported(
        _ name: String,
        description: String? = nil,
        reason: String
    ) -> Self {
        Self(
            name: name,
            description: description,
            unsupportedReason: reason,
            body: .unsupported(reason)
        )
    }
}

@usableFromInline
enum BenchmarkBody {
    case synchronous(() throws -> PreparedBenchmark)
    case asynchronous(prepare: nonisolated(nonsending) () async throws -> PreparedAsyncBenchmark)
    case unsupported(String)
}

@usableFromInline
struct PreparedBenchmark {
    @usableFromInline let warmup: (Int) throws -> Void
    @usableFromInline let batch: (Int) throws -> BatchObservation
    @usableFromInline let teardown: () throws -> Void

    @usableFromInline
    init(
        warmup: @escaping (Int) throws -> Void,
        batch: @escaping (Int) throws -> BatchObservation,
        teardown: @escaping () throws -> Void = {}
    ) {
        self.warmup = warmup
        self.batch = batch
        self.teardown = teardown
    }
}

/// An organizational group. This does not request matched rounds or establish
/// comparison eligibility. Names are qualified as `group/case` during execution.
public struct BenchmarkGroup {
    public let name: String
    public let benchmarks: [Benchmark]

    public init(_ name: String, benchmarks: [Benchmark]) {
        self.name = name
        self.benchmarks = benchmarks
    }
}

/// Library execution, independent of arguments, files or exit status.
/// Cases execute sequentially and any setup/operation throw aborts the suite.
/// Cancellation is checked between batches, not on every operation.
public enum BenchmarkRunner {
    /// Direct nonescaping setup/operation path. Setup runs once outside timing;
    /// no fixture or output is existentially erased. Invalid names throw before
    /// setup, and execution failures carry the benchmark and phase.
    @inlinable
    public static func measure<Input, Failure: Error>(
        _ name: String,
        configuration: BenchmarkConfiguration = .standard,
        setup: () throws -> Input,
        teardown: (Input) throws -> Void = { _ in },
        operation: (Input) throws(Failure) -> some Any
    ) throws -> BenchmarkResult {
        guard !name.isEmpty else { throw BenchmarkError.invalidBenchmarkNames }
        let identity = BenchmarkRunIdentity()
        let input: Input
        do {
            try Task.checkCancellation()
            input = try setup()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }

        return try BenchmarkLifecycle.run(
            name,
            body: { try collect(
                name: name,
                configuration: configuration,
                identity: identity,
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation) }
            ) },
            teardown: { try teardown(input) }
        )
    }

    /// Direct concrete-operation path with nonescaping setup. This supports
    /// specialization without storing a benchmark definition or a batch loop.
    @inlinable
    public static func measure<Operation: BenchmarkOperation>(
        _ name: String,
        configuration: BenchmarkConfiguration = .standard,
        setup: () throws -> Operation.Input,
        teardown: (Operation.Input) throws -> Void = { _ in },
        operation: Operation
    ) throws -> BenchmarkResult {
        guard !name.isEmpty else { throw BenchmarkError.invalidBenchmarkNames }
        let identity = BenchmarkRunIdentity()
        let input: Operation.Input
        do {
            try Task.checkCancellation()
            input = try setup()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }

        return try BenchmarkLifecycle.run(
            name,
            body: { try collect(
                name: name,
                configuration: configuration,
                identity: identity,
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation.run) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation.run) }
            ) },
            teardown: { try teardown(input) }
        )
    }

    @usableFromInline
    static func collect(
        name: String,
        configuration: BenchmarkConfiguration,
        identity: BenchmarkRunIdentity = .init(),
        warmup: (Int) throws -> Void,
        batch: (Int) throws -> BatchObservation
    ) throws -> BenchmarkResult {
        try MeasurementEngine.collect(
            name: name,
            identity: identity,
            configuration: configuration,
            warmup: warmup,
            batch: batch
        )
    }

    /// Validates nonblank names before selection; repeated names are permitted.
    /// Array execution returns measured occurrences, skipping unsupported definitions.
    /// Use a suite for unsupported records and comparison evidence. The predicate sees
    /// names without constructing fixtures. Results preserve declaration order;
    /// a thrown error returns no partial suite results.
    /// Selecting an async case throws `requiresAsyncRunner` before any setup.
    public static func run(
        _ benchmarks: [Benchmark],
        configuration: BenchmarkConfiguration = .standard,
        matching: (String) -> Bool = { _ in true }
    ) throws -> [BenchmarkResult] {
        let selected = try selected(benchmarks, matching: matching)
        guard !selected.isEmpty else { return [] }
        return try run(
            BenchmarkSuite(benchmarks: selected),
            configuration: configuration
        ).benchmarks.compactMap(\.result)
    }

    /// Runs an organizational group sequentially, using qualified names for
    /// filtering, results and error context. Group/case names must be nonempty.
    public static func run(
        _ group: BenchmarkGroup,
        configuration: BenchmarkConfiguration = .standard,
        matching: (String) -> Bool = { _ in true }
    ) throws -> [BenchmarkResult] {
        try run(qualified(group), configuration: configuration, matching: matching)
    }

    /// Executes a fixed positive number of operations with setup and observation,
    /// without timing/calibration/statistics. Useful in consumer test suites;
    /// numerical assertions remain the caller's responsibility.
    /// Selected async cases are rejected before setup; use `smokeAsync`.
    public static func smoke(
        _ benchmarks: [Benchmark],
        iterations: Int = 1,
        matching: (String) -> Bool = { _ in true }
    ) throws {
        try validateSmokeIterations(iterations)
        let selected = try selected(benchmarks, matching: matching)
        guard !selected.isEmpty else { return }
        try smoke(BenchmarkSuite(benchmarks: selected), iterations: iterations)
    }

    static func selected(_ benchmarks: [Benchmark], matching: (String) -> Bool) throws -> [Benchmark] {
        let names = benchmarks.map(\.name)
        guard names.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw BenchmarkError.invalidBenchmarkNames
        }
        return benchmarks.filter { matching($0.name) }
    }

    static func qualified(_ group: BenchmarkGroup) throws -> [Benchmark] {
        guard !group.name.isEmpty, group.benchmarks.allSatisfy({ !$0.name.isEmpty }) else {
            throw BenchmarkError.invalidBenchmarkNames
        }

        return group.benchmarks.map {
            Benchmark(
                name: "\(group.name)/\($0.name)",
                description: $0.description,
                unsupportedReason: $0.unsupportedReason,
                body: $0.body
            )
        }
    }
}

extension Benchmark {
    init(
        name: String,
        description: String? = nil,
        unsupportedReason: String? = nil,
        body: BenchmarkBody
    ) {
        self.name = name
        self.description = description
        self.unsupportedReason = unsupportedReason
        self.body = body
    }
}
