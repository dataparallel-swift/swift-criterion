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

@testable import Criterion
import Foundation
import Testing

private func observations(_ pairs: [(Int, UInt64)]) throws -> [BatchObservation] {
    try pairs.map { try BatchObservation(iterations: $0.0, elapsedNanoseconds: $0.1) }
}

@Test
func regressionAndQuantilesMatchKnownLinearData() throws {
    let samples = try observations((1 ... 5).map { ($0 * 10, UInt64(100 + 50 * $0)) })
    let result = try BenchmarkStatistics.analyze(samples, configuration: .init(resamples: 200))

    guard case let .available(fit) = result.regression else {
        Issue.record("fit unavailable")
        return
    }
    #expect(abs(fit.slopeNanoseconds - 5) < 1e-12)
    #expect(abs(fit.interceptNanoseconds - 100) < 1e-12)
    #expect(fit.rSquared == 1)
    #expect(fit.residualSumOfSquares == 0)
    #expect(abs(result.descriptive.p10 - 7.2) < 1e-12)
    #expect(abs(result.descriptive.median - 8.333_333_333_333_334) < 1e-12)
    #expect(result.descriptive.p90 == 13)

    guard case let .available(lower, upper, diagnostics) = result.slopeBootstrap else {
        Issue.record("interval unavailable")
        return
    }
    #expect(abs(lower - 5) < 1e-12 && abs(upper - 5) < 1e-12)
    #expect(diagnostics.accepted == 200 && diagnostics.attempted >= 200)
}

@Test
func regressionDiagnosticsAndDescriptiveSpread() throws {
    let result = try BenchmarkStatistics.analyze(observations([(1, 8), (2, 9), (3, 15), (4, 16)]))
    let fit = try #require(result.regression.fit)
    #expect(fit.slopeNanoseconds == 3)
    #expect(fit.interceptNanoseconds == 4.5)
    #expect(try abs(#require(fit.rSquared) - 0.9) < 1e-12)
    #expect(fit.residualSumOfSquares == 5)
    #expect(result.descriptive.mean == 5.375)
    #expect(try abs(#require(result.descriptive.standardDeviation) - (155.0 / 48).squareRoot()) < 1e-12)
}

@Test
func unavailableFitsRetainRawDiagnostics() throws {
    #expect(throws: BenchmarkError.emptyObservations) { try BenchmarkStatistics.analyze([]) }
    let single = try BenchmarkStatistics.analyze(observations([(1, 5)]))
    #expect(single.descriptive.standardDeviation == nil)
    #expect(single.regression == .unavailable(.insufficientIterationLevels, fit: nil))
    let sameLevel = try BenchmarkStatistics.analyze(observations([(2, 5), (2, 9)]))
    #expect(sameLevel.regression == .unavailable(.insufficientIterationLevels, fit: nil))

    for samples in [[(1, UInt64(0)), (2, 0)], [(1, 10), (2, 5)]] {
        let result = try BenchmarkStatistics.analyze(observations(samples))
        guard case let .unavailable(.nonPositiveSlope, fit) = result.regression else {
            Issue.record("nonpositive slope accepted")
            continue
        }
        #expect(try #require(fit).slopeNanoseconds <= 0)
        guard case let .unavailable(.regressionUnavailable, diagnostics) = result.slopeBootstrap else {
            Issue.record("invalid regression bootstrapped")
            continue
        }
        #expect(diagnostics.attempted == 0)
    }

    let zero = try BenchmarkStatistics.analyze(observations([(1, 0), (2, 0)]))
    #expect(zero.regression.fit?.rSquared == nil)
    #expect(zero.descriptive.mean == 0)
}

@Test
func regressionCentersLargeIntegerCoordinatesBeforeConversion() throws {
    let iterationBase = (1 << 53) - 10
    let elapsedBase = UInt64.max - 100
    let samples = try observations((1 ... 5).map { offset in
        let iterations = iterationBase + offset
        let elapsed = elapsedBase + UInt64(offset) * 5
        return (iterations, elapsed)
    })
    let fit = try #require(BenchmarkStatistics.analyze(samples).regression.fit)
    #expect(fit.slopeNanoseconds == 5)
    #expect(fit.rSquared == 1)
    #expect(fit.residualSumOfSquares == 0)
}

@Test
func bootstrapIsDeterministicBoundedAndRetainsNegativeDraws() throws {
    let samples = try observations([(1, 10), (2, 3), (3, 40), (4, 20)])
    let configuration = try StatisticsConfiguration(resamples: 1000)
    let first = try BenchmarkStatistics.analyze(samples, configuration: configuration)
    #expect(try first == (BenchmarkStatistics.analyze(samples, configuration: configuration)))
    guard case let .available(lower, upper, _) = first.slopeBootstrap else {
        Issue.record("interval unavailable")
        return
    }
    #expect(lower < 0 && upper > 0)

    let bounded = try BenchmarkStatistics.analyze(
        observations([(1, 10), (2, 20)]),
        configuration: .init(resamples: 20, maximumAttempts: 20)
    )
    guard case let .unavailable(.attemptBudgetExhausted, diagnostics) = bounded.slopeBootstrap else {
        Issue.record("degenerate draws did not exhaust fixed budget")
        return
    }
    #expect(diagnostics.attempted == 20)
    #expect(diagnostics.accepted > 0 && diagnostics.accepted < 20)
}

@Test
func configurationAndObservationDecodingCannotBypassValidation() throws {
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(samples: 1) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(batchMultipliers: [1, 1]) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(batchMultipliers: [0, 2]) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(batchMultipliers: [1]) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(targetSampleNanoseconds: 0) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(warmupIterations: -1) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(maximumCalibrationBatches: 0) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(maximumIterationsPerBatch: Int.max) }
    #expect(throws: (any Error).self) { try BenchmarkConfiguration(maximumIterationsPerBatch: 1) }
    #expect(throws: (any Error).self) { try StatisticsConfiguration(resamples: 0) }
    #expect(throws: (any Error).self) { try StatisticsConfiguration(resamples: 10, maximumAttempts: 9) }

    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    let config = BenchmarkConfiguration.standard
    #expect(try decoder.decode(BenchmarkConfiguration.self, from: encoder.encode(config)) == config)
    var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(config)) as? [String: Any])
    object["batchMultipliers"] = [1]
    #expect(throws: (any Error).self) {
        try decoder.decode(BenchmarkConfiguration.self, from: JSONSerialization.data(withJSONObject: object))
    }

    for json in [
        #"{"iterations":0,"elapsedNanoseconds":10}"#,
        #"{"iterations":-1,"elapsedNanoseconds":10}"#,
        #"{"iterations":9007199254740993,"elapsedNanoseconds":10}"#,
        #"{"iterations":1,"elapsedNanoseconds":-1}"#,
    ] {
        #expect(throws: (any Error).self) { try decoder.decode(BatchObservation.self, from: Data(json.utf8)) }
    }
    let sample = try BatchObservation(iterations: 1, elapsedNanoseconds: 0)
    #expect(try decoder.decode(BatchObservation.self, from: encoder.encode(sample)) == sample)

    #expect(throws: (any Error).self) {
        try decoder.decode(
            StatisticsConfiguration.self,
            from: Data(#"{"resamples":0,"maximumAttempts":20,"seed":0}"#.utf8)
        )
    }
}

@Test
func timingDiagnosticsSeparateBatchShiftFromInfluence() throws {
    let levels = Array(repeating: [1, 5, 3, 2, 4], count: 8).flatMap { $0 }
    let counts = levels.enumerated().map { index, count in
        (count, UInt64(count * 10000 + 5000 + (index < 20 ? 0 : count * 800)))
    }
    let stable = try BenchmarkStatistics.analyze(observations(levels.map { ($0, UInt64($0 * 20000 + 5000)) }))
    #expect(stable.diagnostics?.relativeBatchShift == 0)
    #expect(stable.diagnostics?.warnings == [])

    let shifted = try BenchmarkStatistics.analyze(observations(counts))
    let diagnostics = try #require(shifted.diagnostics)
    #expect(diagnostics.relativeBatchShift.map { $0 > 0.07 } == true)
    #expect(diagnostics.relativeIntervalWidth != nil)
    #expect(diagnostics.warnings == [.batchTimesShifted])

    var stalled = levels.map { ($0, UInt64($0 * 10000)) }
    stalled[1].1 += 30000
    let spike = try BenchmarkStatistics.analyze(observations(stalled))
    let influence = try #require(spike.diagnostics)
    #expect(influence.warnings == [.influentialBatch])
    #expect(influence.severeOutliers == 1)
    let slope = try #require(spike.regression.fit?.slopeNanoseconds)
    #expect(try abs(#require(influence.maximumRelativeSlopeChange) - (slope - 10000) / slope) < 1e-12)

    let short = try BenchmarkStatistics.analyze(observations([(1, 5), (1, 6), (2, 10)]))
    #expect(short.diagnostics?.relativeBatchShift == nil)
    #expect(short.diagnostics?.maximumRelativeSlopeChange == nil)
    #expect(short.diagnostics?.warnings == [])
}

@Test(arguments: [67, 707_071, 707_108, 707_109])
func timingInfluenceMatchesDirectRefitsAtHighLeverage(_ largest: Int) throws {
    let pairs: [(Int, UInt64)] = if largest == 67 {
        // Nearly linear data with a leverage complement of 1/8582 for the largest batch.
        [(1, 1_001_000), (2, 1_002_000), (67, 1_067_001)]
    } else {
        [(1, 200), (2, 300), (largest, UInt64(100 + 200 * largest))]
    }
    // In a three-point fit, the complement is the remaining squared pair
    // distance divided by the sum of all three squared pair distances.
    let squaredDistances = 1 + (largest - 1) * (largest - 1) + (largest - 2) * (largest - 2)
    let available = squaredDistances < 1_000_000_000_000
    let deletedSlopes = [
        Double(pairs[1].1 - pairs[0].1),
        Double(pairs[2].1 - pairs[0].1) / Double(largest - 1),
        Double(pairs[2].1 - pairs[1].1) / Double(largest - 2),
    ]
    for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
        let samples = try observations(order.map { pairs[$0] })
        let statistics = try BenchmarkStatistics.analyze(samples, configuration: .init(resamples: 30))
        let diagnostic = try #require(statistics.diagnostics)
        let influence = diagnostic.maximumRelativeSlopeChange
        #expect((influence != nil) == available, "Batch order: \(order)")
        if available, let influence {
            let slope = try #require(statistics.regression.fit?.slopeNanoseconds)
            let expected = try #require(deletedSlopes.map { abs($0 - slope) / slope }.max())
            #expect(abs(influence - expected) < 1e-12, "Batch order: \(order)")
            #expect(diagnostic.warnings == (expected >= 0.03 ? [.influentialBatch] : []))
        }
    }
}

@Test
func matchedRatioDiagnosticsAccountForMultiplierAndSharedSlowdown() throws {
    let levels = Array(repeating: [1, 3, 2], count: 6).flatMap { $0 } + [1]
    let baseline = levels.map { Double($0 + 1) }
    let shared = levels.enumerated().map { $0 < 9 ? Double($1 + 1) : 1.2 * Double($1 + 1) }
    let ratios = zip(shared, baseline).map { $0 / $1 }
    let stable = try #require(MatchedRatioDiagnostics.analyze(baseline, multipliers: levels))
    #expect(!stable.ratioShifted)
    let shift = try #require(MatchedRatioDiagnostics.analyze(ratios, multipliers: levels))
    #expect(shift.ratioShifted)
    #expect(abs(shift.logRatioShift - log(1.2)) < 1e-12)
    #expect(MatchedRatioDiagnostics.analyze([1, 2, 1, 2], multipliers: [1, 2, 1, 2]) == nil)
    #expect(MatchedRatioDiagnostics.analyze(Array(ratios.prefix(8)), multipliers: levels) == nil)
}

@Test func savedTimingWarningClassificationUsesRecordedNumbers() throws {
    let samples = try observations([(1, 10), (2, 20)])
    let regression = try BenchmarkStatistics.analyze(samples, configuration: .standard).regression
    func timing(_ shift: Double, warnings: [TimingDiagnostics.Warning]) -> TimingDiagnostics {
        .init(
            method: .balancedResidualsV1, policy: .timingWarningsV1, relativeBatchShift: shift,
            maximumRelativeSlopeChange: nil, relativeIntervalWidth: nil, mildOutliers: 0, severeOutliers: 0,
            warnings: warnings
        )
    }
    let timingRecorded = timing(0.04, warnings: [.batchTimesShifted])
    let timingRecomputed = timing(0.04.nextDown, warnings: [])
    #expect(timingRecorded.agrees(with: timingRecomputed, samples: samples, regression: regression))
    #expect(!timing(0.04, warnings: []).agrees(with: timingRecomputed, samples: samples, regression: regression))

    func ratio(_ shift: Double, shifted: Bool) -> MatchedRatioDiagnostics {
        .init(method: .balancedLogRatiosV1, policy: .timingWarningsV1, logRatioShift: shift, ratioShifted: shifted)
    }
    let boundary = 0.02955880224154443
    let ratioRecorded = ratio(boundary, shifted: true)
    let ratioRecomputed = ratio(boundary.nextDown, shifted: false)
    #expect(ratioRecorded.agrees(with: ratioRecomputed))
    #expect(!ratio(boundary, shifted: false).agrees(with: ratioRecomputed))
}

@Test func savedOutlierCountsAllowRoundingOnlyAtFences() throws {
    // Residuals are symmetric at each level, leaving an exact slope of 128.
    // The quartiles are ±1/128. Points at ±4/128 and ±7/128 are on the fences.
    let firstLevel = [-7, -4, -1, -1, 1, 1, 4, 7]
    let secondLevel = [-1, -1, -1, -1, 1, 1, 1, 1]
    let samples = try observations(
        firstLevel.map { (1, UInt64(128 + $0)) }
            + secondLevel.map { (2, UInt64(2 * (128 + $0))) }
    )
    let statistics = try BenchmarkStatistics.analyze(samples, configuration: .standard)
    let derived = try #require(statistics.diagnostics)
    #expect(derived.mildOutliers == 2 && derived.severeOutliers == 0)
    func saved(mild: Int, severe: Int) -> TimingDiagnostics {
        .init(
            method: derived.method,
            policy: derived.policy,
            relativeBatchShift: derived.relativeBatchShift,
            maximumRelativeSlopeChange: derived.maximumRelativeSlopeChange,
            relativeIntervalWidth: derived.relativeIntervalWidth,
            mildOutliers: mild,
            severeOutliers: severe,
            warnings: derived.warnings
        )
    }

    let rounded = saved(mild: 1, severe: 2)
    #expect(rounded.agrees(with: derived, samples: samples, regression: statistics.regression))
    // At most four batches can be outliers and at most two can be severe.
    for (mild, severe) in [(0, 3), (4, 2), (-1, 0), (Int.max, 1)] {
        let invalid = saved(mild: mild, severe: severe)
        #expect(!invalid.agrees(with: derived, samples: samples, regression: statistics.regression))
    }
}
