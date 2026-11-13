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
/// Persisted evidence uses ``BenchmarkDocumentError`` instead. Execution errors
/// carry benchmark/phase context in ``BenchmarkExecutionError``. Descriptions are
/// readable diagnostics; match cases and fields rather than parsing their text.
public enum BenchmarkError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A configuration field violates its stated requirement.
    case invalidConfiguration(field: ConfigurationField, value: String, requirement: String)
    case invalidObservation(String)
    case emptyObservations
    /// A benchmark, group or comparison label is empty or contains only whitespace.
    case invalidName(field: String, value: String)
    case invalidDefinition(String)
    case noBenchmarksSelected
    case clockWentBackwards
    case requiresAsyncRunner(String)

    /// Field identifiers independent of a command-line spelling or diagnostic text.
    public enum ConfigurationField: String, Sendable {
        case samples
        case targetSampleNanoseconds
        case batchMultipliers
        case warmupIterations
        case maximumCalibrationBatches
        case maximumIterationsPerBatch
        case resamples
        case maximumAttempts
        case smokeIterations
    }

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
    public let resamples: Int
    public let maximumAttempts: Int
    public let seed: UInt64
    public static let standard = try! StatisticsConfiguration()

    private enum CodingKeys: CodingKey {
        case resamples
        case maximumAttempts
        case seed
    }

    /// Requires positive resamples and an attempt budget at least that large,
    /// both at most `2^53 - 1`.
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

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(resamples, forKey: .resamples)
        try values.encode(maximumAttempts, forKey: .maximumAttempts)
        try values.encodeDecimalUInt64(seed, forKey: .seed)
    }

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

/// Immutable settings for calibrated synchronous timing. Counts describe whole
/// declared operations, including any fixed-length loop inside the operation.
public struct BenchmarkConfiguration: Sendable, Codable, Equatable {
    public let samples: Int
    /// Calibration threshold scaled to the largest batch multiplier, in nanoseconds.
    /// Calibration compares a measured base batch against this value divided by
    /// the largest multiplier (rounded down, with a one-nanosecond minimum).
    /// Growth can overshoot; calibration limits can stop it below the threshold.
    /// This does not bound subsequent sample durations or total run time.
    public let targetSampleNanoseconds: UInt64
    public let batchMultipliers: [Int]
    public let warmupIterations: Int
    public let maximumCalibrationBatches: Int
    public let maximumIterationsPerBatch: Int
    public let scheduleSeed: UInt64
    public let statistics: StatisticsConfiguration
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

    /// Requires distinct positive multipliers (at least two), enough samples to
    /// cover every level, a positive target and calibration budget, and an
    /// iteration limit in `max(batchMultipliers)...(2^53 - 1)`. All counts must
    /// be at most `2^53 - 1`; warmup may be zero.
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
    public let iterations: Int
    public let elapsedNanoseconds: UInt64

    private enum CodingKeys: CodingKey {
        case iterations
        case elapsedNanoseconds
    }

    public var nanosecondsPerOperation: Double {
        Double(elapsedNanoseconds) / Double(iterations)
    }

    /// Requires `1...(2^53 - 1)` iterations. Zero elapsed time is retained as raw
    /// evidence; it does not establish a positive timing estimate.
    public init(iterations: Int, elapsedNanoseconds: UInt64) throws {
        guard (1 ... maximumExactIterations).contains(iterations) else {
            throw BenchmarkError.invalidObservation("iterations must be in 1...(2^53 - 1)")
        }
        self.iterations = iterations
        self.elapsedNanoseconds = elapsedNanoseconds
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(iterations, forKey: .iterations)
        try values.encodeDecimalUInt64(elapsedNanoseconds, forKey: .elapsedNanoseconds)
    }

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
