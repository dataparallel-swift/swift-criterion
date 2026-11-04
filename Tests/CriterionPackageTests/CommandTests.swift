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

import Criterion
@testable import CriterionCLI
import Foundation
import Testing

private func commandSuite(_ setup: @escaping () throws -> Int = { 7 }) throws -> BenchmarkSuite {
    let contract = try BenchmarkContract(workloadID: "integer", operation: "one addition", execution: .synchronous, mutationScope: .immutable)
    return try .init(cases: [BenchmarkCase(Benchmark("group/add", setup: setup) { $0 + 1 }, contract: contract),
                             .init(unsupported: "group/gpu", contract: contract, reason: "device unavailable")])
}

private let quickArguments = ["--samples", "5", "--target-ms", "0.001", "--resamples", "10", "--max-iterations", "10"]

@Test func commandParserRejectsMalformedAndConflictingOptions() throws {
    for arguments in [["--unknown"], ["--samples"], ["--samples", "abc"], ["--samples", "-1"],
                      ["--target-ms", "nan"], ["--target-ms", "1e100"], ["--target-ms", "0"],
                      ["--seed", "-1"], ["--samples", "5", "--samples", "6"], ["--list", "--smoke"],
                      ["--smoke", "--output", "a.json"], ["--smoke-iterations", "3"],
                      ["--resamples", "100", "--bootstrap-attempts", "10"], ["--filter", ""], ["--output", " "]]
    {
        #expect(throws: (any Error).self) { try BenchmarkArguments(arguments) }
    }
    let parsed = try BenchmarkArguments(quickArguments + ["--seed", "17", "--bootstrap-seed", "19", "--round-seed", "23"])
    #expect(parsed.configuration.samples == 5 && parsed.configuration.targetSampleNanoseconds == 1000)
    #expect(parsed.configuration.scheduleSeed == 17 && parsed.configuration.statistics.seed == 19 && parsed.comparisonSeed == 23)
    #expect(try BenchmarkArguments(["--filter", "a", "--filter", "b"]).matches("b/c"))
}

@Test @MainActor func commandListingAndFilteringNeverSetUpUnselectedCases() async throws {
    enum Unexpected: Error { case setup }
    let suite = try commandSuite { throw Unexpected.setup }
    let listing = try await BenchmarkCommand.run(suite, arguments: ["--list"])
    #expect(listing.text.contains("group/add [synchronous]") && listing.text.contains("unsupported: device unavailable"))
    #expect(listing.document == nil)
    let help = try await BenchmarkCommand.run(suite, arguments: ["--help"])
    #expect(help.text.contains("--round-seed"))
    let skipped = try await BenchmarkCommand.run(suite, arguments: ["--filter", "gpu", "--smoke"])
    #expect(skipped.text.contains("0 cases, 1 unsupported") && skipped.document == nil)
    await #expect(throws: (any Error).self) { try await BenchmarkCommand.run(suite, arguments: ["--filter", "absent", "--list"]) }
}

@Test @MainActor func commandFullRunRecordsEffectiveSettingsAndPublishesOnlyOnSuccess() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("run.json")
    let arguments = quickArguments + ["--output", path.path]
    let result = try await BenchmarkCommand.run(commandSuite(), arguments: arguments, executableName: "my-bench")
    let document = try #require(result.document)
    #expect(document.provenance.commandLine == ["my-bench"] + arguments)
    #expect(document.cases[0].result?.configuration.samples == 5)
    #expect(result.text.contains("ns/op") || result.text.contains("timing unavailable"))
    #expect(result.text.contains("unsupported") && result.text.contains("JSON:"))
    #expect(try BenchmarkDocument.read(from: path) == document)
    enum Deliberate: Error { case failure }
    var setups = 0
    let throwing = try commandSuite { setups += 1; throw Deliberate.failure }
    await #expect(throws: (any Error).self) { try await BenchmarkCommand.run(throwing, arguments: arguments) }
    #expect(setups == 0) // Existing output is rejected before setup.
    let failedPath = directory.appendingPathComponent("failed.json")
    await #expect(throws: (any Error).self) {
        try await BenchmarkCommand.run(throwing, arguments: quickArguments + ["--output", failedPath.path])
    }
    #expect(setups == 1 && !FileManager.default.fileExists(atPath: failedPath.path))
    #expect(try BenchmarkDocument.read(from: path) == document)
}

@Test @MainActor func commandSmokeUsesExactOperationCountWithoutResults() async throws {
    var calls = 0
    let contract = try BenchmarkContract(workloadID: "counter", operation: "one increment", execution: .synchronous)
    let suite = try BenchmarkSuite(cases: [.init(Benchmark("counter", setup: { 1 }) { value in calls += 1; return value }, contract: contract)])
    let result = try await BenchmarkCommand.run(suite, arguments: ["--smoke", "--smoke-iterations", "3"])
    #expect(calls == 3 && result.document == nil && result.text.contains("Smoke passed"))
}
