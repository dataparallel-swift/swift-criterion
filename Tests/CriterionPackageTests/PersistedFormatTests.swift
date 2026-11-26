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

import CoreFoundation
@testable import Criterion
@testable import CriterionTimingCommand
import Foundation
import Testing

private let goldenNames = ["available", "zero", "partial-bootstrap"]

private func fixedID(_ index: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))!
}

/// No clock, process metadata or generated UUID enters this fixture builder.
/// Regeneration is explicit; ordinary tests only read the committed documents.
private func goldenDocument(_ variant: String, fullWidth: Bool = false) throws -> BenchmarkDocument {
    let identity = try JSONDecoder().decode(BenchmarkRunIdentity.self, from: Data("""
    {"runID":"\(fixedID(1))","processID":"\(fixedID(2))","startedAtUnixSeconds":1700000000.25}
    """.utf8))
    let partial = variant == "partial-bootstrap"
    let configuration = try BenchmarkConfiguration(
        samples: partial ? 2 : 4,
        targetSampleNanoseconds: fullWidth ? .max : 1,
        batchMultipliers: [1, 2],
        warmupIterations: 0,
        maximumCalibrationBatches: 3,
        maximumIterationsPerBatch: 16,
        scheduleSeed: .max,
        statistics: .init(resamples: 16, maximumAttempts: partial ? 16 : 160, seed: .max)
    )
    let calibration = try MeasurementEngine.calibrate(configuration: configuration) {
        try .init(iterations: $0, elapsedNanoseconds: fullWidth ? .max : 10)
    }
    let multipliers = MeasurementEngine.schedule(configuration)

    func result(_ index: Int) throws -> BenchmarkResult {
        let samples = try multipliers.map { multiplier in
            try BatchObservation(
                iterations: multiplier,
                elapsedNanoseconds: variant == "zero" ? 0 : UInt64(multiplier * (index == 0 ? 20 : 10) + 5)
            )
        }

        return try MeasurementEngine.finish(
            id: fixedID(10 + index),
            name: index == 0 ? "baseline" : "contender",
            description: "One synthetic operation",
            identity: identity,
            execution: index == 0 ? .synchronous : .asynchronous,
            firstBatch: .init(thread: index == 0 ? .main : .secondary, processThreadCount: index == 0 ? 1 : 3),
            configuration: configuration,
            calibration: calibration,
            multipliers: multipliers,
            samples: samples
        )
    }

    let records = try [
        BenchmarkRecord(result: result(0)),
        BenchmarkRecord(result: result(1)),
        BenchmarkRecord(id: fixedID(12), unsupported: "GPU", reason: "fixture has no GPU"),
    ]
    var random = BenchmarkRandom(seed: .max)
    let rounds = multipliers.enumerated().map { index, multiplier in
        var order = [0, 1].map { BenchmarkExecutionReference(benchmarkID: fixedID(10 + $0), sampleIndex: index) }
        random.shuffle(&order)
        return BenchmarkComparisonRound(id: fixedID(30 + index), multiplier: multiplier, executionOrder: order)
    }

    return try BenchmarkDocument(
        provenance: .init(
            identity: identity,
            operatingSystem: "synthetic Linux",
            architecture: "aarch64",
            logicalProcessorCount: 4,
            processorModel: .known("synthetic processor"),
            toolchain: .known("synthetic Swift 6.3"),
            buildConfiguration: .known("release"),
            sources: [
                .init(identifier: "criterion", revision: .unavailable(reason: "synthetic fixture"), dirty: nil),
                .init(identifier: "consumer", revision: .known("fixed-revision"), dirty: false),
            ],
            commandLine: ["fixture", "--seed", "0xffffffffffffffff"],
            environment: ["FIXTURE": variant]
        ),
        benchmarks: records,
        executionOrder: rounds.flatMap(\.executionOrder),
        comparisons: [.init(
            id: fixedID(20),
            name: "synthetic comparison",
            description: "Baseline over contender",
            baselineID: fixedID(10),
            contenderIDs: [fixedID(11)],
            rounds: rounds,
            ordering: .shuffledRoundsV1(seed: .max)
        )]
    )
}

private func assertPortableJSON(_ value: Any) {
    if let object = value as? [String: Any] {
        #expect(!object.keys.contains("_0"))
        for child in object.values {
            assertPortableJSON(child)
        }
    } else if let array = value as? [Any] {
        for child in array {
            assertPortableJSON(child)
        }
    } else if let number = value as? NSNumber {
        // Floating estimates are intentionally binary64. Integer evidence must
        // be safe to copy through JSON tools using that representation too.
        let type = String(cString: number.objCType)
        if type != "d" && type != "f" {
            #expect(abs(number.doubleValue) <= Double((1 << 53) - 1))
        }
    }
}

@Test func goldenDocumentsPinSchemaOne() throws {
    for name in goldenNames {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        let original = try Data(contentsOf: url)
        let document = try JSONDecoder().decode(BenchmarkDocument.self, from: original)
        let before = try #require(JSONSerialization.jsonObject(with: original) as? NSDictionary)
        let after = try #require(JSONSerialization.jsonObject(with: document.json()) as? NSDictionary)
        #expect(before == after)
        assertPortableJSON(before)

        let result = try #require(document.benchmarks[0].result)
        switch name {
        case "available":
            guard case .available = result.statistics.slopeBootstrap else {
                Issue.record("expected complete interval")
                continue
            }
            guard case .available = document.comparisonEstimates[0].estimate else {
                Issue.record("expected comparison interval")
                continue
            }
        case "zero":
            guard case .unavailable(.nonPositiveSlope, _) = result.statistics.regression,
                  case .unavailable(.regressionUnavailable, _) = result.statistics.slopeBootstrap,
                  case .unavailable = document.comparisonEstimates[0].estimate
            else {
                Issue.record("expected unavailable estimates")
                continue
            }
        default:
            guard case let .unavailable(.attemptBudgetExhausted, diagnostics) = result.statistics.slopeBootstrap else {
                Issue.record("expected exhausted bootstrap")
                continue
            }
            #expect(diagnostics.accepted > 0 && diagnostics.accepted < diagnostics.requested)
            #expect(diagnostics.attempted == 16)
        }
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["CRITERION_REGENERATE_FIXTURES"] == "1"))
func regenerateGoldenDocuments() throws {
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
    for name in goldenNames {
        var data = try goldenDocument(name).json()
        data.append(0x0A)
        try data.write(to: directory.appendingPathComponent(name + ".json"))
    }
}

@Test func fullWidthIntegersPersistExactlyAsDecimalStrings() throws {
    let document = try goldenDocument("available", fullWidth: true)
    let data = try document.json()
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: data) == document)

    let raw = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    assertPortableJSON(raw)
    let rows = try #require(raw["benchmarks"] as? [[String: Any]])
    let outcome = try #require(rows[0]["outcome"] as? [String: Any])
    let result = try #require(outcome["result"] as? [String: Any])
    let config = try #require(result["configuration"] as? [String: Any])
    let calibration = try #require(result["calibration"] as? [String: Any])
    let observations = try #require(calibration["observations"] as? [[String: Any]])
    #expect(config["scheduleSeed"] as? String == String(UInt64.max))
    #expect(config["targetSampleNanoseconds"] as? String == String(UInt64.max))
    #expect(calibration["targetNanoseconds"] as? String == String(UInt64.max / 2))
    #expect(observations[0]["elapsedNanoseconds"] as? String == String(UInt64.max))

    // A parse/rewrite by a binary64-based JSON tool cannot alter these strings.
    func usingBinary64Numbers(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            return object.mapValues(usingBinary64Numbers)
        }
        if let array = value as? [Any] {
            return array.map(usingBinary64Numbers)
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue
        }
        return value
    }

    // Convert numeric values to Double while preserving Boolean fields, modelling
    // the parse/stringify number representation used by JavaScript.
    let rewritten = try JSONSerialization.data(withJSONObject: usingBinary64Numbers(raw))
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: rewritten) == document)
}

@Test func decimalIntegerDecodingRejectsNoncanonicalAndNumericValues() throws {
    for value in [
        #""01""#,
        #""+1""#,
        #""-1""#,
        #""0x10""#,
        #""1.0""#,
        #"" 1""#,
        #""18446744073709551616""#,
        "1",
        "null",
    ] {
        let data = Data("{\"iterations\":1,\"elapsedNanoseconds\":\(value)}".utf8)
        #expect(throws: (any Error).self) { try JSONDecoder().decode(BatchObservation.self, from: data) }
    }

    for value: UInt64 in [0, 1, 1 << 53, .max] {
        let sample = try BatchObservation(iterations: 1, elapsedNanoseconds: value)
        #expect(try JSONDecoder().decode(BatchObservation.self, from: JSONEncoder().encode(sample)) == sample)
    }
}

@Test func seedFlagsAcceptDecimalAndPrefixedHexadecimal() throws {
    let valid: [(String, UInt64)] = [
        ("0x0", 0),
        ("18446744073709551615", .max),
        ("0xffffffffffffffff", .max),
        ("0XFFFFFFFFFFFFFFFF", .max),
    ]
    for (spelling, expected) in valid {
        let arguments = try BenchmarkArguments.parse(
            ["--seed", spelling, "--bootstrap-seed", spelling, "--round-seed", spelling]
        )
        #expect(arguments.benchmarkConfiguration.scheduleSeed == expected)
        #expect(arguments.benchmarkConfiguration.statistics.seed == expected)
        #expect(arguments.roundSeed == expected)
    }

    for flag in ["--seed", "--bootstrap-seed", "--round-seed"] {
        for spelling in [
            "0x",
            "0xg",
            "0x-1",
            "0x+1",
            "0x10000000000000000",
            "18446744073709551616",
            "-1",
            "+1",
            "1_000",
            " 1",
        ] {
            #expect(throws: (any Error).self) { try BenchmarkArguments.parse([flag, spelling]) }
        }
    }
}

@Test func integerCountBoundariesAreSafeForJSON() throws {
    let maximum = (1 << 53) - 1
    let config = try BenchmarkConfiguration(
        samples: maximum,
        maximumCalibrationBatches: maximum,
        maximumIterationsPerBatch: maximum
    )
    let statistics = try StatisticsConfiguration(resamples: maximum, maximumAttempts: maximum)
    try assertPortableJSON(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)))
    try assertPortableJSON(JSONSerialization.jsonObject(with: JSONEncoder().encode(statistics)))

    let document = try goldenDocument("available")
    var provenance = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(document.provenance)) as? [String: Any]
    )
    provenance["logicalProcessorCount"] = maximum
    let decoded = try JSONDecoder().decode(
        BenchmarkProvenance.self,
        from: JSONSerialization.data(withJSONObject: provenance)
    )
    #expect(decoded.logicalProcessorCount == maximum)

    for count in [1 << 53, Int.max] {
        provenance["logicalProcessorCount"] = count
        #expect(throws: BenchmarkDocumentError.self) {
            try JSONDecoder().decode(BenchmarkProvenance.self, from: JSONSerialization.data(withJSONObject: provenance))
        }
        #expect(throws: BenchmarkError.self) { try BenchmarkConfiguration(samples: count) }
        #expect(throws: BenchmarkError.self) { try BenchmarkConfiguration(maximumCalibrationBatches: count) }
        #expect(throws: BenchmarkError.self) { try BenchmarkConfiguration(maximumIterationsPerBatch: count) }
        #expect(throws: BenchmarkError.self) { try StatisticsConfiguration(resamples: count, maximumAttempts: count) }
        #expect(throws: BenchmarkError.self) { try StatisticsConfiguration(maximumAttempts: count) }
        #expect(throws: BenchmarkError.self) { try BatchObservation(iterations: count, elapsedNanoseconds: 0) }
    }
}

@Test func taggedEnumsRejectUnknownTagsAndMissingPayloads() throws {
    let decoders: [(String, (Data) throws -> Void)] = [
        ("status", { _ = try JSONDecoder().decode(BenchmarkRecord.Outcome.self, from: $0) }),
        ("status", { _ = try JSONDecoder().decode(RegressionAnalysis.self, from: $0) }),
        ("status", { _ = try JSONDecoder().decode(SlopeBootstrap.self, from: $0) }),
        ("status", { _ = try JSONDecoder().decode(BenchmarkComparisonEstimate.Estimate.self, from: $0) }),
        ("algorithm", { _ = try JSONDecoder().decode(BenchmarkComparisonOrdering.self, from: $0) }),
    ]
    for (tag, decode) in decoders {
        let unknown = Data("{\"\(tag)\":\"unknown\"}".utf8)
        #expect(throws: BenchmarkDocumentError.self) { try decode(unknown) }
        for text in ["{}", #"{"available":{"_0":{}}}"#] {
            #expect(throws: DecodingError.self) { try decode(Data(text.utf8)) }
        }
    }

    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(BenchmarkRecord.Outcome.self, from: Data(#"{"status":"measured"}"#.utf8))
    }
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(RegressionAnalysis.self, from: Data(#"{"status":"available"}"#.utf8))
    }
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(
            SlopeBootstrap.self,
            from: Data(#"{"status":"unavailable","reason":"attemptBudgetExhausted"}"#.utf8)
        )
    }
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(BenchmarkComparisonEstimate.Estimate.self, from: Data(#"{"status":"available"}"#.utf8))
    }
    #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(
            BenchmarkComparisonOrdering.self,
            from: Data(#"{"algorithm":"shuffledRoundsV1","seed":1}"#.utf8)
        )
    }
}
