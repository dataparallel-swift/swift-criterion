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
import CriterionReporting
@testable import CriterionTimingCLI
import Foundation
import Testing

private func interval(_ lower: Double, _ upper: Double) -> SlopeBootstrap {
    .available(lower: lower, upper: upper, diagnostics: .init(requested: 1, accepted: 1, attempted: 1))
}

/// A result whose scheduled batches take the elapsed times listed for their
/// iteration count, in order.
private func result(
    _ name: String,
    samples: Int,
    elapsed: [Int: [UInt64]],
    resamples: Int = 30
) throws -> BenchmarkResult {
    let configuration = try BenchmarkConfiguration(
        samples: samples,
        targetSampleNanoseconds: 1,
        batchMultipliers: elapsed.keys.sorted(),
        warmupIterations: 0,
        statistics: .init(resamples: resamples, maximumAttempts: 10 * resamples)
    )
    let calibration = try MeasurementEngine.calibrate(configuration: configuration) {
        try .init(iterations: $0, elapsedNanoseconds: 10)
    }
    let multipliers = MeasurementEngine.schedule(configuration)
    var remaining = elapsed
    let observations = try multipliers.map {
        try BatchObservation(iterations: $0, elapsedNanoseconds: remaining[$0]!.removeFirst())
    }

    return try MeasurementEngine.finish(
        name: name,
        identity: BenchmarkRunIdentity(),
        execution: .synchronous,
        firstBatch: .init(thread: .main, processThreadCount: 1),
        configuration: configuration,
        calibration: calibration,
        multipliers: multipliers,
        samples: observations
    )
}

/// 0.02 ns per operation on an exact line, so every resample agrees and the
/// interval has zero width.
private func smallResult() throws -> BenchmarkResult {
    try result("tiny", samples: 4, elapsed: [50: [101, 101], 100: [102, 102]])
}

/// 0.0004 ns per operation under ±10 ns of noise: the interval spans zero and is
/// far wider than the estimate.
private func noisyResult() throws -> BenchmarkResult {
    try result(
        "noisy",
        samples: 10,
        elapsed: [1000: [990, 1010, 1000, 995, 1005], 2000: [990, 1010, 1000, 995, 1007]],
        resamples: 200
    )
}

@Test func durationPrecisionResolvesIntervalsAndKeepsSmallEstimates() {
    let zeroWidth = DurationFormat(20, interval: interval(20, 20))
    #expect(zeroWidth(20) == "20.000" && zeroWidth.unit == "ns")

    let small = DurationFormat(0.02, interval: interval(0.02, 0.02))
    #expect(small(0.02) == "0.0200")
    #expect(DurationFormat(0.02)(0.02) == "0.0200")
    #expect(DurationFormat(0.0004)(0.0004) == "0.000400")

    let narrow = DurationFormat(0.02, interval: interval(0.0199, 0.0201))
    #expect(narrow(0.02) == "0.0200" && narrow(0.0199) == "0.0199" && narrow(0.0201) == "0.0201")

    let micro = DurationFormat(1500, interval: interval(1400, 1600))
    #expect(micro(1500) == "1.50" && micro.unit == "µs")
    #expect(DurationFormat(2.5e9)(2.5e9) == "2.500" && DurationFormat(2.5e9).unit == "s")

    #expect(RatioFormat(lower: 1, upper: 1)(1) == "1.000")
    #expect(RatioFormat(lower: 0.98, upper: 1.02)(1) == "1.000")
    #expect(RatioFormat(lower: 0.5, upper: 1.5)(1) == "1.00")
}

@Test func durationEstimatesKeepPrecisionUnderWideIntervals() {
    let tiny = DurationFormat(0.0004, interval: interval(-0.05, 0.05))
    #expect(tiny(0.0004) == "0.00")
    #expect(tiny.estimate(0.0004) == "0.000400")
    #expect(tiny(-0.05) == "-0.05" && tiny(0.05) == "0.05")

    let subunit = DurationFormat(0.4, interval: interval(-10, 10))
    #expect(subunit.estimate(0.4) == "0.400" && subunit(-10) == "-10" && subunit(10) == "10")

    let whole = DurationFormat(12, interval: interval(-990, 1010))
    #expect(whole.estimate(12) == "12" && whole(-990) == "-990")
}

@Test func ratiosStayNonzeroAndOnTheirSideOfOne() {
    let small = RatioFormat(lower: 0.00002, upper: 0.00004)
    #expect(small.estimate(0.00003) == "0.0000300")
    #expect(small(0.00002) == "0.00002" && small(0.00004) == "0.00004")
    #expect(RatioFormat().estimate(0.00003) == "0.0000300")

    let faster = RatioFormat(lower: 1.00001, upper: 1.00003)
    #expect(faster(1.00001) == "1.00001" && faster(1.00003) == "1.00003")
    #expect(faster.estimate(1.00002) == "1.00002")

    let straddling = RatioFormat(lower: 0.99999, upper: 1.00001)
    #expect(straddling(0.99999) == "0.99999" && straddling(1.00001) == "1.00001")

    let usual = RatioFormat(lower: 1.67, upper: 1.80)
    #expect(usual.estimate(1.73) == "1.73" && usual(1.67) == "1.67")
    #expect(RatioFormat().estimate(1.5) == "1.500")
}

@Test func ratiosBeyondFixedPointShowTheirShortestForm() {
    let adjacent = RatioFormat(lower: 1.0.nextDown, upper: 1.0.nextUp)
    #expect(adjacent(1.0.nextDown) == "0.9999999999999999" && adjacent(1.0.nextUp) == "1.0000000000000002")
    #expect(RatioFormat().estimate(1.0.nextUp) == "1.0000000000000002")

    let mixed = RatioFormat(lower: 1.0.nextUp, upper: 1.5)
    #expect(mixed(1.0.nextUp) == "1.0000000000000002" && mixed(1.5) == "1.50")

    let tiny = RatioFormat(lower: 2e-20, upper: 3e-20)
    #expect(tiny(2e-20) == "2e-20" && tiny(3e-20) == "3e-20")
}

@Test func commandReadingsKeepNarrowRatiosOffOne() {
    let baseline = UUID()
    let comparison = BenchmarkComparisonRecord(
        name: "pair",
        baselineID: baseline,
        contenderIDs: [UUID(), UUID()],
        rounds: []
    )
    let ratios = [(median: 1.00002, lower: 1.00001, upper: 1.00003), (median: 0.99998, lower: 0.99997, upper: 0.99999)]
    let estimates = zip(comparison.contenderIDs, ratios).map { contender, ratio in
        BenchmarkComparisonEstimate(
            comparisonID: comparison.id,
            contenderID: contender,
            estimate: .available(
                median: ratio.median,
                lower: ratio.lower,
                upper: ratio.upper,
                rounds: 4,
                resamples: 100
            )
        )
    }
    let text = BenchmarkCommand.render(
        benchmarks: [],
        comparisons: [comparison],
        estimates: estimates,
        view: .compact,
        nameWidth: 4,
        label: { $0 == baseline ? "base" : "new" }
    )

    #expect(text.contains("1.00002× (95% CI 1.00001–1.00003; 4 rounds), contender 1.00002× faster"))
    #expect(text.contains("0.99998× (95% CI 0.99997–0.99999; 4 rounds), contender 1.00002× slower"))
}

@Test func commandKeepsSmallEstimatesUnderWideIntervals() throws {
    let result = try noisyResult()
    let ns = try #require(result.estimate.nanosecondsPerOperation)
    #expect(Double(DurationFormat(ns, interval: result.estimate.interval)(ns)) == 0)

    let record = try BenchmarkRecord(result: result)
    let text = BenchmarkCommand.render(
        benchmarks: [record],
        comparisons: [],
        estimates: [],
        view: .compact,
        nameWidth: 5,
        label: { _ in "noisy" }
    )

    #expect(text.hasPrefix("noisy   0.000400 ns/op (95% CI "))
}

@Test func commandKeepsPrecisionForSmallZeroWidthEstimates() throws {
    let record = try BenchmarkRecord(result: smallResult())
    let text = BenchmarkCommand.render(
        benchmarks: [record],
        comparisons: [],
        estimates: [],
        view: .compact,
        nameWidth: 4,
        label: { _ in "tiny" }
    )

    #expect(text == "tiny     0.0200 ns/op (95% CI 0.0200–0.0200, ±0.0%)")
}

/// Report HTML for one result. Charts only need the browser runtime, so a stub
/// stands in for vl-convert.
private func reportHTML(_ result: BenchmarkResult) throws -> String {
    let provenance = try BenchmarkProvenance(
        identity: result.identity,
        operatingSystem: "test Linux",
        architecture: "aarch64",
        logicalProcessorCount: 4,
        processorModel: .known("test CPU"),
        toolchain: .known("Swift 6.3.3"),
        buildConfiguration: .known("release"),
        sources: [.init(identifier: "criterion", revision: .unavailable(reason: "fixture"), dirty: nil)],
        commandLine: ["bench"]
    )
    let document = try BenchmarkDocument.sequential(provenance: provenance, benchmarks: [.init(result: result)])
    let source = try BenchmarkReportSource(name: "\(result.name).json", data: document.json())

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("criterion-renderer-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let stub = directory.appendingPathComponent("vl-convert")
    try Data(
        """
        #!/bin/sh
        if [ "$1" = --version ]; then echo 'vl-convert 1.9.0'; exit 0; fi
        printf '<script type="text/javascript">window.vegaEmbed=0;window.vegaLite=0;</script>' > "$5"
        """.utf8
    ).write(to: stub)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

    return try String(
        decoding: BenchmarkReport.html(
            groups: [.init(name: result.name, sources: [source])],
            renderer: VLConvertRenderer(executable: stub)
        ),
        as: UTF8.self
    )
}

@Test func reportKeepsPrecisionForSmallZeroWidthEstimates() throws {
    let html = try reportHTML(smallResult())

    #expect(html.contains("<strong>0.0200 ns</strong>"))
    #expect(html.contains("0.0200–0.0200 ns"))
    #expect(!html.contains("0.0–0.0 ns"))
}

@Test func reportKeepsSmallEstimatesUnderWideIntervals() throws {
    let html = try reportHTML(noisyResult())

    #expect(html.contains("<strong>0.000400 ns</strong>"))
}
