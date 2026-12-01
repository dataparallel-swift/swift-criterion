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

/// An asynchronous operation with explicit input, output and error types.
///
/// Invocation inherits the caller's isolation. Input, output and the operation
/// need not be `Sendable`. Executor changes chosen by the operation are measured.
/// Conformance is optional; async closures also work.
public protocol AsyncBenchmarkOperation {
    /// The prepared input reused for each awaited operation.
    associatedtype Input
    /// The returned value observed and released after each await.
    associatedtype Output
    /// The error type thrown by the asynchronous operation.
    ///
    /// A nonthrowing `run` method infers `Never`. The runner preserves this type
    /// while repeating operations, then adds execution context if a batch fails.
    associatedtype Failure: Error

    /// Performs and awaits one complete operation on caller isolation.
    ///
    /// - Parameter input: The input prepared for this run.
    /// - Returns: The completed operation's output, observed and released inside timing.
    /// - Throws: An operation-specific `Failure`; throwing aborts the benchmark run.
    nonisolated(nonsending) func run(_ input: Input) async throws(Failure) -> Output
}

public extension Benchmark {
    /// Creates an asynchronous benchmark with deferred setup.
    ///
    /// Setup, the operation and teardown inherit caller isolation; their values
    /// need not be `Sendable`. Setup and teardown follow the synchronous initializer's
    /// lifecycle contract. Each operation is awaited until it returns. If completion
    /// of underlying work defines the operation, await that work before returning.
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
    init<Input, Failure: Error>(
        _ name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        setup: nonisolated(nonsending) @escaping () async throws -> Input,
        teardown: nonisolated(nonsending) @escaping (Input) async throws -> Void = { _ in },
        operation: nonisolated(nonsending) @escaping (Input) async throws(Failure) -> some Any
    ) {
        self.name = name
        self.description = description
        self.comparisonKey = comparisonKey
        self.workload = workload
        body = .asynchronous {
            let input = try await setup()
            return PreparedAsyncBenchmark(
                warmup: { try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation) },
                teardown: { try await teardown(input) }
            )
        }
    }

    /// Creates an asynchronous benchmark from a concrete operation.
    ///
    /// Uses the same lifecycle, caller isolation and measured boundary as the async
    /// closure initializer. See <doc:AsyncBenchmarks> for examples.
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
    init<Operation: AsyncBenchmarkOperation>(
        _ name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        setup: nonisolated(nonsending) @escaping () async throws -> Operation.Input,
        teardown: nonisolated(nonsending) @escaping (Operation.Input) async throws -> Void = { _ in },
        operation: Operation
    ) {
        self.name = name
        self.description = description
        self.comparisonKey = comparisonKey
        self.workload = workload
        body = .asynchronous {
            let input = try await setup()
            return PreparedAsyncBenchmark(
                warmup: {
                    try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation.run)
                },
                batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation.run) },
                teardown: { try await teardown(input) }
            )
        }
    }

    /// Creates an asynchronous benchmark without prepared input.
    ///
    /// The operation and teardown inherit caller isolation. Output observation and
    /// destruction are measured; teardown runs once outside timing after execution,
    /// including after failure or cancellation.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - description: An optional description of one complete operation.
    ///   - comparisonKey: An optional nonblank key for matching across saved runs.
    ///   - workload: Optional work per operation and compatibility settings.
    ///   - teardown: Releases resources after this selected run.
    ///   - operation: Performs and awaits one complete operation, returning its output.
    @inlinable
    init<Failure: Error>(
        _ name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        teardown: nonisolated(nonsending) @escaping () async throws -> Void = {},
        operation: nonisolated(nonsending) @escaping () async throws(Failure) -> some Any
    ) {
        self.init(
            name,
            description: description,
            comparisonKey: comparisonKey,
            workload: workload,
            setup: { () },
            teardown: { _ in try await teardown() },
            operation: { (_: Void) async throws(Failure) in try await operation() }
        )
    }
}

@usableFromInline
struct PreparedAsyncBenchmark {
    @usableFromInline let warmup: nonisolated(nonsending) (Int) async throws -> Void
    @usableFromInline let batch: nonisolated(nonsending) (Int) async throws -> BatchObservation
    @usableFromInline let teardown: nonisolated(nonsending) () async throws -> Void

    @usableFromInline
    init(
        warmup: nonisolated(nonsending) @escaping (Int) async throws -> Void,
        batch: nonisolated(nonsending) @escaping (Int) async throws -> BatchObservation,
        teardown: nonisolated(nonsending) @escaping () async throws -> Void = {}
    ) {
        self.warmup = warmup
        self.batch = batch
        self.teardown = teardown
    }
}

public extension BenchmarkRunner {
    /// Measures a single asynchronous closure.
    ///
    /// Setup and teardown are outside timing. The input is reused during warmup,
    /// calibration and measurement. After successful setup, teardown runs exactly
    /// once, including after failure or cancellation. Setup and operation callbacks
    /// do not escape this call.
    ///
    /// Setup, operations and teardown inherit the supplied isolation context;
    /// inputs and outputs need not be `Sendable`. Suspension and resumption
    /// contribute to elapsed time.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    ///   - setup: Creates input once for this call, outside timing.
    ///   - teardown: Releases resources associated with the prepared input.
    ///     Nil performs no additional cleanup.
    ///   - operation: Performs one complete operation and returns its output.
    ///     Output observation and destruction are included in measurement.
    /// - Returns: The completed run, including raw samples and statistical analysis.
    /// - Throws: ``BenchmarkError`` for an invalid name;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    @inlinable
    static func measureAsync<Input, Failure: Error>(
        _ name: String,
        configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        setup: nonisolated(nonsending) () async throws -> Input,
        teardown: (nonisolated(nonsending) (Input) async throws -> Void)? = nil,
        operation: nonisolated(nonsending) (Input) async throws(Failure) -> some Any
    ) async throws -> BenchmarkResult {
        try validateBenchmarkName(name)
        let identity = BenchmarkRunIdentity()
        let input: Input
        do {
            try Task.checkCancellation()
            input = try await setup()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }

        return try await BenchmarkLifecycle.runAsync(
            name,
            isolation: isolation,
            body: { try await collectAsync(
                name: name,
                identity: identity,
                configuration: configuration,
                isolation: isolation,
                warmup: { try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation) }
            ) },
            teardown: { try await teardown?(input) }
        )
    }

    /// Measures a single asynchronous concrete operation.
    ///
    /// Setup and teardown are outside timing. The input is reused during warmup,
    /// calibration and measurement. After successful setup, teardown runs exactly
    /// once, including after failure or cancellation. Setup and operation callbacks
    /// do not escape this call.
    ///
    /// Setup, operations and teardown inherit the supplied isolation context;
    /// inputs and outputs need not be `Sendable`. Suspension and resumption
    /// contribute to elapsed time.
    ///
    /// - Parameters:
    ///   - name: A display name containing non-whitespace text.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    ///   - setup: Creates input once for this call, outside timing.
    ///   - teardown: Releases resources associated with the prepared input.
    ///     Nil performs no additional cleanup.
    ///   - operation: Performs one complete operation and returns its output.
    ///     Output observation and destruction are included in measurement.
    /// - Returns: The completed run, including raw samples and statistical analysis.
    /// - Throws: ``BenchmarkError`` for an invalid name;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    @inlinable
    static func measureAsync<Operation: AsyncBenchmarkOperation>(
        _ name: String,
        configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        setup: nonisolated(nonsending) () async throws -> Operation.Input,
        teardown: (nonisolated(nonsending) (Operation.Input) async throws -> Void)? = nil,
        operation: Operation
    ) async throws -> BenchmarkResult {
        try validateBenchmarkName(name)
        let identity = BenchmarkRunIdentity()
        let input: Operation.Input
        do {
            try Task.checkCancellation()
            input = try await setup()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }

        return try await BenchmarkLifecycle.runAsync(
            name,
            isolation: isolation,
            body: { try await collectAsync(
                name: name,
                identity: identity,
                configuration: configuration,
                isolation: isolation,
                warmup: {
                    try await AsyncOperationLoop.repeatOperations(input, iterations: $0, operation: operation.run)
                },
                batch: { try await AsyncOperationLoop.timed(input, iterations: $0, operation: operation.run) }
            ) },
            teardown: { try await teardown?(input) }
        )
    }

    /// Measures selected benchmarks.
    ///
    /// Results retain declaration order and omit unsupported definitions. Use a
    /// suite to retain unsupported records and matched comparison evidence. An empty
    /// selection returns an empty array.
    ///
    /// Execution inherits caller isolation, including for values that are not
    /// `Sendable`. Synchronous members retain synchronous execution. Cancellation
    /// is checked between batches; awaited operations must cooperate for prompt
    /// cancellation.
    ///
    /// - Parameters:
    ///   - benchmarks: The definitions to select and execute.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    ///   - matching: Selects names before setup, without constructing input.
    ///     Nil selects every name.
    /// - Returns: Completed measured results in declaration order.
    /// - Throws: ``BenchmarkError`` for invalid definitions;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
    static func runAsync(
        _ benchmarks: [Benchmark],
        configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        matching: ((String) -> Bool)? = nil
    ) async throws -> [BenchmarkResult] {
        let selected = try selected(benchmarks, matching: matching ?? { _ in true })
        guard !selected.isEmpty else { return [] }
        return try await runAsync(
            BenchmarkSuite(benchmarks: selected),
            configuration: configuration,
            isolation: isolation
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
    /// Execution inherits caller isolation, including for values that are not
    /// `Sendable`. Synchronous members retain synchronous execution. Cancellation
    /// is checked between batches; awaited operations must cooperate for prompt
    /// cancellation.
    ///
    /// - Parameters:
    ///   - group: The definitions to select and execute.
    ///   - configuration: Calibration, sampling and analysis settings.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    ///   - matching: Selects names before setup, without constructing input.
    ///     Nil selects every name.
    /// - Returns: Completed measured results in declaration order.
    /// - Throws: ``BenchmarkError`` for invalid definitions;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
    static func runAsync(
        _ group: BenchmarkGroup,
        configuration: BenchmarkConfiguration = .standard,
        isolation: isolated (any Actor)? = #isolation,
        matching: ((String) -> Bool)? = nil
    ) async throws -> [BenchmarkResult] {
        try await runAsync(
            qualified(group),
            configuration: configuration,
            isolation: isolation,
            matching: matching ?? { _ in true }
        )
    }

    /// Runs a fixed number of operations for each selected benchmark.
    ///
    /// This checks execution without timing, calibration or statistical analysis.
    /// Unsupported definitions are skipped. Keep correctness assertions in your tests.
    ///
    /// Execution inherits caller isolation, including for values that are not
    /// `Sendable`. Synchronous members retain synchronous execution. Cancellation
    /// is checked between batches; awaited operations must cooperate for prompt
    /// cancellation.
    ///
    /// - Parameters:
    ///   - benchmarks: The definitions to select and execute.
    ///   - iterations: Operations per selected benchmark, in `1...(2^53 - 1)`.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    ///   - matching: Selects names before setup, without constructing input.
    ///     Nil selects every name.
    /// - Throws: ``BenchmarkError`` for invalid definitions;
    ///   ``BenchmarkExecutionError`` for execution failure or cancellation; or
    ///   ``BenchmarkCleanupError`` for combined execution and cleanup failures.
    ///   Failure aborts the run after cleanup.
    static func smokeAsync(
        _ benchmarks: [Benchmark],
        iterations: Int = 1,
        isolation: isolated (any Actor)? = #isolation,
        matching: ((String) -> Bool)? = nil
    ) async throws {
        try validateSmokeIterations(iterations)
        let selected = try selected(benchmarks, matching: matching ?? { _ in true })
        guard !selected.isEmpty else { return }
        try await smokeAsync(
            BenchmarkSuite(benchmarks: selected),
            iterations: iterations,
            isolation: isolation
        )
    }
}

extension BenchmarkRunner {
    @usableFromInline
    static func collectAsync(
        name: String,
        identity: BenchmarkRunIdentity = .init(),
        configuration: BenchmarkConfiguration,
        isolation: isolated (any Actor)? = #isolation,
        warmup: nonisolated(nonsending) (Int) async throws -> Void,
        batch: nonisolated(nonsending) (Int) async throws -> BatchObservation
    ) async throws -> BenchmarkResult {
        try await MeasurementEngine.collectAsync(
            name: name,
            identity: identity,
            configuration: configuration,
            isolation: isolation,
            warmup: warmup,
            batch: batch
        )
    }
}
