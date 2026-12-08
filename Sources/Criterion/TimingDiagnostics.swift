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

/// Batch-level evidence about the stability of a worker's timing estimate.
public struct TimingDiagnostics: Codable, Equatable, Sendable {
    /// Method used to compute within-worker diagnostics.
    public enum Method: String, Codable, Sendable {
        case balancedResidualsV1 = "balanced-residuals-v1"
    }

    /// Advisory thresholds used to classify diagnostics.
    public enum Policy: String, Codable, Sendable {
        case timingWarningsV1 = "timing-warnings-v1"
    }

    /// An observed effect large enough to warrant inspection.
    public enum Warning: String, Codable, Sendable, CaseIterable {
        case batchTimesShifted
        case influentialBatch
    }

    public let method: Method
    public let policy: Policy
    /// Late minus early median residual per operation, divided by the fitted slope.
    /// Requires at least two complete multiplier blocks in each section.
    public let relativeBatchShift: Double?
    /// Largest absolute slope change on deleting one batch, divided by the
    /// fitted slope. Unavailable with fewer than three batches or when a
    /// deletion leaves too little iteration-count variation to estimate a slope.
    public let maximumRelativeSlopeChange: Double?
    /// Full bootstrap interval width divided by the fitted slope.
    public let relativeIntervalWidth: Double?
    /// Batches beyond 1.5 IQR, excluding the batches beyond 3 IQR.
    public let mildOutliers: Int
    /// Batches beyond 3 IQR.
    public let severeOutliers: Int
    /// Advisory warnings. All batches still contribute to the estimates.
    public let warnings: [Warning]

    /// Checks saved diagnostics against the analysis replayed from the raw batches.
    func agrees(with derived: Self, samples: [BatchObservation], regression: RegressionAnalysis) -> Bool {
        method == derived.method && policy == derived.policy
            && closeEstimate(relativeBatchShift, derived.relativeBatchShift)
            && closeEstimate(maximumRelativeSlopeChange, derived.maximumRelativeSlopeChange)
            && closeEstimate(relativeIntervalWidth, derived.relativeIntervalWidth)
            && warnings == Self.warnings(shift: relativeBatchShift, influence: maximumRelativeSlopeChange)
            && outlierCountsAgree(with: derived, samples: samples, regression: regression)
    }

    private func outlierCountsAgree(
        with derived: Self,
        samples: [BatchObservation],
        regression: RegressionAnalysis
    ) -> Bool {
        if mildOutliers == derived.mildOutliers, severeOutliers == derived.severeOutliers { return true }
        guard !samples.isEmpty,
              (0 ... samples.count).contains(mildOutliers),
              (0 ... samples.count - mildOutliers).contains(severeOutliers),
              case let .available(fit) = regression
        else { return false }
        let sorted = TimingResiduals(samples, slope: fit.slopeNanoseconds).perOperation.sorted()
        let fences = OutlierFences(sorted)
        var minimum = [0, 0, 0]
        var maximum = [0, 0, 0]
        for residual in sorted {
            let classes = fences.possibleClasses(of: residual)
            if classes.lowerBound == classes.upperBound { minimum[classes.lowerBound] += 1 }
            for category in classes {
                maximum[category] += 1
            }
        }
        let counts = [samples.count - mildOutliers - severeOutliers, mildOutliers, severeOutliers]
        // There are three classes. Bounds on each class and on its complement
        // suffice to check that the recorded totals can be assigned to batches.
        return counts.indices.allSatisfy { (minimum[$0] ... maximum[$0]).contains(counts[$0]) }
    }

    static func analyze(
        _ samples: [BatchObservation],
        regression: RegressionAnalysis,
        interval: SlopeBootstrap
    ) -> Self? {
        guard case let .available(fit) = regression else { return nil }
        let slope = fit.slopeNanoseconds
        let residuals = TimingResiduals(samples, slope: slope)
        let shift = balancedMedianShift(residuals.perOperation, levels: samples.map(\.iterations))
        let influence = maximumRelativeInfluence(
            samples,
            residuals: residuals,
            slope: slope
        )
        let width: Double? = switch interval {
        case let .available(lower, upper, _): (upper - lower) / slope
        case .unavailable: nil
        }

        let sorted = residuals.perOperation.sorted()
        let fences = OutlierFences(sorted)
        var mild = 0
        var severe = 0
        for value in sorted {
            if !fences.severe.contains(value) {
                severe += 1
            } else if !fences.mild.contains(value) {
                mild += 1
            }
        }

        return Self(
            method: .balancedResidualsV1,
            policy: .timingWarningsV1,
            relativeBatchShift: shift,
            maximumRelativeSlopeChange: influence,
            relativeIntervalWidth: width,
            mildOutliers: mild,
            severeOutliers: severe,
            warnings: warnings(shift: shift, influence: influence)
        )
    }

    /// Classify the recorded values when validating saved warnings. A recomputed
    /// estimate can round to the other side of a threshold on another platform.
    private static func warnings(shift: Double?, influence: Double?) -> [Warning] {
        var warnings: [Warning] = []
        if let shift, abs(shift) >= 0.04 { warnings.append(.batchTimesShifted) }
        if let influence, influence >= 0.03 { warnings.append(.influentialBatch) }
        return warnings
    }

    private static func maximumRelativeInfluence(
        _ samples: [BatchObservation],
        residuals: TimingResiduals,
        slope: Double
    ) -> Double? {
        guard samples.count >= 3 else { return nil }
        let retainedFraction = 1 - 1 / Double(samples.count)
        let variance = residuals.variance
        var maximum = 0.0
        for index in samples.indices {
            let x = residuals.centeredX[index]
            let squaredX = x * x
            if squaredX <= variance / 2 {
                // Deleting point i changes the slope by -eᵢ xᵢ / (Sxx (1 - hᵢ)).
                // Here the complement is at least 2/3 - 1/2 = 1/6.
                let complement = retainedFraction - squaredX / variance
                let error = residuals.errors[index]
                maximum = max(maximum, abs((error * x / variance) / complement) / slope)
            } else {
                // The deletion formula loses precision near leverage one.
                // At most one batch accounts for more than half of Sxx, so
                // the direct refit keeps the calculation linear in batch count.
                var remaining = samples
                remaining.remove(at: index)
                let fit = RegressionCoordinates(remaining)
                // Sxx (1 - hᵢ) = ((n - 1) / n) Sxx after deleting point i.
                guard retainedFraction * fit.variance / variance > 1e-12 else { return nil }
                let deletedSlope = fit.covariance / fit.variance
                maximum = max(maximum, abs(deletedSlope - slope) / slope)
            }
        }
        return maximum
    }
}

private struct TimingResiduals {
    let centeredX: [Double]
    let errors: [Double]
    let perOperation: [Double]
    let variance: Double

    init(_ samples: [BatchObservation], slope: Double) {
        let data = RegressionCoordinates(samples)
        let centeredX = data.xs.map { $0 - data.meanX }
        let errors = zip(centeredX, data.ys).map { x, y in (y - data.meanY) - slope * x }
        self.centeredX = centeredX
        self.errors = errors
        perOperation = zip(samples, errors).map { sample, residual in
            (residual / Double(sample.iterations)) / slope
        }
        variance = data.variance
    }
}

private struct OutlierFences {
    let mild: ClosedRange<Double>
    let severe: ClosedRange<Double>

    init(_ sorted: [Double]) {
        let q1 = BenchmarkStatistics.percentile(sorted, 0.25)
        let q3 = BenchmarkStatistics.percentile(sorted, 0.75)
        let iqr = q3 - q1
        mild = (q1 - 1.5 * iqr) ... (q3 + 1.5 * iqr)
        severe = (q1 - 3 * iqr) ... (q3 + 3 * iqr)
    }

    /// The possible classifications (inside, mild, severe) at rounding tolerance.
    func possibleClasses(of value: Double) -> ClosedRange<Int> {
        let nearMild = closeEstimate(value, mild.lowerBound) || closeEstimate(value, mild.upperBound)
        let nearSevere = closeEstimate(value, severe.lowerBound) || closeEstimate(value, severe.upperBound)
        let outsideMild = !mild.contains(value)
        let outsideSevere = !severe.contains(value)
        let minimum = if outsideSevere && !nearSevere {
            2
        } else if outsideMild && !nearMild {
            1
        } else {
            0
        }
        let maximum = if outsideSevere || nearSevere {
            2
        } else if outsideMild || nearMild {
            1
        } else {
            0
        }
        return minimum ... maximum
    }
}

public extension BenchmarkResult {
    /// Returns within-worker diagnostics, deriving them for older records that
    /// retain raw evidence without a stored diagnostic section.
    var timingDiagnostics: TimingDiagnostics? {
        statistics.diagnostics ?? TimingDiagnostics.analyze(
            samples, regression: statistics.regression, interval: statistics.slopeBootstrap
        )
    }
}

/// Within-worker drift of a matched-round baseline/contender ratio.
public struct MatchedRatioDiagnostics: Codable, Equatable, Sendable {
    public enum Method: String, Codable, Sendable {
        case balancedLogRatiosV1 = "balanced-log-ratios-v1"
    }

    public let method: Method
    public let policy: TimingDiagnostics.Policy
    /// Late minus early median log ratio after removing each level's median.
    public let logRatioShift: Double
    /// Whether the absolute log ratio change reaches the policy threshold.
    public let ratioShifted: Bool

    /// log(1.03), fixed so classification is independent of the platform's libm.
    private static let shiftThreshold = 0.02955880224154443

    /// Checks a saved ratio warning against its recorded shift and the replayed estimate.
    func agrees(with derived: Self) -> Bool {
        method == derived.method && policy == derived.policy
            && closeEstimate(logRatioShift, derived.logRatioShift)
            && ratioShifted == (abs(logRatioShift) >= Self.shiftThreshold)
    }

    static func analyze(_ ratios: [Double], multipliers: [Int]) -> Self? {
        guard ratios.count == multipliers.count, ratios.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let logs = ratios.map(log)
        let byLevel = Dictionary(grouping: zip(multipliers, logs), by: \.0)
        let centers = byLevel.mapValues { BenchmarkStatistics.percentile($0.map(\.1).sorted(), 0.5) }
        let centered = zip(multipliers, logs).map { level, value in value - centers[level]! }
        guard let shift = balancedMedianShift(centered, levels: multipliers) else { return nil }
        return Self(
            method: .balancedLogRatiosV1,
            policy: .timingWarningsV1,
            logRatioShift: shift,
            ratioShifted: abs(shift) >= Self.shiftThreshold
        )
    }
}

private func balancedMedianShift(_ values: [Double], levels: [Int]) -> Double? {
    guard !levels.isEmpty else { return nil }
    let expected = Set(levels)
    let size = expected.count
    let blocks = levels.count / size
    guard size >= 2, blocks >= 4 else { return nil }
    for start in stride(from: 0, to: blocks * size, by: size) {
        guard Set(levels[start ..< start + size]) == expected else { return nil }
    }
    // Ignore any partial final block and, for an odd number of full blocks,
    // the middle block. Both sections then have the same counts at each level.
    let half = blocks / 2 * size
    let end = blocks * size
    let early = BenchmarkStatistics.percentile(values.prefix(half).sorted(), 0.5)
    let late = BenchmarkStatistics.percentile(values[end - half ..< end].sorted(), 0.5)
    return late - early
}
