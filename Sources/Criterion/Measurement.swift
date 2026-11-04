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

/// The stage in which execution failed. Setup and analysis are outside timing.
public enum BenchmarkPhase: String, Sendable { case setup, warmup, calibration, measurement, analysis, smoke }

/// Aborts execution of the case and suite. The original error, including a
/// cooperative cancellation error, is available without string conversion.
/// Operation errors are erased only after leaving the typed repetition loop.
public struct BenchmarkExecutionError: Error {
    public let benchmark: String
    public let phase: BenchmarkPhase
    public let underlying: any Error

    public init(benchmark: String, phase: BenchmarkPhase, underlying: any Error) {
        self.benchmark = benchmark
        self.phase = phase
        self.underlying = underlying
    }
}

public enum CalibrationTermination: String, Sendable, Equatable {
    case targetReached, iterationLimit, batchLimit
}

/// Ordered calibration evidence, excluded from the statistical sample set.
public struct CalibrationRecord: Sendable, Equatable {
    public let targetNanoseconds: UInt64
    public let observations: [BatchObservation]
    /// The last measured count; no unmeasured extrapolation becomes the base.
    public let baseIterations: Int
    public let termination: CalibrationTermination
}

/// A completed calibrated run. Configuration includes warmup counts and seeds;
/// multipliers and samples are in actual execution order. Persistence and
/// comparison provenance are supplied by the later result-document layer.
public struct BenchmarkResult: Sendable, Equatable {
    public let name: String
    public let configuration: BenchmarkConfiguration
    public let calibration: CalibrationRecord
    public let batchMultipliers: [Int]
    public let samples: [BatchObservation]
    public let statistics: TimingStatistics
}

/// Shared synchronous kernel boundaries. These are internal serialized helpers,
/// so a direct client call can specialize the operation loop across the module.
@usableFromInline
enum OperationLoop {
    @inlinable
    @inline(__always)
    static func repeatOperations<Input, Failure: Error>(_ input: Input, iterations: Int,
                                                        operation: (Input) throws(Failure) -> some Any) throws(Failure)
    {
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
    static func timed<Input, Failure: Error>(_ input: Input, iterations: Int,
                                             operation: (Input) throws(Failure) -> some Any) throws -> BatchObservation
    {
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
    static func collect(name: String, configuration: BenchmarkConfiguration,
                        warmup: (Int) throws -> Void,
                        batch: (Int) throws -> BatchObservation) throws -> BenchmarkResult
    {
        if configuration.warmupIterations > 0 {
            try perform(name, .warmup) { try warmup(configuration.warmupIterations) }
        }
        let calibration = try perform(name, .calibration) {
            try calibrate(configuration: configuration, batch: batch)
        }
        let multipliers = schedule(configuration)
        var samples: [BatchObservation] = []
        samples.reserveCapacity(configuration.samples)
        for multiplier in multipliers {
            let (iterations, overflow) = calibration.baseIterations.multipliedReportingOverflow(by: multiplier)
            guard !overflow, iterations > 0, iterations <= configuration.maximumIterationsPerBatch else {
                throw BenchmarkError.invalidConfiguration("batch iteration count overflow")
            }
            let sample = try perform(name, .measurement) { try batch(iterations) }
            samples.append(sample)
        }
        let statistics = try perform(name, .analysis) {
            try BenchmarkStatistics.analyze(samples, configuration: configuration.statistics)
        }
        return BenchmarkResult(name: name, configuration: configuration, calibration: calibration,
                               batchMultipliers: multipliers, samples: samples, statistics: statistics)
    }

    static func calibrate(configuration: BenchmarkConfiguration,
                          batch: (Int) throws -> BatchObservation) throws -> CalibrationRecord
    {
        let maximumMultiplier = configuration.batchMultipliers.max()!
        let target = max(1, configuration.targetSampleNanoseconds / UInt64(maximumMultiplier))
        let limit = configuration.maximumIterationsPerBatch / maximumMultiplier
        var iterations = 1
        var observations: [BatchObservation] = []
        for attempt in 0 ..< configuration.maximumCalibrationBatches {
            try Task.checkCancellation()
            let sample = try batch(iterations)
            observations.append(sample)
            let termination: CalibrationTermination? = if sample.elapsedNanoseconds >= target {
                .targetReached
            } else if iterations == limit {
                .iterationLimit
            } else if attempt == configuration.maximumCalibrationBatches - 1 {
                .batchLimit
            } else {
                nil
            }
            if let termination {
                return CalibrationRecord(targetNanoseconds: target, observations: observations,
                                         baseIterations: iterations, termination: termination)
            }
            // Bounded growth handles zero/very short elapsed times, without
            // converting an arbitrary UInt64 ratio to Int or overflowing.
            let scale = Int(min(16, max(2, target / max(sample.elapsedNanoseconds, 1))))
            iterations = iterations > limit / scale ? limit : iterations * scale
        }
        throw BenchmarkError.invalidConfiguration("empty calibration budget")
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

    static func perform<T>(_ name: String, _ phase: BenchmarkPhase, _ body: () throws -> T) throws -> T {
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
