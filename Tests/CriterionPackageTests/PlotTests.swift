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
@testable import CriterionTool
import Foundation
import Testing

private func plotDocument(_ name: String = "available") throws -> BenchmarkDocument {
    try BenchmarkDocument.read(from: Bundle.module.resourceURL!.appendingPathComponent("Fixtures/" + name + ".json"))
}

private func object(_ plot: BenchmarkPlot) throws -> [String: Any] {
    let data = try #require(plot.specification)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func rows(_ plot: BenchmarkPlot) throws -> [[String: Any]] {
    let spec = try object(plot)
    let data = try #require(spec["data"] as? [String: Any])
    return try #require(data["values"] as? [[String: Any]])
}

@Test func plotECDFPreservesRepeatedBatchAveragesAndEndpoints() throws {
    let plots = try BenchmarkPlots.make(document: plotDocument(), kinds: [.ecdf], source: "source.json")
    let points = try rows(plots[0])
    #expect(points.compactMap { $0["average"] as? Double } == [20, 22.5, 22.5, 25, 25])
    #expect(points.compactMap { $0["fraction"] as? Double } == [0, 0.25, 0.5, 0.75, 1])
    #expect(plots[2].specification == nil)
    #expect(plots[2].unavailableReason != nil)

    let spec = try object(plots[0])
    let metadata = try #require(spec["usermeta"] as? [String: Any])
    #expect(metadata["source"] as? String == "source.json")
    let layers = try #require(spec["layer"] as? [[String: Any]])
    let broadLine = try #require(layers[1]["mark"] as? [String: Any])
    let target = try #require(layers[2]["mark"] as? [String: Any])
    #expect(broadLine["strokeWidth"] as? Int == 14)
    #expect(target["size"] as? Int == 324)
}

@Test func plotKDEUsesDocumentedBandwidthAndApproximatelyUnitIntegral() throws {
    let document = try plotDocument()
    let points = try rows(BenchmarkPlots.make(document: document, kinds: [.kde])[0])
    let expected = try 0.9
        * #require(document.benchmarks[0].result?.statistics.descriptive.standardDeviation)
        * pow(4, -0.2)
    #expect(try abs(#require(points[0]["bandwidth"] as? Double) - expected) < 1e-12)

    let x = points.map { $0["average"] as! Double }
    let y = points.map { $0["density"] as! Double }
    let integral = zip(y, y.dropFirst()).reduce(0) { $0 + ($1.0 + $1.1) / 2 } * (x[1] - x[0])
    #expect(integral > 0.998 && integral < 1.001)
    #expect(y.allSatisfy { $0.isFinite && $0 >= 0 })
}

@Test(arguments: ["available", "zero", "partial-bootstrap"])
func plotsPreserveFitAvailabilityTimelineAndExactEvidence(_ fixture: String) throws {
    let document = try plotDocument(fixture)
    let plots = try BenchmarkPlots.make(document: document)
    #expect(plots.count == document.benchmarks.count * BenchmarkPlotKind.allCases.count)
    #expect(Set(plots.map(\.filename)).count == plots.count)

    let residuals = try rows(#require(plots.first { $0.occurrence == 1 && $0.kind == .residuals }))
    #expect(residuals.allSatisfy { abs($0["residual"] as! Double) < 1e-12 })
    let order = try rows(#require(plots.first { $0.occurrence == 1 && $0.kind == .order }))
    for (index, row) in order.enumerated() {
        let position = try #require(row["suiteOrder"] as? Int)
        #expect(document.executionOrder[position - 1].sampleIndex == index)
        let elapsed = try #require(document.benchmarks[0].result?.samples[index].elapsedNanoseconds)
        #expect(row["exactNanoseconds"] as? String == String(elapsed))
    }

    if fixture == "zero" {
        #expect(plots.first { $0.occurrence == 1 && $0.kind == .kde }?.specification == nil)
        #expect(try object(#require(plots.first { $0.occurrence == 1 && $0.kind == .ecdf }))["title"] != nil)
    }
}

@Test func plotResidualsCenterFullWidthIntegersBeforeConverting() throws {
    let original = try plotDocument()
    let r = try #require(original.benchmarks[0].result)
    let samples = try r.samples.map {
        try BatchObservation(
            iterations: $0.iterations,
            elapsedNanoseconds: 9_000_000_000_000_000_000 + UInt64($0.iterations * 20)
        )
    }
    let result = try BenchmarkResult(
        id: r.id,
        name: r.name,
        description: r.description,
        comparisonKey: nil,
        workload: nil,
        identity: r.identity,
        execution: r.execution,
        firstBatchThread: r.firstBatchThread,
        firstBatchProcessThreadCount: r.firstBatchProcessThreadCount,
        configuration: r.configuration,
        calibration: r.calibration,
        batchMultipliers: r.batchMultipliers,
        samples: samples,
        statistics: BenchmarkStatistics.analyze(samples, configuration: r.configuration.statistics)
    )

    let document = try BenchmarkDocument.sequential(
        provenance: original.provenance,
        benchmarks: [.init(result: result)]
    )
    let points = try rows(BenchmarkPlots.make(document: document, kinds: [.residuals])[0])
    #expect(points.allSatisfy { abs($0["residual"] as! Double) < 1e-12 })
    #expect(points[0]["exactNanoseconds"] as? String == "9000000000000000040")
}

@Test func plotsKeepHostileDuplicateNamesDistinct() throws {
    let original = try plotDocument()
    let r = try #require(original.benchmarks[0].result)
    let result = BenchmarkResult(
        id: r.id,
        name: "../../<same>&",
        description: r.description,
        comparisonKey: nil,
        workload: nil,
        identity: r.identity,
        execution: r.execution,
        firstBatchThread: r.firstBatchThread,
        firstBatchProcessThreadCount: r.firstBatchProcessThreadCount,
        configuration: r.configuration,
        calibration: r.calibration,
        batchMultipliers: r.batchMultipliers,
        samples: r.samples,
        statistics: r.statistics
    )
    let duplicate = try BenchmarkRecord(unsupported: result.name, reason: "not available")

    let document = try BenchmarkDocument.sequential(
        provenance: original.provenance,
        benchmarks: [.init(result: result), duplicate]
    )
    let plots = try BenchmarkPlots.make(document: document)
    #expect(plots.filter { $0.occurrence == 2 }.allSatisfy { $0.specification == nil })
    #expect(plots.filter { $0.occurrence == 1 }.allSatisfy { $0.specification != nil })
    #expect(plots.allSatisfy { !$0.filename.contains("/") && !$0.filename.contains("<") })
    #expect(Set(plots.map(\.filename)).count == plots.count)
}

@Test(arguments: [BenchmarkPlotKind.ecdf, .kde])
func distributionReferencesDistinguishMeanFromOLS(_ kind: BenchmarkPlotKind) throws {
    let plots = try BenchmarkPlots.make(document: plotDocument(), kinds: [kind])
    let spec = try object(plots[0])
    let layers = try #require(spec["layer"] as? [[String: Any]])
    let reference = try #require(layers.last)
    let data = try #require(reference["data"] as? [String: Any])
    let values = try #require(data["values"] as? [[String: Any]])
    #expect(values.compactMap { $0["value"] as? Double } == [23.75, 20])
    #expect(values.compactMap { $0["estimator"] as? String } == ["Batch-average mean", "OLS estimate"])

    let rug = layers[layers.count - 2]
    #expect((rug["mark"] as? [String: Any])?["type"] as? String == "tick")
    let ticks = try #require((rug["data"] as? [String: Any])?["values"] as? [[String: Any]])
    let samples = try #require(plotDocument().benchmarks[0].result?.samples)
    #expect(ticks.compactMap { $0["average"] as? Double } == samples.map(\.nanosecondsPerOperation))

    let zeroPlots = try BenchmarkPlots.make(document: plotDocument("zero"), kinds: [.ecdf])
    let zeroSpec = try object(zeroPlots[0])
    let zeroLayers = try #require(zeroSpec["layer"] as? [[String: Any]])
    let zeroData = try #require(zeroLayers.last?["data"] as? [String: Any])
    let zeroValues = try #require(zeroData["values"] as? [[String: Any]])
    #expect(zeroValues.count == 1)
    #expect(zeroValues[0]["estimator"] as? String == "Batch-average mean")
}
