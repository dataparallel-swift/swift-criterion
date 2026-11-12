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

/// Descriptive statistics of batch-average ns/op, not invocation latencies.
public struct DescriptiveStatistics: Sendable, Equatable, Codable {
    public let count: Int
    public let p10: Double
    public let p25: Double
    public let median: Double
    public let p75: Double
    public let p90: Double
    public let mean: Double
    /// Sample standard deviation; unavailable for a single observation.
    public let standardDeviation: Double?
}

/// OLS of total nanoseconds against operation count, with a free intercept.
public struct LinearFit: Sendable, Equatable, Codable {
    public let slopeNanoseconds: Double
    public let interceptNanoseconds: Double
    /// Undefined when all total elapsed times are equal.
    public let rSquared: Double?
    public let residualSumOfSquares: Double
}

public enum RegressionFailure: String, Sendable, Equatable, Codable {
    case insufficientIterationLevels
    case nonPositiveSlope
    case nonfiniteFit
}

/// A nonpositive fit is retained diagnostically but is not a timing estimate.
public enum RegressionAnalysis: Sendable, Equatable, Codable {
    case available(LinearFit)
    case unavailable(RegressionFailure, fit: LinearFit?)

    public var fit: LinearFit? {
        switch self {
        case let .available(fit): fit
        case let .unavailable(_, fit): fit
        }
    }
}

public enum BootstrapFailure: String, Sendable, Equatable, Codable {
    case regressionUnavailable
    case attemptBudgetExhausted
}

/// Bootstrap accounting includes discarded draws with unidentifiable slopes.
public struct BootstrapDiagnostics: Sendable, Equatable, Codable {
    public let requested: Int
    public let accepted: Int
    public let attempted: Int
}

/// A 95% percentile pairs-bootstrap interval, conditional on identifiable
/// regression draws. Nonpositive resampled slopes are retained, not filtered.
public enum SlopeBootstrap: Sendable, Equatable, Codable {
    case available(lower: Double, upper: Double, diagnostics: BootstrapDiagnostics)
    case unavailable(BootstrapFailure, diagnostics: BootstrapDiagnostics)
}

public struct TimingStatistics: Sendable, Equatable, Codable {
    public let descriptive: DescriptiveStatistics
    public let regression: RegressionAnalysis
    public let slopeBootstrap: SlopeBootstrap
}

/// Analysis is independent of collection and can be applied to validated raw
/// batches. The runner retains both raw evidence and this derived analysis.
public enum BenchmarkStatistics {
    /// Throws for empty evidence. Unidentifiable, nonfinite or nonpositive fits
    /// are explicit unavailable estimates; bootstrap retries never exceed the
    /// configured budget. Quantiles use linear interpolation at `(n-1)*p`.
    public static func analyze(
        _ samples: [BatchObservation],
        configuration: StatisticsConfiguration = .standard
    ) throws -> TimingStatistics {
        guard !samples.isEmpty else { throw BenchmarkError.emptyObservations }
        let values = samples.map(\.nanosecondsPerOperation)
        let ordered = values.sorted()
        let average = mean(values)
        let variance = values.reduce(0) { $0 + ($1 - average) * ($1 - average) }
        let descriptive = DescriptiveStatistics(
            count: values.count,
            p10: percentile(ordered, 0.10),
            p25: percentile(ordered, 0.25),
            median: percentile(ordered, 0.50),
            p75: percentile(ordered, 0.75),
            p90: percentile(ordered, 0.90),
            mean: average,
            standardDeviation: values.count > 1 ? (variance / Double(values.count - 1)).squareRoot() : nil
        )

        let regression: RegressionAnalysis = if let fit = linearFit(samples) {
            fit.slopeNanoseconds > 0 ? .available(fit) : .unavailable(.nonPositiveSlope, fit: fit)
        } else {
            .unavailable(
                Set(samples.map(\.iterations)).count < 2 ? .insufficientIterationLevels : .nonfiniteFit,
                fit: nil
            )
        }
        guard case .available = regression else {
            return TimingStatistics(
                descriptive: descriptive,
                regression: regression,
                slopeBootstrap: .unavailable(
                    .regressionUnavailable,
                    diagnostics: .init(requested: configuration.resamples, accepted: 0, attempted: 0)
                )
            )
        }

        var random = BenchmarkRandom(seed: configuration.seed)
        var estimates: [Double] = []
        var draw: [BatchObservation] = []
        estimates.reserveCapacity(configuration.resamples)
        draw.reserveCapacity(samples.count)
        var attempts = 0
        while estimates.count < configuration.resamples && attempts < configuration.maximumAttempts {
            attempts += 1
            draw.removeAll(keepingCapacity: true)
            for _ in samples.indices {
                draw.append(samples[random.index(upperBound: samples.count)])
            }
            if let fit = linearFit(draw) {
                estimates.append(fit.slopeNanoseconds)
            }
        }

        let diagnostics = BootstrapDiagnostics(
            requested: configuration.resamples,
            accepted: estimates.count,
            attempted: attempts
        )
        let interval: SlopeBootstrap
        if estimates.count == configuration.resamples {
            estimates.sort()
            interval = .available(
                lower: percentile(estimates, 0.025),
                upper: percentile(estimates, 0.975),
                diagnostics: diagnostics
            )
        } else {
            interval = .unavailable(
                .attemptBudgetExhausted,
                diagnostics: diagnostics
            )
        }

        return TimingStatistics(
            descriptive: descriptive,
            regression: regression,
            slopeBootstrap: interval
        )
    }

    static func percentile(_ ordered: [Double], _ fraction: Double) -> Double {
        let position = fraction * Double(ordered.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = Int(position.rounded(.up))
        return ordered[lower] + (ordered[upper] - ordered[lower]) * (position - Double(lower))
    }

    static func mean(_ values: [Double]) -> Double {
        // Centering first also avoids losing small between-level differences
        // when integer counts/timestamps are large but close together.
        let origin = values[0]
        return origin + values.reduce(0) { $0 + ($1 - origin) } / Double(values.count)
    }

    static func linearFit(_ samples: [BatchObservation]) -> LinearFit? {
        // Subtract integer origins before conversion. Adjacent large elapsed
        // times must not collapse just because their absolute values exceed 2^53.
        let originX = samples[0].iterations
        let originY = samples[0].elapsedNanoseconds
        let xs = samples.map { Double($0.iterations - originX) }
        let ys = samples.map { sample in
            sample.elapsedNanoseconds >= originY
                ?  Double(sample.elapsedNanoseconds - originY)
                : -Double(originY - sample.elapsedNanoseconds)
        }

        let meanX = mean(xs)
        let meanY = mean(ys)
        let variance = xs.reduce(0) { $0 + ($1 - meanX) * ($1 - meanX) }
        guard variance > 0 else { return nil }
        let covariance = zip(xs, ys).reduce(0) { $0 + ($1.0 - meanX) * ($1.1 - meanY) }
        let slope = covariance / variance
        let intercept = (Double(originY) - slope * Double(originX)) + (meanY - slope * meanX)

        let total = ys.reduce(0) { $0 + ($1 - meanY) * ($1 - meanY) }
        let residual = zip(xs, ys).reduce(0) {
            let error = ($1.1 - meanY) - slope * ($1.0 - meanX)
            return $0 + error * error
        }
        let rSquared = total == 0 ? nil : 1 - residual / total
        guard slope.isFinite, intercept.isFinite, residual.isFinite, rSquared?.isFinite != false else { return nil }

        return LinearFit(
            slopeNanoseconds: slope,
            interceptNanoseconds: intercept,
            rSquared: rSquared,
            residualSumOfSquares: residual
        )
    }
}
