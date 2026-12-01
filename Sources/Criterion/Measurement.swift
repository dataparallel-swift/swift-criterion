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

import CCriterionSupport
import Dispatch
import Foundation

/// The stage in which execution failed. Setup and analysis are outside timing.
public enum BenchmarkPhase: String, Sendable {
    /// Preparing the input, outside timing.
    case setup
    /// Untimed repetitions before calibration.
    case warmup
    /// Timed batches used to choose a base operation count.
    case calibration
    /// Timed batches used for statistical analysis.
    case measurement
    /// Statistical analysis, outside timing.
    case analysis
    /// Fixed-count execution without timing.
    case smoke
    /// Releasing prepared resources, outside timing.
    case teardown
}

/// An execution failure with its benchmark name, stage and original error.
///
/// The original error, including cooperative cancellation, remains available through
/// ``underlying``. The runner adds this context after leaving the operation loop.
public struct BenchmarkExecutionError: Error, CustomStringConvertible {
    /// The display name of the benchmark that failed.
    public let benchmark: String
    /// The execution stage that failed.
    public let phase: BenchmarkPhase
    /// The original error, including cooperative cancellation errors.
    public let underlying: any Error

    /// A readable description of the benchmark, phase and original error.
    public var description: String {
        "\(benchmark) failed during \(phase.rawValue): \(underlying)"
    }

    /// Adds benchmark and stage context to an execution error.
    ///
    /// - Parameters:
    ///   - benchmark: The display name associated with the failed operation.
    ///   - phase: The stage in which execution failed.
    ///   - underlying: The original error, retained without string conversion.
    public init(benchmark: String, phase: BenchmarkPhase, underlying: any Error) {
        self.benchmark = benchmark
        self.phase = phase
        self.underlying = underlying
    }
}

/// The condition that stopped calibration.
public enum CalibrationTermination: String, Sendable, Equatable, Codable {
    /// The measured base batch reached or exceeded the calibration threshold.
    case targetReached
    /// The base count reached the configured iteration limit.
    case iterationLimit
    /// The configured calibration batch budget was exhausted.
    case batchLimit
}

/// Whether timing covers synchronous work or awaited asynchronous completion.
///
/// Async elapsed time includes suspension and resumption. Neither mode implies
/// a particular executor.
public enum BenchmarkExecution: String, Sendable, Codable, Equatable {
    /// Elapsed time for complete synchronous operations.
    case synchronous
    /// Elapsed time through each awaited operation's return, including suspension.
    case asynchronous
}

/// The OS thread observed at entry to a benchmark's first statistical batch.
public enum BenchmarkThreadRole: String, Sendable, Codable, Equatable {
    /// Entry was on the process's main OS thread.
    case main
    /// Entry was on another OS thread.
    case secondary
}

/// OS thread evidence read once before a first statistical batch, outside timing.
struct FirstBatchObservation {
    let thread: BenchmarkThreadRole
    let processThreadCount: Int?

    static func current() -> Self {
        let count = criterion_process_thread_count()
        return .init(thread: Thread.isMainThread ? .main : .secondary, processThreadCount: count > 0 ? count : nil)
    }
}

/// Ordered calibration evidence, excluded from the statistical sample set.
public struct CalibrationRecord: Sendable, Equatable, Codable {
    /// The stopping threshold for a base calibration batch.
    public let targetNanoseconds: UInt64
    /// Timed calibration batches in execution order.
    public let observations: [BatchObservation]
    /// The last measured count; no unmeasured extrapolation becomes the base.
    public let baseIterations: Int
    /// The reason calibration stopped.
    public let termination: CalibrationTermination
}

/// A completed calibrated benchmark run.
///
/// Configuration includes warmup counts and seeds;
/// multipliers and samples are in actual execution order. Persistence and
/// comparison provenance are supplied by the result-document layer.
public struct BenchmarkResult: Sendable, Equatable, Codable {
    /// Unique execution occurrence, independent of display name or definition reuse.
    public let id: UUID
    /// The display name of the measured benchmark.
    public let name: String
    /// An optional description of one complete operation.
    public let description: String?
    /// The saved-run comparison key supplied by the definition.
    public let comparisonKey: String?
    /// The work per operation and compatibility settings supplied by the definition.
    public let workload: BenchmarkWorkload?
    /// The run and process identity of the collector that produced the samples.
    public let identity: BenchmarkRunIdentity
    /// Whether the measured operation was synchronous or asynchronous.
    public let execution: BenchmarkExecution
    /// The observed OS thread role before the first statistical batch. An async
    /// operation can resume on another thread.
    public let firstBatchThread: BenchmarkThreadRole
    /// The process's OS thread count at the same observation, where the platform
    /// reports it. Allocator behavior can depend on whether other threads exist.
    public let firstBatchProcessThreadCount: Int?
    /// The effective collection and analysis settings.
    public let configuration: BenchmarkConfiguration
    /// The observations and base count chosen during calibration.
    public let calibration: CalibrationRecord
    /// The count multiplier for each sample, in execution order.
    public let batchMultipliers: [Int]
    /// The measured batches in execution order.
    public let samples: [BatchObservation]
    /// The analysis derived from the raw measured batches.
    public let statistics: TimingStatistics

    /// The regression timing estimate and its bootstrap interval, including
    /// explicit reasons when either is unavailable.
    public var estimate: BenchmarkEstimate {
        BenchmarkEstimate(regression: statistics.regression, interval: statistics.slopeBootstrap)
    }
}

/// A read-only view of a result's timing estimate. Obtain this through
/// ``BenchmarkResult/estimate``; detailed fit diagnostics remain in
/// ``BenchmarkResult/statistics``. This view is derived and is not persisted.
public struct BenchmarkEstimate: Sendable, Equatable {
    private let regression: RegressionAnalysis

    /// The positive OLS slope in nanoseconds per complete operation, or nil
    /// when regression cannot supply a timing estimate.
    public var nanosecondsPerOperation: Double? {
        switch regression {
        case let .available(fit): fit.slopeNanoseconds
        case .unavailable: nil
        }
    }

    /// Why the point estimate is unavailable; nil when it is available.
    public var unavailableReason: RegressionFailure? {
        switch regression {
        case .available: nil
        case let .unavailable(reason, _): reason
        }
    }

    /// The 95% pairs-bootstrap interval in nanoseconds per operation, or its
    /// failure reason and diagnostics. Interval failure does not remove an
    /// available point estimate; resampled bounds may be nonpositive.
    public let interval: SlopeBootstrap

    init(regression: RegressionAnalysis, interval: SlopeBootstrap) {
        self.regression = regression
        self.interval = interval
    }
}

/// Shared synchronous kernel boundaries. These are internal serialized helpers,
/// so a direct client call can specialize the operation loop across the module.
@usableFromInline
enum OperationLoop {
    @inlinable
    @inline(__always)
    static func repeatOperations<Input, Failure: Error>(
        _ input: Input,
        iterations: Int,
        operation: (Input) throws(Failure) -> some Any
    ) throws(Failure) {
        try withUnsafePointer(to: input) { (storage: UnsafePointer<Input>) throws(Failure) in
            for _ in 0 ..< iterations {
                // C returns the identical pointer at runtime. Binding, alignment
                // and lifetime come from storage; no pointer escapes this borrow.
                let pointer = criterion_opaque_input(storage).assumingMemoryBound(to: Input.self)
                let output = try operation(pointer.pointee)
                withUnsafePointer(to: output) { criterion_observe($0) }
                // Release this output in repetition, including the last one.
            }
        }
    }

    @inlinable
    @inline(__always)
    static func timed<Input, Failure: Error>(
        _ input: Input,
        iterations: Int,
        operation: (Input) throws(Failure) -> some Any
    ) throws -> BatchObservation {
        let start = DispatchTime.now().uptimeNanoseconds
        try repeatOperations(input, iterations: iterations, operation: operation)
        let end = DispatchTime.now().uptimeNanoseconds
        guard end >= start else { throw BenchmarkError.clockWentBackwards }
        return try BatchObservation(iterations: iterations, elapsedNanoseconds: end - start)
    }
}

/// The engine dispatches once per batch. Tests supply deterministic batch
/// durations here, exercising calibration/scheduling without clock thresholds.
enum MeasurementEngine {
    static func collect(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        identity: BenchmarkRunIdentity = .init(),
        configuration: BenchmarkConfiguration,
        warmup: (Int) throws -> Void,
        batch: (Int) throws -> BatchObservation
    ) throws -> BenchmarkResult {
        let calibration = try prepare(name, configuration: configuration, warmup: warmup, batch: batch)
        var collection = try MeasurementCollection(configuration: configuration, calibration: calibration)
        let firstBatch = FirstBatchObservation.current()
        for iterations in collection.iterations {
            let sample = try perform(name, .measurement) { try batch(iterations) }
            collection.samples.append(sample)
        }

        return try collection.finish(
            id: id,
            name: name,
            description: description,
            comparisonKey: comparisonKey,
            workload: workload,
            identity: identity,
            execution: .synchronous,
            firstBatch: firstBatch
        )
    }

    static func prepare(
        _ name: String,
        configuration: BenchmarkConfiguration,
        warmup: (Int) throws -> Void,
        batch: (Int) throws -> BatchObservation
    ) throws -> CalibrationRecord {
        if configuration.warmupIterations > 0 {
            try perform(name, .warmup) { try warmup(configuration.warmupIterations) }
        }
        return try perform(name, .calibration) {
            try calibrate(configuration: configuration, batch: batch)
        }
    }

    static func calibrate(
        configuration: BenchmarkConfiguration,
        batch: (Int) throws -> BatchObservation
    ) throws -> CalibrationRecord {
        var state = CalibrationState(configuration)
        while true {
            try Task.checkCancellation()
            if let record = try state.record(batch(state.iterations)) {
                return record
            }
        }
    }

    static func iterationCount(
        base: Int,
        multiplier: Int,
        configuration: BenchmarkConfiguration
    ) throws -> Int {
        let (iterations, overflow) = base.multipliedReportingOverflow(by: multiplier)
        guard !overflow, iterations > 0, iterations <= configuration.maximumIterationsPerBatch else {
            throw BenchmarkError.invalidObservation(
                "batch iteration count for base \(base) and multiplier \(multiplier) "
                    + "must be in 1...\(configuration.maximumIterationsPerBatch)"
            )
        }
        return iterations
    }

    static func finish(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        identity: BenchmarkRunIdentity,
        execution: BenchmarkExecution,
        firstBatch: FirstBatchObservation,
        configuration: BenchmarkConfiguration,
        calibration: CalibrationRecord,
        multipliers: [Int],
        samples: [BatchObservation]
    ) throws -> BenchmarkResult {
        let statistics = try perform(name, .analysis) {
            try BenchmarkStatistics.analyze(samples, configuration: configuration.statistics)
        }
        return BenchmarkResult(
            id: id,
            name: name,
            description: description,
            comparisonKey: comparisonKey,
            workload: workload,
            identity: identity,
            execution: execution,
            firstBatchThread: firstBatch.thread,
            firstBatchProcessThreadCount: firstBatch.processThreadCount,
            configuration: configuration,
            calibration: calibration,
            batchMultipliers: multipliers,
            samples: samples,
            statistics: statistics
        )
    }

    static func schedule(_ configuration: BenchmarkConfiguration) -> [Int] {
        var random = BenchmarkRandom(seed: configuration.scheduleSeed)
        var result: [Int] = []
        result.reserveCapacity(configuration.samples)
        while result.count < configuration.samples {
            var block = configuration.batchMultipliers
            random.shuffle(&block)
            result.append(contentsOf: block.prefix(configuration.samples - result.count))
        }
        return result
    }

    static func perform<T>(
        _ name: String,
        _ phase: BenchmarkPhase,
        _ body: () throws -> T
    ) throws -> T {
        do {
            try Task.checkCancellation()
            let result = try body()
            try Task.checkCancellation()
            return result
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: phase, underlying: error)
        }
    }
}

/// The only calibration policy, shared by sync/async collectors. Awaiting a batch
/// is execution-specific; deciding its next count and termination is pure state.
struct CalibrationState {
    let configuration: BenchmarkConfiguration
    let target: UInt64
    let limit: Int
    private(set) var iterations = 1
    private var observations: [BatchObservation] = []

    init(_ configuration: BenchmarkConfiguration) {
        self.configuration = configuration
        let maximumMultiplier = configuration.batchMultipliers.max()!
        target = max(1, configuration.targetSampleNanoseconds / UInt64(maximumMultiplier))
        limit = configuration.maximumIterationsPerBatch / maximumMultiplier
    }

    /// A returned record is terminal; both collectors stop immediately. This
    /// keeps the batch budget invariant independent of synchronous/async calls.
    mutating func record(_ sample: BatchObservation) throws -> CalibrationRecord? {
        guard sample.iterations == iterations else {
            throw BenchmarkError.invalidObservation("calibration count does not match the requested batch")
        }

        observations.append(sample)
        let termination: CalibrationTermination? = if sample.elapsedNanoseconds >= target {
            .targetReached
        } else if iterations == limit {
            .iterationLimit
        } else if observations.count == configuration.maximumCalibrationBatches {
            .batchLimit
        } else {
            nil
        }
        if let termination {
            return CalibrationRecord(
                targetNanoseconds: target,
                observations: observations,
                baseIterations: iterations,
                termination: termination
            )
        }

        // Bound before conversion/product, including zero elapsed batches.
        let scale = Int(min(16, max(2, target / max(sample.elapsedNanoseconds, 1))))
        iterations = iterations > limit / scale ? limit : iterations * scale
        return nil
    }
}

/// The sampling plan and result assembly are independent of how a batch executes.
struct MeasurementCollection {
    let configuration: BenchmarkConfiguration
    let calibration: CalibrationRecord
    let multipliers: [Int]
    let iterations: [Int]
    var samples: [BatchObservation] = []

    init(configuration: BenchmarkConfiguration, calibration: CalibrationRecord) throws {
        self.configuration = configuration
        self.calibration = calibration
        multipliers = MeasurementEngine.schedule(configuration)
        iterations = try multipliers.map {
            try MeasurementEngine.iterationCount(
                base: calibration.baseIterations,
                multiplier: $0,
                configuration: configuration
            )
        }
        samples.reserveCapacity(configuration.samples)
    }

    func finish(
        id: UUID,
        name: String,
        description: String?,
        comparisonKey: String?,
        workload: BenchmarkWorkload?,
        identity: BenchmarkRunIdentity,
        execution: BenchmarkExecution,
        firstBatch: FirstBatchObservation
    ) throws -> BenchmarkResult {
        try MeasurementEngine.finish(
            id: id,
            name: name,
            description: description,
            comparisonKey: comparisonKey,
            workload: workload,
            identity: identity,
            execution: execution,
            firstBatch: firstBatch,
            configuration: configuration,
            calibration: calibration,
            multipliers: multipliers,
            samples: samples
        )
    }
}
