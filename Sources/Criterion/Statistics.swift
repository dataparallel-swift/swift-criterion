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
    /// The number of batch averages summarized.
    public let count: Int
    /// The 10th percentile of batch-average nanoseconds per operation.
    public let p10: Double
    /// The 25th percentile of batch-average nanoseconds per operation.
    public let p25: Double
    /// The median batch-average nanoseconds per operation.
    public let median: Double
    /// The 75th percentile of batch-average nanoseconds per operation.
    public let p75: Double
    /// The 90th percentile of batch-average nanoseconds per operation.
    public let p90: Double
    /// The arithmetic mean of batch-average nanoseconds per operation.
    public let mean: Double
    /// Sample standard deviation; unavailable for a single observation.
    public let standardDeviation: Double?
}

/// OLS of total nanoseconds against operation count, with a free intercept.
public struct LinearFit: Sendable, Equatable, Codable {
    /// The fitted increase in nanoseconds per additional operation.
    public let slopeNanoseconds: Double
    /// The fitted constant batch overhead in nanoseconds.
    public let interceptNanoseconds: Double
    /// Undefined when all total elapsed times are equal.
    public let rSquared: Double?
    /// The sum of squared differences between observed and fitted batch times.
    public let residualSumOfSquares: Double
}

/// The reason a regression cannot provide a timing estimate.
public enum RegressionFailure: String, Sendable, Equatable, Codable {
    /// The samples contain fewer than two distinct operation counts.
    case insufficientIterationLevels
    /// The fitted cost per operation is zero or negative.
    case nonPositiveSlope
    /// The fitted coefficients are not finite.
    case nonfiniteFit
}

/// A positive timing estimate or the reason one is unavailable.
///
/// A nonpositive fit is retained for diagnosis, but is not offered as a timing estimate.
public enum RegressionAnalysis: Sendable, Equatable, Codable {
    /// A positive fitted timing estimate.
    case available(LinearFit)
    /// An unavailable estimate, retaining any diagnostic fit.
    case unavailable(RegressionFailure, fit: LinearFit?)

    /// The fitted line, including a diagnostic fit for an unavailable estimate.
    public var fit: LinearFit? {
        switch self {
        case let .available(fit): fit
        case let .unavailable(_, fit): fit
        }
    }
}

/// The reason a bootstrap confidence interval is unavailable.
public enum BootstrapFailure: String, Sendable, Equatable, Codable {
    /// No timing estimate is available to accompany an interval.
    case regressionUnavailable
    /// The draw budget ended before enough identifiable slopes were collected.
    case attemptBudgetExhausted
}

/// The number of bootstrap draws requested, accepted and attempted.
///
/// Attempted draws include discarded draws whose slopes cannot be identified.
public struct BootstrapDiagnostics: Sendable, Equatable, Codable {
    /// The number of identifiable bootstrap draws requested.
    public let requested: Int
    /// The number of identifiable draws accepted.
    public let accepted: Int
    /// The total draws attempted, including unidentifiable draws.
    public let attempted: Int
}

/// A 95% percentile pairs-bootstrap interval, conditional on identifiable
/// regression draws. Nonpositive resampled slopes are retained, not filtered.
public enum SlopeBootstrap: Sendable, Equatable, Codable {
    /// The lower and upper 95% percentile bounds and resampling counts.
    case available(lower: Double, upper: Double, diagnostics: BootstrapDiagnostics)
    /// The unavailable reason and counts of draws completed.
    case unavailable(BootstrapFailure, diagnostics: BootstrapDiagnostics)
}

/// Descriptive statistics, regression and an interval for measured batches.
public struct TimingStatistics: Sendable, Equatable, Codable {
    /// The summary of equally weighted batch-average timings.
    public let descriptive: DescriptiveStatistics
    /// The fitted operation cost or its unavailable reason.
    public let regression: RegressionAnalysis
    /// The confidence interval for the fitted operation cost.
    public let slopeBootstrap: SlopeBootstrap
    /// Within-worker diagnostics stored by the collector, when a slope is available.
    public let diagnostics: TimingDiagnostics?
}

/// Analyzes raw batches independently of benchmark execution.
///
/// The runner retains both raw observations and this derived analysis.
public enum BenchmarkStatistics {
    /// Computes timing statistics from measured batches.
    ///
    /// Unidentifiable, nonfinite or nonpositive fits produce explicit unavailable
    /// estimates. Bootstrap retries stay within the configured attempt budget.
    /// Quantiles use linear interpolation at `(n - 1) * p`.
    ///
    /// - Parameters:
    ///   - samples: Nonempty raw batch observations in execution order.
    ///   - configuration: The resampling count, attempt limit and seed.
    /// - Returns: Descriptive statistics, a regression result and a slope interval.
    /// - Throws: ``BenchmarkError/emptyObservations`` when the input is empty.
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
                ),
                diagnostics: nil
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
            if let fit = resampledFit(samples, draw: &draw, random: &random) {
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
            slopeBootstrap: interval,
            diagnostics: TimingDiagnostics.analyze(samples, regression: regression, interval: interval)
        )
    }

    package enum UnpairedRatioInterval: Sendable, Equatable {
        case available(lower: Double, upper: Double)
        case attemptBudgetExhausted
        case nonPositiveSlope
    }

    /// A percentile interval from independent pairs draws, conditional on the
    /// two observed runs and identifiable fits.
    package static func unpairedRatioInterval(
        baseline: [BatchObservation],
        candidate: [BatchObservation],
        configuration: StatisticsConfiguration = .standard
    ) -> UnpairedRatioInterval {
        var random = BenchmarkRandom(seed: configuration.seed)
        var estimates: [Double] = []
        var referenceDraw: [BatchObservation] = []
        var candidateDraw: [BatchObservation] = []
        estimates.reserveCapacity(configuration.resamples)
        referenceDraw.reserveCapacity(baseline.count)
        candidateDraw.reserveCapacity(candidate.count)
        for _ in 0 ..< configuration.maximumAttempts {
            let a = resampledFit(baseline, draw: &referenceDraw, random: &random)
            let b = resampledFit(candidate, draw: &candidateDraw, random: &random)
            guard let a, let b else { continue }
            // Dropping nonpositive slopes would hide uncertainty about whether
            // these samples support a positive multiplicative comparison.
            guard a.slopeNanoseconds > 0, b.slopeNanoseconds > 0 else { return .nonPositiveSlope }
            estimates.append(a.slopeNanoseconds / b.slopeNanoseconds)
            if estimates.count == configuration.resamples {
                estimates.sort()
                return .available(lower: percentile(estimates, 0.025), upper: percentile(estimates, 0.975))
            }
        }
        return .attemptBudgetExhausted
    }

    private static func resampledFit(
        _ samples: [BatchObservation],
        draw: inout [BatchObservation],
        random: inout BenchmarkRandom
    ) -> LinearFit? {
        draw.removeAll(keepingCapacity: true)
        for _ in samples.indices {
            draw.append(samples[random.index(upperBound: samples.count)])
        }
        return linearFit(draw)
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
        let data = RegressionCoordinates(samples)
        let (xs, ys, meanX, meanY, variance) = (data.xs, data.ys, data.meanX, data.meanY, data.variance)
        guard variance > 0 else { return nil }
        let slope = data.covariance / variance
        let intercept = (Double(samples[0].elapsedNanoseconds) - slope * Double(samples[0].iterations)) + (meanY - slope * meanX)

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

/// Center using integer origins before floating-point conversion, including
/// when deriving residuals from a stored fit.
struct RegressionCoordinates {
    let xs: [Double]
    let ys: [Double]
    let meanX: Double
    let meanY: Double
    let variance: Double

    var covariance: Double {
        zip(xs, ys).reduce(0) { $0 + ($1.0 - meanX) * ($1.1 - meanY) }
    }

    init(_ samples: [BatchObservation]) {
        let originX = samples[0].iterations
        let originY = samples[0].elapsedNanoseconds
        xs = samples.map { Double($0.iterations - originX) }
        ys = samples.map { sample in
            sample.elapsedNanoseconds >= originY
                ? Double(sample.elapsedNanoseconds - originY)
                : -Double(originY - sample.elapsedNanoseconds)
        }
        let x = BenchmarkStatistics.mean(xs)
        meanX = x
        meanY = BenchmarkStatistics.mean(ys)
        variance = xs.reduce(0) { $0 + ($1 - x) * ($1 - x) }
    }
}
