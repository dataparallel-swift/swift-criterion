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

/// An operation with explicit input, output and error types.
///
/// Implement `run` to perform one complete unit of work. The harness chooses
/// how many times to repeat it. You can also define a benchmark with a closure.
/// See <doc:GettingStarted> for when to use a concrete operation.
public protocol BenchmarkOperation {
    /// The prepared input reused for each operation.
    associatedtype Input
    /// The returned value observed and released by the harness.
    associatedtype Output
    /// The error type thrown by the operation.
    ///
    /// A nonthrowing `run` method infers `Never`. The runner preserves this type
    /// while repeating operations, then adds execution context if a batch fails.
    associatedtype Failure: Error
    /// Performs one complete operation.
    ///
    /// - Parameter input: The input prepared for this run.
    /// - Returns: The operation's result, observed and released inside timing.
    /// - Throws: The operation’s `Failure`. The runner stops collection.
    func run(_ input: Input) throws(Failure) -> Output
}

/// A benchmark definition with deferred setup and an operation to measure.
///
/// The runner prepares input once per measured occurrence in each worker. The
/// operation receives the same input during warmup, calibration and measurement.
/// Including a definition more than once gives each occurrence its own setup and
/// teardown. Listing definitions leaves setup deferred.
///
/// Definitions can capture state that is not `Sendable`. Create shared definitions
/// through a factory function in the context that will run them.
/// See <doc:DefinitionsAndLifecycle> for definition sharing and result identity.
public struct Benchmark {
    /// The display name used for selection and reporting.
    public let name: String
    /// Optional description of one complete invocation, including any internal loop.
    public let description: String?
    /// Stable saved-run identity, independent of the display name and group.
    public let comparisonKey: String?
    /// Declared work per operation and settings for saved-run compatibility.
    public let workload: BenchmarkWorkload?

    /// The reason this benchmark cannot run, or nil if it has an operation.
    public var unsupportedReason: String? {
        switch body {
        case let .unsupported(reason): reason
        case .synchronous, .asynchronous: nil
        }
    }

    @usableFromInline
    let body: BenchmarkBody

    /// Whether the operation is synchronous or asynchronous. Nil for an unsupported benchmark.
    public var execution: BenchmarkExecution? {
        switch body {
        case .synchronous: .synchronous
        case .asynchronous: .asynchronous
        case .unsupported: nil
        }
    }

    /// Creates a synchronous benchmark from a closure.
    ///
    /// Setup and teardown are excluded from timing. After successful setup,
    /// teardown runs exactly once on success, failure or cancellation. It is not
    /// called if setup throws. Comparison inputs remain alive until their rounds
    /// finish. Independent inputs are cleaned up before the next benchmark starts.
    ///
    /// A teardown failure aborts the suite. ``BenchmarkCleanupError`` retains
    /// simultaneous execution and cleanup failures. Mutations of referenced input
    /// state persist between operations.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - description: An optional description of one complete operation.
    ///   - comparisonKey: An optional nonblank key for matching across saved runs.
    ///   - workload: Optional work per operation and compatibility settings.
    ///   - setup: Creates input once for this selected run, outside timing.
    ///   - teardown: Releases resources associated with the prepared input.
    ///   - operation: Performs one complete operation and returns its output.
    ///     Output observation and destruction are included in measurement.
    @inlinable
    public init<Input, Failure: Error>(
        _ name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        setup: @escaping () throws -> Input,
        teardown: @escaping (Input) throws -> Void = { _ in },
        operation: @escaping (Input) throws(Failure) -> some Any
    ) {
        self.name = name
        self.description = description
        self.comparisonKey = comparisonKey
        self.workload = workload
        self.body = .synchronous {
            let input = try setup()
            return PreparedBenchmark(
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation) },
                teardown: { try teardown(input) }
            )
        }
    }

    /// Creates a synchronous benchmark from a concrete operation.
    ///
    /// Uses the same setup, teardown and output-observation contract as the closure
    /// initializer. See <doc:GettingStarted> for a concrete-operation example.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - description: An optional description of one complete operation.
    ///   - comparisonKey: An optional nonblank key for matching across saved runs.
    ///   - workload: Optional work per operation and compatibility settings.
    ///   - setup: Creates input once for this selected run, outside timing.
    ///   - teardown: Releases resources associated with the prepared input.
    ///   - operation: Performs one complete operation and returns its output.
    ///     Output observation and destruction are included in measurement.
    @inlinable
    public init<Operation: BenchmarkOperation>(
        _ name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        setup: @escaping () throws -> Operation.Input,
        teardown: @escaping (Operation.Input) throws -> Void = { _ in },
        operation: Operation
    ) {
        self.name = name
        self.description = description
        self.comparisonKey = comparisonKey
        self.workload = workload
        body = .synchronous {
            let input = try setup()
            return PreparedBenchmark(
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation.run) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation.run) },
                teardown: { try teardown(input) }
            )
        }
    }

    /// Creates a synchronous benchmark without prepared input.
    ///
    /// Output observation and destruction are measured. Optional teardown runs
    /// once after execution, outside timing, including after failure or cancellation.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - description: An optional description of one complete operation.
    ///   - comparisonKey: An optional nonblank key for matching across saved runs.
    ///   - workload: Optional work per operation and compatibility settings.
    ///   - teardown: Releases resources after this selected run.
    ///   - operation: Performs one complete operation and returns its output.
    @inlinable
    public init<Failure: Error>(
        _ name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        teardown: @escaping () throws -> Void = {},
        operation: @escaping () throws(Failure) -> some Any
    ) {
        self.init(
            name,
            description: description,
            comparisonKey: comparisonKey,
            workload: workload,
            setup: { () },
            teardown: { _ in try teardown() },
            operation: { (_: Void) throws(Failure) in try operation() }
        )
    }

    /// Declares a benchmark whose implementation is unavailable.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - description: An optional description of the intended operation.
    ///   - comparisonKey: An optional nonblank key for matching across saved runs.
    ///   - workload: Optional work per operation and compatibility settings.
    ///   - reason: A nonblank explanation included in listings and suite results.
    /// - Returns: A definition with no executable operation or setup.
    public static func unsupported(
        _ name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        reason: String
    ) -> Self {
        Self(
            name: name,
            description: description,
            comparisonKey: comparisonKey,
            workload: workload,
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

/// A group that prefixes benchmark names with a shared label.
///
/// Names become `group/benchmark` for selection and reporting. Grouping alone
/// does not request matched comparison rounds; use ``BenchmarkComparison``.
public struct BenchmarkGroup {
    /// The display name used for selection and reporting.
    public let name: String
    /// The definitions whose names receive the group prefix.
    public let benchmarks: [Benchmark]

    /// Creates a group whose name prefixes each member's name.
    ///
    /// - Parameters:
    ///   - name: A group label containing non-whitespace text.
    ///   - benchmarks: The definitions to organize; setup remains deferred.
    public init(_ name: String, benchmarks: [Benchmark]) {
        self.name = name
        self.benchmarks = benchmarks
    }
}

/// Runs benchmarks and returns results to the caller.
///
/// Benchmarks run sequentially. Failure aborts the run after cleanup; no partial
/// result array or suite result is returned. Cancellation is checked between
/// batches, so long-running operations must cooperate for a prompt response.
/// The runner does not read process arguments, write files or exit the process.
public enum BenchmarkRunner {
    /// Measures a single synchronous closure.
    ///
    /// Setup and teardown are outside timing. The input is reused during warmup,
    /// calibration and measurement. After successful setup, teardown runs exactly
    /// once, including after failure or cancellation. Setup and operation callbacks
    /// do not escape this call.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - setup: Creates input once for this call, outside timing.
    ///   - teardown: Releases resources associated with the prepared input.
    ///   - operation: Performs one complete operation and returns its output.
    ///     Output observation and destruction are included in measurement.
    /// - Returns: The completed run, including raw samples and statistical analysis.
    /// - Throws: ``BenchmarkError`` for an invalid name;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    @inlinable
    public static func measure<Input, Failure: Error>(
        _ name: String,
        configuration: BenchmarkConfiguration = .standard,
        setup: () throws -> Input,
        teardown: (Input) throws -> Void = { _ in },
        operation: (Input) throws(Failure) -> some Any
    ) throws -> BenchmarkResult {
        try validateBenchmarkName(name)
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

    /// Measures a single synchronous concrete operation.
    ///
    /// Setup and teardown are outside timing. The input is reused during warmup,
    /// calibration and measurement. After successful setup, teardown runs exactly
    /// once, including after failure or cancellation. Setup and operation callbacks
    /// do not escape this call.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - setup: Creates input once for this call, outside timing.
    ///   - teardown: Releases resources associated with the prepared input.
    ///   - operation: Performs one complete operation and returns its output.
    ///     Output observation and destruction are included in measurement.
    /// - Returns: The completed run, including raw samples and statistical analysis.
    /// - Throws: ``BenchmarkError`` for an invalid name;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    @inlinable
    public static func measure<Operation: BenchmarkOperation>(
        _ name: String,
        configuration: BenchmarkConfiguration = .standard,
        setup: () throws -> Operation.Input,
        teardown: (Operation.Input) throws -> Void = { _ in },
        operation: Operation
    ) throws -> BenchmarkResult {
        try validateBenchmarkName(name)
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

    /// Measures selected benchmarks.
    ///
    /// Results retain declaration order and omit unsupported definitions. Use a
    /// suite to retain unsupported records and matched comparison evidence. An empty
    /// selection returns an empty array.
    ///
    /// Selected asynchronous operations are rejected before any setup runs.
    ///
    /// - Parameters:
    ///   - benchmarks: The definitions to select and execute.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - matching: Selects names before setup, without constructing input.
    /// - Returns: Completed measured results in declaration order.
    /// - Throws: ``BenchmarkError`` for invalid definitions;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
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

    /// Measures selected benchmarks.
    ///
    /// Results retain declaration order and omit unsupported definitions. Use a
    /// suite to retain unsupported records and matched comparison evidence. An empty
    /// selection returns an empty array.
    ///
    /// Selection and reporting use names prefixed with the group name. Grouping
    /// does not request matched rounds.
    ///
    /// Selected asynchronous operations are rejected before any setup runs.
    ///
    /// - Parameters:
    ///   - group: The definitions to select and execute.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - matching: Selects names before setup, without constructing input.
    /// - Returns: Completed measured results in declaration order.
    /// - Throws: ``BenchmarkError`` for invalid definitions;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
    public static func run(
        _ group: BenchmarkGroup,
        configuration: BenchmarkConfiguration = .standard,
        matching: (String) -> Bool = { _ in true }
    ) throws -> [BenchmarkResult] {
        try run(qualified(group), configuration: configuration, matching: matching)
    }

    /// Runs a fixed number of operations for each selected benchmark.
    ///
    /// This checks execution without timing, calibration or statistical analysis.
    /// Unsupported definitions are skipped. Keep correctness assertions in your tests.
    ///
    /// Selected asynchronous operations are rejected before any setup runs.
    ///
    /// - Parameters:
    ///   - benchmarks: The definitions to select and execute.
    ///   - iterations: Operations per selected benchmark, in `1...(2^53 - 1)`.
    ///   - matching: Selects names before setup, without constructing input.
    /// - Throws: ``BenchmarkError`` for invalid definitions;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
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
        for benchmark in benchmarks {
            try validateBenchmarkDefinition(benchmark)
        }
        return benchmarks.filter { matching($0.name) }
    }

    static func qualified(_ group: BenchmarkGroup) throws -> [Benchmark] {
        try validateBenchmarkName(group.name, field: "group name")
        for benchmark in group.benchmarks {
            try validateBenchmarkDefinition(benchmark)
        }

        return group.benchmarks.map { $0.qualified(group.name) }
    }
}

extension Benchmark {
    init(
        name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        body: BenchmarkBody
    ) {
        self.name = name
        self.description = description
        self.comparisonKey = comparisonKey
        self.workload = workload
        self.body = body
    }
}
