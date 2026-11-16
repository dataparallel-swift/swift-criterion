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

/// Invalid runtime configuration, benchmark definitions, selection or raw observations.
///
/// Persisted evidence uses ``BenchmarkDocumentError`` instead. Execution errors
/// carry benchmark/phase context in ``BenchmarkExecutionError``. Descriptions are
/// readable diagnostics; match cases and fields rather than parsing their text.
public enum BenchmarkError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A configuration field violates its stated requirement.
    case invalidConfiguration(field: ConfigurationField, value: String, requirement: String)
    /// A raw batch has an invalid operation count.
    case invalidObservation(String)
    /// Statistical analysis received no batches.
    case emptyObservations
    /// A benchmark, group or comparison label is empty or contains only whitespace.
    case invalidName(field: String, value: String)
    /// A suite or benchmark definition violates its structural requirements.
    case invalidDefinition(String)
    /// A suite filter selected no definitions.
    case noBenchmarksSelected
    /// The monotonic clock returned a decreasing time.
    case clockWentBackwards
    /// A selected asynchronous benchmark requires an async runner.
    case requiresAsyncRunner(String)

    /// Field identifiers independent of a command-line spelling or diagnostic text.
    public enum ConfigurationField: String, Sendable {
        /// The measured batch count.
        case samples
        /// The calibration target in nanoseconds.
        case targetSampleNanoseconds
        /// The operation-count levels applied to the calibrated base.
        case batchMultipliers
        /// The untimed warmup operation count.
        case warmupIterations
        /// The calibration batch budget.
        case maximumCalibrationBatches
        /// The operation-count limit for a batch.
        case maximumIterationsPerBatch
        /// The requested number of identifiable bootstrap draws.
        case resamples
        /// The total bootstrap draw budget.
        case maximumAttempts
        /// The fixed smoke-run operation count.
        case smokeIterations
    }

    /// A readable diagnostic; use cases and fields for programmatic handling.
    public var description: String {
        switch self {
        case let .invalidConfiguration(field, value, requirement):
            "\(field.rawValue) (\(value)) \(requirement)"
        case let .invalidObservation(message): "invalid observation: \(message)"
        case .emptyObservations: "at least one observation is required"
        case let .invalidName(field, value): "\(field) must not be blank; got \(String(reflecting: value))"
        case let .invalidDefinition(message): "invalid benchmark definition: \(message)"
        case .noBenchmarksSelected: "no benchmark cases selected"
        case .clockWentBackwards: "the monotonic clock went backwards during measurement"
        case let .requiresAsyncRunner(name): "benchmark \(String(reflecting: name)) requires an async runner"
        }
    }
}

/// Settings for a deterministic 95% percentile pairs-bootstrap slope interval.
public struct StatisticsConfiguration: Sendable, Codable, Equatable {
    /// The number of identifiable bootstrap draws requested.
    public let resamples: Int
    /// The maximum number of bootstrap draws, including rejected draws.
    public let maximumAttempts: Int
    /// The seed for deterministic bootstrap resampling.
    public let seed: UInt64
    /// The default settings for a benchmark run.
    public static let standard = try! StatisticsConfiguration()

    private enum CodingKeys: CodingKey {
        case resamples
        case maximumAttempts
        case seed
    }

    /// Creates settings for a deterministic 95% pairs-bootstrap interval.
    ///
    /// - Parameters:
    ///   - resamples: A positive number of identifiable draws to collect.
    ///   - maximumAttempts: A total draw budget at least as large as `resamples`.
    ///   - seed: The seed for deterministic resampling.
    /// - Throws: ``BenchmarkError/invalidConfiguration(field:value:requirement:)``
    ///   if a count violates these requirements or exceeds `2^53 - 1`.
    public init(
        resamples: Int = 2000,
        maximumAttempts: Int = 20000,
        seed: UInt64 = 0x243F_6A88_85A3_08D3
    ) throws {
        guard resamples > 0, resamples <= maximumExactIterations else {
            throw BenchmarkError.invalidConfiguration(
                field: .resamples,
                value: "\(resamples)",
                requirement: "must be in 1...(2^53 - 1)"
            )
        }
        guard maximumAttempts >= resamples, maximumAttempts <= maximumExactIterations else {
            throw BenchmarkError.invalidConfiguration(
                field: .maximumAttempts,
                value: "\(maximumAttempts)",
                requirement: "must be at least the requested resamples (\(resamples)) and at most 2^53 - 1"
            )
        }

        self.resamples = resamples
        self.maximumAttempts = maximumAttempts
        self.seed = seed
    }

    /// Encodes the value using the current evidence representation.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(resamples, forKey: .resamples)
        try values.encode(maximumAttempts, forKey: .maximumAttempts)
        try values.encodeDecimalUInt64(seed, forKey: .seed)
    }

    /// Decodes the stored representation and checks its required fields.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = try documentEvidence {
            try Self(
                resamples: values.decode(Int.self, forKey: .resamples),
                maximumAttempts: values.decode(Int.self, forKey: .maximumAttempts),
                seed: values.decodeDecimalUInt64(forKey: .seed)
            )
        }
    }
}

/// Settings for calibrated synchronous and asynchronous timing.
///
/// Counts describe whole
/// declared operations, including any fixed-length loop inside the operation.
public struct BenchmarkConfiguration: Sendable, Codable, Equatable {
    /// The number of measured batches per benchmark.
    public let samples: Int
    /// Calibration threshold scaled to the largest batch multiplier, in nanoseconds.
    /// Calibration compares a measured base batch against this value divided by
    /// the largest multiplier (rounded down, with a one-nanosecond minimum).
    /// Growth can overshoot; calibration limits can stop it below the threshold.
    /// This does not bound subsequent sample durations or total run time.
    public let targetSampleNanoseconds: UInt64
    /// Distinct operation-count levels applied to the calibrated base count.
    public let batchMultipliers: [Int]
    /// The number of untimed operations before calibration; zero skips warmup.
    public let warmupIterations: Int
    /// The maximum number of timed batches used to choose a base count.
    public let maximumCalibrationBatches: Int
    /// The upper bound on complete operations in any batch.
    public let maximumIterationsPerBatch: Int
    /// The seed for shuffling operation-count levels.
    public let scheduleSeed: UInt64
    /// The bootstrap settings used to analyze measured batches.
    public let statistics: StatisticsConfiguration
    /// The default settings for a benchmark run.
    public static let standard = try! BenchmarkConfiguration()

    private enum CodingKeys: CodingKey {
        case samples
        case targetSampleNanoseconds
        case batchMultipliers
        case warmupIterations
        case maximumCalibrationBatches
        case maximumIterationsPerBatch
        case scheduleSeed
        case statistics
    }

    /// Creates settings for calibrated timing and analysis.
    ///
    /// - Parameters:
    ///   - samples: Measured batches per benchmark; must cover every multiplier.
    ///   - targetSampleNanoseconds: A positive calibration target, scaled by the
    ///     largest multiplier. See ``targetSampleNanoseconds`` for its meaning.
    ///   - batchMultipliers: At least two distinct positive operation-count levels.
    ///   - warmupIterations: Untimed operations before calibration; zero skips warmup.
    ///   - maximumCalibrationBatches: A positive limit on calibration batches.
    ///   - maximumIterationsPerBatch: A limit at least as large as the largest multiplier.
    ///   - scheduleSeed: The seed for shuffling operation-count levels.
    ///   - statistics: Bootstrap settings for analysis.
    /// - Throws: ``BenchmarkError/invalidConfiguration(field:value:requirement:)``
    ///   if these requirements are violated. All counts must be at most `2^53 - 1`.
    public init(
        samples: Int = 40,
        targetSampleNanoseconds: UInt64 = 100_000_000,
        batchMultipliers: [Int] = [1, 2, 3, 4, 5],
        warmupIterations: Int = 1,
        maximumCalibrationBatches: Int = 20,
        maximumIterationsPerBatch: Int = 1 << 30,
        scheduleSeed: UInt64 = 0xA076_1D64_78BD_642F,
        statistics: StatisticsConfiguration = .standard
    ) throws {
        func require(
            _ condition: Bool,
            _ field: BenchmarkError.ConfigurationField,
            _ value: some CustomStringConvertible,
            _ requirement: String
        ) throws {
            guard condition else {
                throw BenchmarkError.invalidConfiguration(field: field, value: "\(value)", requirement: requirement)
            }
        }

        try require(batchMultipliers.count >= 2, .batchMultipliers, batchMultipliers, "must contain at least two levels")
        try require(
            Set(batchMultipliers).count == batchMultipliers.count,
            .batchMultipliers,
            batchMultipliers,
            "must contain distinct levels"
        )
        try require(
            batchMultipliers.allSatisfy { $0 > 0 },
            .batchMultipliers,
            batchMultipliers,
            "must contain only positive levels"
        )
        try require(
            samples >= batchMultipliers.count && samples <= maximumExactIterations,
            .samples,
            samples,
            "must be at least the number of batch multipliers (\(batchMultipliers.count)) and at most 2^53 - 1"
        )
        try require(targetSampleNanoseconds > 0, .targetSampleNanoseconds, targetSampleNanoseconds, "must be positive")
        try require(
            maximumCalibrationBatches > 0 && maximumCalibrationBatches <= maximumExactIterations,
            .maximumCalibrationBatches,
            maximumCalibrationBatches,
            "must be in 1...(2^53 - 1)"
        )
        try require(
            maximumIterationsPerBatch >= batchMultipliers.max()!,
            .maximumIterationsPerBatch,
            maximumIterationsPerBatch,
            "must be at least the largest batch multiplier (\(batchMultipliers.max()!))"
        )
        try require(
            maximumIterationsPerBatch <= maximumExactIterations,
            .maximumIterationsPerBatch,
            maximumIterationsPerBatch,
            "must be at most 2^53 - 1"
        )
        try require(warmupIterations >= 0, .warmupIterations, warmupIterations, "must be nonnegative")
        try require(
            warmupIterations <= maximumIterationsPerBatch,
            .warmupIterations,
            warmupIterations,
            "must be at most the batch iteration limit (\(maximumIterationsPerBatch))"
        )

        self.samples = samples
        self.targetSampleNanoseconds = targetSampleNanoseconds
        self.batchMultipliers = batchMultipliers
        self.warmupIterations = warmupIterations
        self.maximumCalibrationBatches = maximumCalibrationBatches
        self.maximumIterationsPerBatch = maximumIterationsPerBatch
        self.scheduleSeed = scheduleSeed
        self.statistics = statistics
    }

    /// Encodes the value using the current evidence representation.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(samples, forKey: .samples)
        try values.encodeDecimalUInt64(targetSampleNanoseconds, forKey: .targetSampleNanoseconds)
        try values.encode(batchMultipliers, forKey: .batchMultipliers)
        try values.encode(warmupIterations, forKey: .warmupIterations)
        try values.encode(maximumCalibrationBatches, forKey: .maximumCalibrationBatches)
        try values.encode(maximumIterationsPerBatch, forKey: .maximumIterationsPerBatch)
        try values.encodeDecimalUInt64(scheduleSeed, forKey: .scheduleSeed)
        try values.encode(statistics, forKey: .statistics)
    }

    /// Decodes the stored representation and checks its required fields.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = try documentEvidence {
            try Self(
                samples: values.decode(Int.self, forKey: .samples),
                targetSampleNanoseconds: values.decodeDecimalUInt64(forKey: .targetSampleNanoseconds),
                batchMultipliers: values.decode([Int].self, forKey: .batchMultipliers),
                warmupIterations: values.decode(Int.self, forKey: .warmupIterations),
                maximumCalibrationBatches: values.decode(Int.self, forKey: .maximumCalibrationBatches),
                maximumIterationsPerBatch: values.decode(Int.self, forKey: .maximumIterationsPerBatch),
                scheduleSeed: values.decodeDecimalUInt64(forKey: .scheduleSeed),
                statistics: values.decode(StatisticsConfiguration.self, forKey: .statistics)
            )
        }
    }
}

/// Counts stay inside JSON's interoperable safe-integer range; iteration levels
/// are consequently exact in regression's Double x as well.
let maximumExactIterations = (1 << 53) - 1

/// One complete batch in nanoseconds. Array order records execution order;
/// a batch is never expanded into artificial invocation samples.
public struct BatchObservation: Sendable, Codable, Equatable {
    /// The number of complete operations performed in this batch.
    public let iterations: Int
    /// The total monotonic elapsed time for the batch.
    public let elapsedNanoseconds: UInt64

    private enum CodingKeys: CodingKey {
        case iterations
        case elapsedNanoseconds
    }

    /// The elapsed time divided by the number of complete operations.
    public var nanosecondsPerOperation: Double {
        Double(elapsedNanoseconds) / Double(iterations)
    }

    /// Creates one raw batch observation.
    ///
    /// - Parameters:
    ///   - iterations: Complete operations performed, in `1...(2^53 - 1)`.
    ///   - elapsedNanoseconds: Total elapsed time; zero remains valid raw evidence
    ///     but does not establish a positive timing estimate.
    /// - Throws: ``BenchmarkError/invalidObservation(_:)`` for an invalid count.
    public init(iterations: Int, elapsedNanoseconds: UInt64) throws {
        guard (1 ... maximumExactIterations).contains(iterations) else {
            throw BenchmarkError.invalidObservation("iterations must be in 1...(2^53 - 1)")
        }
        self.iterations = iterations
        self.elapsedNanoseconds = elapsedNanoseconds
    }

    /// Encodes the value using the current evidence representation.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(iterations, forKey: .iterations)
        try values.encodeDecimalUInt64(elapsedNanoseconds, forKey: .elapsedNanoseconds)
    }

    /// Decodes the stored representation and checks its required fields.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self = try documentEvidence {
            try Self(
                iterations: values.decode(Int.self, forKey: .iterations),
                elapsedNanoseconds: values.decodeDecimalUInt64(forKey: .elapsedNanoseconds)
            )
        }
    }
}
