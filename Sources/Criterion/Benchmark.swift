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

/// A synchronous or async case with deferred immutable-input setup. Declaring, listing
/// and filtering cases does not run setup. Each execution calls setup once and
/// reuses that input for warmup, calibration and all samples. Reference semantics
/// remain the caller's responsibility; this API does not reset mutable state.
public struct Benchmark {
    public let name: String
    @usableFromInline let body: BenchmarkBody

    /// Identifies the operation's measured boundary, independent of which
    /// runner executes the suite.
    public var execution: BenchmarkExecution {
        switch body {
        case .synchronous: .synchronous
        case .asynchronous: .asynchronous
        }
    }

    /// Stores a typed operation closure. Registration may retain an indirect
    /// operation call per repetition. Observation and output release are timed;
    /// pure work based on unrelated immutable captures may still be optimized.
    /// The closure's thrown type is preserved through repetition, then widened
    /// at the host batch boundary if execution fails.
    @inlinable
    public init<Input, Failure: Error>(_ name: String, setup: @escaping () throws -> Input,
                                       operation: @escaping (Input) throws(Failure) -> some Any)
    {
        self.name = name
        body = .synchronous {
            let input = try setup()
            return PreparedBenchmark(
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation) }
            )
        }
    }

    /// The concrete-operation route avoids requiring a user-written batch loop
    /// for small kernels. Specialization is compiler-dependent and should be
    /// checked for representative consumer workloads after toolchain changes.
    @inlinable
    public init<Operation: BenchmarkOperation>(_ name: String, setup: @escaping () throws -> Operation.Input,
                                               operation: Operation)
    {
        self.name = name
        body = .synchronous {
            let input = try setup()
            return PreparedBenchmark(
                warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation.run) },
                batch: { try OperationLoop.timed(input, iterations: $0, operation: operation.run) }
            )
        }
    }
}

@usableFromInline
enum BenchmarkBody {
    case synchronous(() throws -> PreparedBenchmark)
    case asynchronous(prepare: nonisolated(nonsending) () async throws -> PreparedAsyncBenchmark)
}

@usableFromInline
struct PreparedBenchmark {
    @usableFromInline let warmup: (Int) throws -> Void
    @usableFromInline let batch: (Int) throws -> BatchObservation
    @usableFromInline init(warmup: @escaping (Int) throws -> Void,
                           batch: @escaping (Int) throws -> BatchObservation)
    {
        self.warmup = warmup
        self.batch = batch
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
        _ name: String, configuration: BenchmarkConfiguration = .standard,
        setup: () throws -> Input, operation: (Input) throws(Failure) -> some Any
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
        return try collect(name: name, configuration: configuration, identity: identity,
                           warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation) },
                           batch: { try OperationLoop.timed(input, iterations: $0, operation: operation) })
    }

    /// Direct concrete-operation path with nonescaping setup. This supports
    /// specialization without storing a benchmark definition or a batch loop.
    @inlinable
    public static func measure<Operation: BenchmarkOperation>(
        _ name: String, configuration: BenchmarkConfiguration = .standard,
        setup: () throws -> Operation.Input, operation: Operation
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
        return try collect(name: name, configuration: configuration, identity: identity,
                           warmup: { try OperationLoop.repeatOperations(input, iterations: $0, operation: operation.run) },
                           batch: { try OperationLoop.timed(input, iterations: $0, operation: operation.run) })
    }

    @usableFromInline
    static func collect(name: String, configuration: BenchmarkConfiguration, identity: BenchmarkRunIdentity = .init(),
                        warmup: (Int) throws -> Void,
                        batch: (Int) throws -> BatchObservation) throws -> BenchmarkResult
    {
        try MeasurementEngine.collect(name: name, configuration: configuration, identity: identity, warmup: warmup, batch: batch)
    }

    /// Validates nonempty, unique names before selection. The predicate sees
    /// names without constructing fixtures. Results preserve declaration order;
    /// a thrown error returns no partial suite results.
    /// Selecting an async case throws `requiresAsyncRunner` before any setup.
    public static func run(_ benchmarks: [Benchmark], configuration: BenchmarkConfiguration = .standard,
                           matching: (String) -> Bool = { _ in true }) throws -> [BenchmarkResult]
    {
        let identity = BenchmarkRunIdentity()
        return try synchronousCases(benchmarks, matching: matching).map { name, prepare in
            let prepared = try MeasurementEngine.perform(name, .setup, prepare)
            return try collect(name: name, configuration: configuration, identity: identity,
                               warmup: prepared.warmup, batch: prepared.batch)
        }
    }

    /// Runs an organizational group sequentially, using qualified names for
    /// filtering, results and error context. Group/case names must be nonempty.
    public static func run(_ group: BenchmarkGroup, configuration: BenchmarkConfiguration = .standard,
                           matching: (String) -> Bool = { _ in true }) throws -> [BenchmarkResult]
    {
        try run(qualified(group), configuration: configuration, matching: matching)
    }

    /// Executes a fixed positive number of operations with setup and observation,
    /// without timing/calibration/statistics. Useful in consumer test suites;
    /// numerical assertions remain the caller's responsibility.
    /// Selected async cases are rejected before setup; use ``smokeAsync(_:iterations:isolation:matching:)``.
    public static func smoke(_ benchmarks: [Benchmark], iterations: Int = 1,
                             matching: (String) -> Bool = { _ in true }) throws
    {
        guard (1 ... maximumExactIterations).contains(iterations) else {
            throw BenchmarkError.invalidConfiguration("smoke iterations must be in 1...2^53")
        }
        for (name, prepare) in try synchronousCases(benchmarks, matching: matching) {
            let prepared = try MeasurementEngine.perform(name, .setup, prepare)
            try MeasurementEngine.perform(name, .smoke) { try prepared.warmup(iterations) }
        }
    }

    static func selected(_ benchmarks: [Benchmark], matching: (String) -> Bool) throws -> [Benchmark] {
        let names = benchmarks.map(\.name)
        guard names.allSatisfy({ !$0.isEmpty }), Set(names).count == names.count else {
            throw BenchmarkError.invalidBenchmarkNames
        }
        return benchmarks.filter { matching($0.name) }
    }

    static func synchronousCases(_ benchmarks: [Benchmark], matching: (String) -> Bool)
        throws -> [(String, () throws -> PreparedBenchmark)]
    {
        try selected(benchmarks, matching: matching).map { benchmark in
            guard case let .synchronous(prepare) = benchmark.body else {
                throw BenchmarkError.requiresAsyncRunner(benchmark.name)
            }
            return (benchmark.name, prepare)
        }
    }

    static func qualified(_ group: BenchmarkGroup) throws -> [Benchmark] {
        guard !group.name.isEmpty, group.benchmarks.allSatisfy({ !$0.name.isEmpty }) else {
            throw BenchmarkError.invalidBenchmarkNames
        }
        return group.benchmarks.map { Benchmark(name: "\(group.name)/\($0.name)", body: $0.body) }
    }
}

private extension Benchmark {
    init(name: String, body: BenchmarkBody) {
        self.name = name
        self.body = body
    }
}
