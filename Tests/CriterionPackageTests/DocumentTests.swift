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

private func fixtureResult(_ name: String, identity: BenchmarkRunIdentity, execution: BenchmarkExecution = .synchronous,
                           zero: Bool = false, offset: UInt64 = 0) throws -> BenchmarkResult
{
    let config = try BenchmarkConfiguration(samples: 4, targetSampleNanoseconds: 1, batchMultipliers: [1, 2],
                                            warmupIterations: 0, statistics: .init(resamples: 30, maximumAttempts: 300))
    let calibration = try MeasurementEngine.calibrate(configuration: config) {
        try .init(iterations: $0, elapsedNanoseconds: 10)
    }
    let multipliers = MeasurementEngine.schedule(config)
    let samples = try multipliers.enumerated().map { index, count in
        try BatchObservation(iterations: count, elapsedNanoseconds: zero ? 0 : UInt64((index + 1) * 10 * count) + offset)
    }
    return try MeasurementEngine.finish(name: name, identity: identity, execution: execution, configuration: config,
                                        calibration: calibration, multipliers: multipliers, samples: samples)
}

private func provenance(_ identity: BenchmarkRunIdentity) throws -> BenchmarkProvenance {
    try .init(identity: identity, operatingSystem: "test Linux", architecture: "aarch64", logicalProcessorCount: 4,
              toolchain: .known("Swift 6.3.3"), buildConfiguration: .known("release"),
              sources: [.init(identifier: "criterion", revision: .unavailable(reason: "fixture"), dirty: nil)], commandLine: ["bench"])
}

private func contract(_ execution: BenchmarkExecution = .synchronous, scope: BenchmarkMutationScope = .immutable) throws -> BenchmarkContract {
    try .init(workloadID: "array.sum/v1", operation: "sum one array of 1000 elements", execution: execution, mutationScope: scope)
}

private func document(paired: Bool = true, zero: Bool = false, independent: Bool = false,
                      asynchronous: Bool = false, scope: BenchmarkMutationScope = .immutable) throws -> BenchmarkDocument
{
    let identity = BenchmarkRunIdentity()
    let base = try fixtureResult("base", identity: identity, zero: zero)
    let execution: BenchmarkExecution = asynchronous ? .asynchronous : .synchronous
    let other = try fixtureResult("other", identity: independent ? .init() : identity, execution: execution, offset: 10)
    let records = try [BenchmarkCaseRecord(result: base, contract: contract(scope: scope)),
                       BenchmarkCaseRecord(result: other, contract: contract(execution, scope: scope)),
                       BenchmarkCaseRecord(unsupported: "unsupported", contract: contract(), reason: "missing backend")]
    if !paired {
        return try .sequential(provenance: provenance(identity), cases: records)
    }
    let rounds = base.samples.indices.map { index in
        BenchmarkComparisonRound(multiplier: base.batchMultipliers[index], executionOrder:
            (index.isMultiple(of: 2) ? ["base", "other"] : ["other", "base"]).map { .init(caseName: $0, sampleIndex: index) })
    }
    return try .init(provenance: provenance(identity), cases: records, executionOrder: rounds.flatMap(\.executionOrder),
                     comparisons: [.init(name: "algorithm", baseline: "base", contenders: ["other"], rounds: rounds)])
}

private func mutate(_ document: BenchmarkDocument, _ body: (inout [String: Any]) throws -> Void) throws -> Data {
    var value = try #require(JSONSerialization.jsonObject(with: document.json()) as? [String: Any])
    try body(&value)
    return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
}

@Test func documentsRoundTripRawEvidenceAndExplicitOutcomes() throws {
    for paired in [true, false] {
        let original = try document(paired: paired)
        let decoded = try JSONDecoder().decode(BenchmarkDocument.self, from: original.json())
        #expect(decoded == original)
        #expect(decoded.method.timeUnit == "nanoseconds")
        #expect(decoded.cases[0].contract.operation == "sum one array of 1000 elements")
        #expect(decoded.cases[0].result?.samples.count == 4)
        #expect(decoded.comparisonEstimates.count == (paired ? 1 : 0))
    }
}

@Test func pairedEstimatorUsesMedianOfRoundRatiosAndRetainsUnavailable() throws {
    let doc = try document()
    let a = try #require(doc.cases[0].result)
    let b = try #require(doc.cases[1].result)
    let ratios = zip(a.samples, b.samples).map { $0.nanosecondsPerOperation / $1.nanosecondsPerOperation }.sorted()
    guard case let .available(median, lower, upper, rounds, resamples) = doc.comparisonEstimates[0].estimate else {
        Issue.record("expected available ratio"); return
    }
    #expect(median == BenchmarkStatistics.percentile(ratios, 0.5))
    #expect(lower <= median && upper >= median && rounds == 4 && resamples == 30)
    #expect(try median != #require(a.statistics.regression.fit?.slopeNanoseconds) / #require(b.statistics.regression.fit?.slopeNanoseconds))
    let unavailable = try document(zero: true)
    guard case .unavailable = unavailable.comparisonEstimates[0].estimate else {
        Issue.record("zero times must not be discarded"); return
    }
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: unavailable.json()) == unavailable)
}

@Test func comparisonRejectsIndependentRunsModesAndImplicitContracts() throws {
    #expect(throws: (any Error).self) { try document(independent: true) }
    #expect(throws: (any Error).self) { try document(asynchronous: true) }
    #expect(throws: (any Error).self) { try document(scope: .unspecified) }
    let doc = try document()
    let sequential = try BenchmarkDocument.sequential(provenance: doc.provenance, cases: doc.cases)
    #expect(sequential.comparisons.isEmpty)
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: doc.provenance, cases: doc.cases,
                              executionOrder: sequential.executionOrder, comparisons: doc.comparisons)
    }
    let badRound = BenchmarkComparisonRound(multiplier: 999, executionOrder: doc.comparisons[0].rounds[0].executionOrder)
    let bad = BenchmarkComparison(name: "bad", baseline: "base", contenders: ["other"], rounds: [badRound] + doc.comparisons[0].rounds.dropFirst())
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: doc.provenance, cases: doc.cases, executionOrder: doc.executionOrder, comparisons: [bad])
    }
}

@Test func documentRejectsUnsupportedSchemaUnitsAndMissingEvidence() throws {
    let doc = try document()
    let unknown = Data(#"{"schemaVersion": 99}"#.utf8)
    #expect(throws: BenchmarkDocumentError.unsupportedVersion(99)) {
        try JSONDecoder().decode(BenchmarkDocument.self, from: unknown)
    }
    for key in ["provenance", "method", "executionOrder", "cases", "comparisons", "comparisonEstimates"] {
        let data = try mutate(doc) { $0.removeValue(forKey: key) }
        #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: data) }
    }
    let units = try mutate(doc) {
        var method = $0["method"] as! [String: Any]; method["timeUnit"] = "seconds"; $0["method"] = method
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: units) }
    let missingSource = try mutate(doc) {
        var p = $0["provenance"] as! [String: Any]; p["sources"] = []; $0["provenance"] = p
    }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: missingSource) }
}

@Test func documentRejectsAlteredCalibrationSchedulesAndDerivedValues() throws {
    let doc = try document()
    let result = try #require(doc.cases[0].result)
    let encoder = JSONEncoder()
    for path in ["statistics", "calibration", "batchMultipliers", "samples"] {
        var raw = try #require(JSONSerialization.jsonObject(with: encoder.encode(result)) as? [String: Any])
        switch path {
        case "statistics":
            var stats = try #require(raw[path] as? [String: Any])
            var descriptive = try #require(stats["descriptive"] as? [String: Any])
            descriptive["mean"] = 999_999; stats["descriptive"] = descriptive; raw[path] = stats
        case "calibration":
            var calibration = try #require(raw[path] as? [String: Any]); calibration["baseIterations"] = 999; raw[path] = calibration
        case "batchMultipliers": raw[path] = [2, 2, 2, 2]
        default: raw[path] = []
        }
        let data = try JSONSerialization.data(withJSONObject: raw)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkResult.self, from: data) }
    }
    let duplicateOrder = doc.executionOrder + [doc.executionOrder[0]]
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: doc.provenance, cases: doc.cases, executionOrder: duplicateOrder)
    }
}

@Test func persistencePublishesCompleteFileAndRefusesReplacement() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let destination = folder.appendingPathComponent("result.json")
    let doc = try document()
    try doc.write(to: destination)
    #expect(try BenchmarkDocument.read(from: destination) == doc)
    let contents = try Data(contentsOf: destination)
    #expect(throws: (any Error).self) { try doc.write(to: destination) }
    #expect(try Data(contentsOf: destination) == contents)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["result.json"])
}

@Test func suiteIdentityIsSharedButDirectCallsAreIndependent() throws {
    let config = try BenchmarkConfiguration(samples: 2, targetSampleNanoseconds: 1, batchMultipliers: [1, 2],
                                            statistics: .init(resamples: 2))
    let results = try BenchmarkRunner.run([Benchmark("a", setup: { 1 }) { $0 }, Benchmark("b", setup: { 2 }) { $0 }], configuration: config)
    #expect(results[0].identity == results[1].identity)
    let direct = try BenchmarkRunner.measure("c", configuration: config, setup: { 3 }) { $0 }
    #expect(direct.identity.runID != results[0].identity.runID)
    #expect(direct.identity.processID == results[0].identity.processID)
}

@Test func decodingRejectsTamperedIntervalsRoundsAndComparisonEstimates() throws {
    let doc = try document()
    let record = try #require(doc.cases[0].result)
    let altered = BenchmarkResult(name: record.name, identity: record.identity, execution: record.execution,
                                  configuration: record.configuration, calibration: record.calibration,
                                  batchMultipliers: record.batchMultipliers, samples: record.samples,
                                  statistics: .init(descriptive: record.statistics.descriptive, regression: record.statistics.regression,
                                                    slopeBootstrap: .unavailable(.attemptBudgetExhausted,
                                                                                 diagnostics: .init(requested: 30, accepted: 0, attempted: 0))))
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(BenchmarkResult.self, from: JSONEncoder().encode(altered))
    }
    let missingEstimates = try mutate(doc) { $0["comparisonEstimates"] = [] }
    #expect(throws: (any Error).self) { try JSONDecoder().decode(BenchmarkDocument.self, from: missingEstimates) }
    let comparison = doc.comparisons[0]
    let duplicateID = BenchmarkComparisonRound(id: comparison.rounds[0].id, multiplier: comparison.rounds[1].multiplier,
                                               executionOrder: comparison.rounds[1].executionOrder)
    let rounds = [comparison.rounds[0], duplicateID] + comparison.rounds.dropFirst(2)
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: doc.provenance, cases: doc.cases, executionOrder: doc.executionOrder,
                              comparisons: [.init(name: "duplicate", baseline: "base", contenders: ["other"], rounds: rounds)])
    }
    let reversed = BenchmarkComparisonRound(multiplier: comparison.rounds[0].multiplier,
                                            executionOrder: comparison.rounds[0].executionOrder.reversed())
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: doc.provenance, cases: doc.cases, executionOrder: doc.executionOrder,
                              comparisons: [.init(name: "order", baseline: "base", contenders: ["other"],
                                                  rounds: [reversed] + comparison.rounds.dropFirst())])
    }
}

@Test func comparisonRejectsDifferentConfigurationEvenWithMatchingWorkload() throws {
    let doc = try document()
    let original = try #require(doc.cases[1].result)
    let configuration = try BenchmarkConfiguration(samples: 4, targetSampleNanoseconds: 2, batchMultipliers: [1, 2],
                                                   warmupIterations: 0, statistics: .init(resamples: 30, maximumAttempts: 300))
    let different = try MeasurementEngine.collect(name: original.name, configuration: configuration, identity: doc.provenance.identity,
                                                  warmup: { _ in }) { try .init(iterations: $0, elapsedNanoseconds: UInt64($0 * 10)) }
    let records = try [doc.cases[0], BenchmarkCaseRecord(result: different, contract: doc.cases[1].contract)]
    #expect(throws: (any Error).self) {
        try BenchmarkDocument(provenance: doc.provenance, cases: records, executionOrder: doc.executionOrder, comparisons: doc.comparisons)
    }
}

@Test func asynchronousDocumentsKeepExecutionBoundariesAndCommonRunIdentity() async throws {
    let config = try BenchmarkConfiguration(samples: 2, targetSampleNanoseconds: 1, batchMultipliers: [1, 2],
                                            statistics: .init(resamples: 2))
    let results = try await BenchmarkRunner.runAsync([
        Benchmark("sync", setup: { 1 }) { $0 },
        Benchmark("async", setup: { 2 }) { value in await Task.yield(); return value },
    ], configuration: config)
    #expect(results[0].identity == results[1].identity)
    let records = try results.map { try BenchmarkCaseRecord(result: $0, contract: contract($0.execution)) }
    let original = try BenchmarkDocument.sequential(provenance: provenance(results[0].identity), cases: records)
    let restored = try JSONDecoder().decode(BenchmarkDocument.self, from: original.json())
    #expect(restored == original)
    #expect(restored.cases.compactMap { $0.result?.execution } == [.synchronous, .asynchronous])
}
