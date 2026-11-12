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

/// Invalid configuration, selection or raw evidence. Execution errors carry phase context
/// separately in ``BenchmarkExecutionError``.
public enum BenchmarkError: Error, Equatable, Sendable {
    case invalidConfiguration(String)
    case invalidObservation(String)
    case emptyObservations
    case invalidBenchmarkNames
    case clockWentBackwards
    case requiresAsyncRunner(String)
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

    /// Requires positive resamples and an attempt budget at least that large.
    public init(
        resamples: Int = 2000,
        maximumAttempts: Int = 20000,
        seed: UInt64 = 0x243F_6A88_85A3_08D3
    ) throws {
        guard resamples > 0, maximumAttempts >= resamples else {
            throw BenchmarkError.invalidConfiguration("bootstrap requires 0 < resamples <= maximumAttempts")
        }

        self.resamples = resamples
        self.maximumAttempts = maximumAttempts
        self.seed = seed
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            resamples: values.decode(Int.self, forKey: .resamples),
            maximumAttempts: values.decode(Int.self, forKey: .maximumAttempts),
            seed: values.decode(UInt64.self, forKey: .seed)
        )
    }
}

/// Immutable settings for calibrated synchronous timing. Counts describe whole
/// declared operations, including any fixed-length loop inside the operation.
public struct BenchmarkConfiguration: Sendable, Codable, Equatable {
    public let samples: Int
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
    /// iteration limit in `max(batchMultipliers)...2^53`. Warmup may be zero.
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
        guard batchMultipliers.count >= 2, Set(batchMultipliers).count == batchMultipliers.count,
              batchMultipliers.allSatisfy({ $0 > 0 }), samples >= batchMultipliers.count,
              targetSampleNanoseconds > 0, maximumCalibrationBatches > 0,
              maximumIterationsPerBatch >= (batchMultipliers.max() ?? 0),
              maximumIterationsPerBatch <= maximumExactIterations,
              warmupIterations >= 0, warmupIterations <= maximumIterationsPerBatch
        else {
            throw BenchmarkError.invalidConfiguration("invalid sample levels, warmup, target or iteration/calibration limits")
        }

        self.samples = samples
        self.targetSampleNanoseconds = targetSampleNanoseconds
        self.batchMultipliers = batchMultipliers
        self.warmupIterations = warmupIterations
        self.maximumCalibrationBatches = maximumCalibrationBatches
        self.maximumIterationsPerBatch = maximumIterationsPerBatch
        self.scheduleSeed = scheduleSeed
        self.statistics = statistics
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            samples: values.decode(Int.self, forKey: .samples),
            targetSampleNanoseconds: values.decode(UInt64.self, forKey: .targetSampleNanoseconds),
            batchMultipliers: values.decode([Int].self, forKey: .batchMultipliers),
            warmupIterations: values.decode(Int.self, forKey: .warmupIterations),
            maximumCalibrationBatches: values.decode(Int.self, forKey: .maximumCalibrationBatches),
            maximumIterationsPerBatch: values.decode(Int.self, forKey: .maximumIterationsPerBatch),
            scheduleSeed: values.decode(UInt64.self, forKey: .scheduleSeed),
            statistics: values.decode(StatisticsConfiguration.self, forKey: .statistics)
        )
    }
}

/// Keep integer iteration levels exactly representable in regression's Double x.
let maximumExactIterations = 1 << 53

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

    /// Requires `1...2^53` iterations. Zero elapsed time is retained as raw
    /// evidence; it does not establish a positive timing estimate.
    public init(iterations: Int, elapsedNanoseconds: UInt64) throws {
        guard (1 ... maximumExactIterations).contains(iterations) else {
            throw BenchmarkError.invalidObservation("iterations must be in 1...2^53")
        }
        self.iterations = iterations
        self.elapsedNanoseconds = elapsedNanoseconds
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            iterations: values.decode(Int.self, forKey: .iterations),
            elapsedNanoseconds: values.decode(UInt64.self, forKey: .elapsedNanoseconds)
        )
    }
}
