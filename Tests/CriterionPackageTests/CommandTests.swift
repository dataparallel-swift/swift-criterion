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
    try .init(benchmarks: [
        Benchmark("group/add", setup: setup) { $0 + 1 },
        .unsupported("group/gpu", reason: "device unavailable"),
    ])
}

private let quickArguments = [
    "--samples",
    "5",
    "--target-ms",
    "0.001",
    "--resamples",
    "10",
    "--max-iterations",
    "10",
]

@Test @MainActor
func timingEnvironmentInProcessUsesTheCollectionIdentity() async throws {
    let suite = try commandSuite()
    let result = try await TimingCommand.run(suite, arguments: quickArguments + ["--observe-environment"])
    let document = try #require(result.document)
    let observations = try #require(document.timingEnvironment)
    #expect(observations.map(\.identity) == [document.provenance.identity])
    let encoded = try document.json()
    #expect(try JSONDecoder().decode(BenchmarkDocument.self, from: encoded).timingEnvironment == observations)

    var changed = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    changed["timingEnvironment"] = []
    let invalid = try JSONSerialization.data(withJSONObject: changed)
    #expect(throws: BenchmarkDocumentError.self) { try JSONDecoder().decode(BenchmarkDocument.self, from: invalid) }
}

#if os(Linux)
    @Test func linuxEnvironmentResolvesVisibleMountsAndControllerValues() throws {
        let mounts = #"""
        21 20 0:29 /group /sys/fs/cgroup\040visible rw - cgroup2 cgroup rw
        22 20 0:29 /group/job /job rw - cgroup2 cgroup rw
        23 20 0:29 /g /other rw - cgroup2 cgroup rw
        24 20 0:30 / /legacy rw - cgroup cgroup rw
        """#
        #expect(CgroupMount.locations(of: "/group/job", in: mounts) == [
            .init(root: "/group", point: "/sys/fs/cgroup visible", leaf: "/sys/fs/cgroup visible/job"),
            .init(root: "/group/job", point: "/job", leaf: "/job"),
        ])
        #expect(CgroupMount.locations(of: "/group/../elsewhere", in: mounts).isEmpty)
        let finite = try #require(LinuxEnvironmentProbe.quota("250000 100000\n"))
        #expect(finite.quotaMicroseconds?.value == 250_000)
        #expect(finite.periodMicroseconds.value == 100_000)
        #expect(LinuxEnvironmentProbe.quota("max 100000")?.quotaMicroseconds == nil)
        #expect(LinuxEnvironmentProbe.quota("1 0") == nil)
        #expect(LinuxEnvironmentProbe.throttling("usage_usec 8\nnr_throttled 0\nthrottled_usec 0") == .init(
            periods: 0, microseconds: 0
        ))
        #expect(LinuxEnvironmentProbe.throttling("usage_usec 8") == nil)
    }
#endif

@Test func throttlingDeltasRequireTheSameGroupAndMonotoneCounters() {
    func snapshot(leafID: UInt64, leafPeriods: UInt64, ancestorPeriods: UInt64) -> TimingEnvironment.Snapshot {
        let groupCounters = [(leafID, leafPeriods), (10, ancestorPeriods)]
        let groups: [TimingEnvironment.Cgroup.Group] = groupCounters.map { inode, periods in
            .init(
                id: .init(device: 1, inode: inode),
                cpuQuota: .unavailable(reason: "test"),
                throttling: .known(.init(periods: periods, microseconds: periods * 100))
            )
        }
        return .init(linux: .init(
            sampledThreadCPUList: .known("0-3"),
            cgroup: .known(.init(effectiveCPUList: .known("0-3"), groups: groups, ancestorsMayBeHidden: true))
        ))
    }

    let before = snapshot(leafID: 1, leafPeriods: 4, ancestorPeriods: 8)
    let after = snapshot(leafID: 1, leafPeriods: 3, ancestorPeriods: 10)
    let observation = TimingEnvironment(identity: .init(), before: before, after: after)
    #expect(observation.throttlingDeltas.map(\.ancestorDepth) == [1])
    #expect(observation.throttlingDeltas.map(\.periods) == [2])
    #expect(observation.throttlingDeltas.map(\.microseconds) == [200])
    #expect(observation.warnings.contains("Cgroup CPU throttling was observed during collection"))

    let moved = TimingEnvironment(
        identity: .init(), before: before, after: snapshot(leafID: 2, leafPeriods: 9, ancestorPeriods: 10)
    )
    #expect(moved.throttlingDeltas.isEmpty)
    #expect(moved.warnings.contains("The sampled cgroup changed during collection"))
}

@Test @MainActor
func commandRejectsMissingOutputParentBeforeSetup() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let output = directory.appendingPathComponent("run.json")
    var setups = 0
    let suite = try commandSuite {
        setups += 1
        return 7
    }

    await #expect(throws: (any Error).self) {
        try await TimingCommand.run(suite, arguments: quickArguments + ["--output", output.path])
    }
    #expect(setups == 0)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

@Test func commandParserRejectsMalformedAndConflictingOptions() throws {
    for arguments in [
        ["--unknown"],
        ["--only-timing", "--only-memory"],
        ["--only-memory", "--smoke"],
        ["--only-memory", "--samples", "5"],
        ["--only-timing", "--operations", "5"],
        ["--occurrence", "1"],
        ["--force"],
        ["--list", "--force", "--output", "a.json"],
        ["--smoke", "--force", "--output", "a.json"],
        ["--compact", "--detailed"],
        ["--detailed", "--compact"],
        ["--samples"],
        ["--samples", "abc"],
        ["--samples", "-1"],
        ["--target-ms", "nan"],
        ["--target-ms", "1e100"],
        ["--target-ms", "0"],
        ["--seed", "-1"],
        ["--list", "--smoke"],
        ["--list", "--in-process"],
        ["--smoke", "--in-process"],
        ["--smoke", "--output", "a.json"],
        ["--smoke-iterations", "3"],
        ["--resamples", "100", "--bootstrap-attempts", "10"],
        ["--filter", ""],
        ["--output", " "],
    ] {
        #expect(throws: (any Error).self) { try BenchmarkArguments.parse(arguments) }
    }

    #expect(try BenchmarkArguments.parse([]).view == .compact)
    #expect(try BenchmarkArguments.parse(["--compact", "--compact"]).view == .compact)
    #expect(try BenchmarkArguments.parse(["--detailed", "--detailed"]).view == .detailed)

    let parsed = try BenchmarkArguments.parse(
        quickArguments + ["--samples=6", "--seed", "17", "--bootstrap-seed=0x13", "--round-seed", "0X17"]
    )
    #expect(parsed.benchmarkConfiguration.samples == 6 && parsed.benchmarkConfiguration.targetSampleNanoseconds == 1000)
    #expect(
        parsed.benchmarkConfiguration.scheduleSeed == 17
            && parsed.benchmarkConfiguration.statistics.seed == 19
            && parsed.roundSeed == 23
    )
    let shortOptions = try BenchmarkArguments.parse(["--force", "-fo", "a.json", "--output=-h"])
    #expect(shortOptions.overwrite && shortOptions.output == "-h")
    let filters = try BenchmarkArguments.parse(["--filter", "a", "--filter=b"])
    #expect(filters.matches("a/c") && filters.matches("b/c") && !filters.matches("c"))
}

@Test @MainActor func commandListingAndFilteringNeverSetUpUnselectedCases() async throws {
    enum Unexpected: Error { case setup }
    let suite = try commandSuite { throw Unexpected.setup }

    let listing = try await TimingCommand.run(suite, arguments: ["--list"])
    #expect(
        listing.text.contains("group/add [synchronous]")
            && listing.text.contains("unsupported: device unavailable")
    )
    #expect(listing.document == nil)
    let help = try await TimingCommand.run(suite, arguments: ["--samples=40", "--help"])
    #expect(help.text.contains("USAGE: benchmarks") && help.text.contains("--round-seed"))
    let usage = BenchmarkArguments.helpMessage(columns: 80)
    // Help keeps a discussion line intact only if it is shorter than 80 columns.
    #expect(usage.contains(BenchmarkArguments.configuration.discussion))
    await #expect(throws: BenchmarkCommandError.self) {
        try await TimingCommand.run(suite, arguments: ["--samples", "x"])
    }
    let skipped = try await TimingCommand.run(suite, arguments: ["--filter", "gpu", "--smoke"])
    #expect(skipped.text.contains("0 cases, 1 unsupported") && skipped.document == nil)
    await #expect(throws: (any Error).self) {
        try await TimingCommand.run(suite, arguments: ["--filter", "absent", "--list"])
    }
}

@Test @MainActor
func commandFullRunSeparatesMeasurementFromPublication() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("run.json")
    let arguments = quickArguments + ["--output", path.path]

    let result = try await TimingCommand.run(commandSuite(), arguments: arguments)
    let document = try #require(result.document)
    #expect(document.provenance.commandLine == ["timing"] + arguments)
    #expect(document.benchmarks[0].result?.configuration.samples == 5)
    #expect(result.text.contains("ns/op") || result.text.contains("timing unavailable"))
    #expect(result.text.contains("unsupported") && !result.text.contains("JSON:"))
    #expect(result.outputURL == path)
    #expect(!FileManager.default.fileExists(atPath: path.path))
    #expect(try result.publish() == path)
    #expect(try BenchmarkDocument.read(from: path) == document)

    enum Deliberate: Error { case failure }
    var setups = 0
    let throwing = try commandSuite {
        setups += 1
        throw Deliberate.failure
    }
    await #expect(throws: (any Error).self) { try await TimingCommand.run(throwing, arguments: arguments) }
    #expect(setups == 0) // Existing output is rejected before setup.

    let failedPath = directory.appendingPathComponent("failed.json")
    await #expect(throws: (any Error).self) {
        try await TimingCommand.run(throwing, arguments: quickArguments + ["--output", failedPath.path])
    }
    #expect(setups == 1 && !FileManager.default.fileExists(atPath: failedPath.path))
    #expect(try BenchmarkDocument.read(from: path) == document)
}

@Test @MainActor
func commandSmokeUsesExactOperationCountWithoutResults() async throws {
    var calls = 0
    let suite = try BenchmarkSuite(benchmarks: [Benchmark("counter", setup: { 1 }) { value in
        calls += 1
        return value
    }])
    let result = try await TimingCommand.run(suite, arguments: ["--smoke", "--smoke-iterations", "3"])
    #expect(calls == 3 && result.document == nil && result.text.contains("Smoke passed"))
}

@Test @MainActor
func repeatedLabelsAreDisambiguatedWithoutWarnings() async throws {
    var setups = 0
    var closed = 0
    let benchmark = Benchmark("same", setup: {
        setups += 1
        return 1
    }, teardown: { _ in closed += 1 }) { $0 + 1 }

    let suite = try BenchmarkSuite(benchmarks: [benchmark, benchmark])
    let listing = try await TimingCommand.run(suite, arguments: ["--list"])
    #expect(setups == 0 && listing.text.contains("occurrence 1") && listing.text.contains("occurrence 2"))
    #expect(!listing.text.lowercased().contains("warning"))

    let result = try await TimingCommand.run(suite, arguments: quickArguments)
    let doc = try #require(result.document)
    #expect(setups == 2 && closed == 2 && doc.benchmarks[0].id != doc.benchmarks[1].id)
    #expect(result.text.contains("occurrence 1") && result.text.contains("occurrence 2"))
}

@Test @MainActor
func teardownFailureCannotPublishSuccessfulCommandDocument() async throws {
    enum CloseError: Error { case expected }
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("criterion-close-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: path) }
    let benchmark = Benchmark("close", setup: { 1 }, teardown: { _ in throw CloseError.expected }) { $0 }
    await #expect(throws: BenchmarkExecutionError.self) {
        try await TimingCommand.run(
            BenchmarkSuite(benchmarks: [benchmark]),
            arguments: quickArguments + ["--output", path.path]
        )
    }
    #expect(!FileManager.default.fileExists(atPath: path.path))
}

@Test @MainActor
func commandPublicationRaceRecoversCompleteJSONBesideOutput() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("requested.json")
    let original = Data("do not overwrite".utf8)
    let suite = try commandSuite {
        try original.write(to: destination, options: .withoutOverwriting)
        return 7
    }

    let result = try await TimingCommand.run(suite, arguments: quickArguments + ["--output", destination.path])
    let document = try #require(result.document)
    #expect(try Data(contentsOf: destination) == original)
    #expect(throws: BenchmarkPublicationError.self) { try result.publish() }

    var output: [String] = []
    var errors: [String] = []
    let succeeded = TimingCommand.publish(
        result,
        output: { output.append($0) },
        errorOutput: { errors.append($0) }
    )
    #expect(!succeeded && output.isEmpty)
    #expect(errors.first?.contains(destination.path) == true)
    let recovery = directory.appendingPathComponent("requested.partial.json")
    #expect(try BenchmarkDocument.read(from: recovery) == document)
    #expect(errors.last == "Complete benchmark JSON recovered to: \(recovery.path)")
    #expect(try Data(contentsOf: destination) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
}

@Test func recoveryFallsBackWhenSidecarDirectoryDisappears() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let missing = directory.appendingPathComponent("missing", isDirectory: true)
    let destination = missing.appendingPathComponent("run.json")
    let json = Data(#"{"evidence":"complete"}"#.utf8)

    for (temporaryDirectory, savesFile) in [(directory, true), (missing, false)] {
        var errors: [String] = []
        ResultRecovery.write(json, label: "Benchmark bundle JSON", adjacentTo: destination, temporaryDirectory: temporaryDirectory) {
            errors.append($0)
        }
        #expect(errors.first?.contains("recovery file could not be saved beside \(destination.path)") == true)
        if savesFile {
            let prefix = "Benchmark bundle JSON recovered to: "
            let message = try #require(errors.last)
            try #require(message.hasPrefix(prefix))
            let path = String(message.dropFirst(prefix.count))
            let recovery = URL(fileURLWithPath: path)
            #expect(recovery.deletingLastPathComponent().path == directory.path)
            #expect(try Data(contentsOf: recovery) == json)
        } else {
            #expect(Array(errors.suffix(3)) == [
                "----- BEGIN CRITERION RESULT JSON -----",
                String(decoding: json, as: UTF8.self),
                "----- END CRITERION RESULT JSON -----",
            ])
        }
    }
}

@Test @MainActor
func commandPreflightRejectsNondirectoryParentAndCleansSuccessfulProbe() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let parent = directory.appendingPathComponent("file")
    try Data().write(to: parent)
    var setups = 0
    let suite = try commandSuite {
        setups += 1
        return 7
    }

    await #expect(throws: BenchmarkPublicationError.self) {
        try await TimingCommand.run(
            suite,
            arguments: quickArguments + ["--output", parent.appendingPathComponent("out.json").path]
        )
    }
    #expect(setups == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["file"])

    let destination = directory.appendingPathComponent("out.json")
    try BenchmarkDocument.preflightWrite(to: destination)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["file"])

    let measured = try await TimingCommand.run(suite, arguments: quickArguments)
    #expect(try measured.publish() == nil)
}

@Test(arguments: [false, true]) @MainActor
func commandStreamsCompletedUnitsWithFinalReportFormatting(detailed: Bool) async throws {
    var outputs: [String] = []
    var diagnostics: [String] = []
    var completedSetups = 0
    let value = Benchmark("same", setup: {
        completedSetups += 1
        return 7
    }) { $0 + 1 }
    let suite = try BenchmarkSuite(benchmarks: [value, value, .unsupported("gpu", reason: "absent")], comparisons: [
        .init("pair", baseline: value, contenders: [value]),
        .init("unsupported", baseline: value, contenders: [.unsupported("gpu", reason: "absent")]),
    ])

    let result = try await TimingCommand.run(
        suite,
        arguments: quickArguments + [detailed ? "--detailed" : "--compact"],
        output: {
            outputs.append($0)
            // A unit is delivered before any later unit's setup.
            #expect(completedSetups == [1, 2, 2, 4, 5][outputs.count - 1])
        },
        errorOutput: { diagnostics.append($0) }
    )

    #expect(outputs.count == 5)
    #expect(outputs.joined(separator: "\n") == result.text)
    #expect(outputs[0].contains("same [occurrence 1]"))
    #expect(outputs[1].contains("same [occurrence 2]"))
    #expect(outputs[3].contains("pair/same [occurrence 4]"))
    #expect(outputs[3].contains("pair/same [occurrence 5]"))
    #expect(outputs[4].contains("comparison unavailable"))
    let diagnosticPrefix = "warning: within-worker timing diagnostics"
    let buildWarning = TimingCommand.debugWarning(isDebugBuild: BenchmarkRunner.isDebugBuild).map { [$0] } ?? []
    #expect(diagnostics.filter { !$0.hasPrefix(diagnosticPrefix) } == buildWarning + [
        "Running same…",
        "Running same…",
        "Running gpu…",
        "Running pair…",
        "Running unsupported…",
    ])
    #expect(diagnostics.count { $0.hasPrefix(diagnosticPrefix) } <= 1)
}

@Test @MainActor
func commandProgressDoesNotPublishFailedUnits() async throws {
    enum Failure: Error { case setup }
    var output: [String] = []
    var diagnostics: [String] = []
    let suite = try BenchmarkSuite(benchmarks: [
        Benchmark("first") { 7 },
        Benchmark("bad", setup: { () throws -> Int in throw Failure.setup }) { $0 },
        Benchmark("later") { 8 },
    ])
    await #expect(throws: (any Error).self) {
        try await TimingCommand.run(
            suite,
            arguments: quickArguments,
            output: { output.append($0) },
            errorOutput: { diagnostics.append($0) }
        )
    }
    #expect(output.count == 1 && output[0].hasPrefix("first "))
    let buildWarning = TimingCommand.debugWarning(isDebugBuild: BenchmarkRunner.isDebugBuild).map { [$0] } ?? []
    #expect(diagnostics == buildWarning + ["Running first…", "Running bad…"])
}

@Test @MainActor
func commandDebugWarningPolicyPreservesStampedMetadata() async throws {
    #expect(TimingCommand.debugWarning(isDebugBuild: false) == nil)
    #expect(
        TimingCommand.debugWarning(isDebugBuild: true)
            == "warning: Criterion was compiled with DEBUG enabled; benchmark timings may be affected."
    )
    #if DEBUG
        #expect(BenchmarkRunner.isDebugBuild)
    #else
        #expect(!BenchmarkRunner.isDebugBuild)
    #endif

    for arguments in [["--help"], ["--list"], ["--smoke"], quickArguments] {
        var diagnostics: [String] = []
        let result = try await TimingCommand.run(
            commandSuite(),
            arguments: arguments,
            metadata: .init(buildConfiguration: .known("consumer flags")),
            errorOutput: { diagnostics.append($0) }
        )
        let executes = arguments != ["--help"] && arguments != ["--list"]
        #expect(
            diagnostics.count { $0.hasPrefix("warning: Criterion was compiled with DEBUG") }
                == (executes && BenchmarkRunner.isDebugBuild ? 1 : 0)
        )
        if let document = result.document {
            #expect(document.provenance.buildConfiguration == .known("consumer flags"))
        }
    }
}

@Test func commandRecordsCompilerVersionAndExplicitBuildStamp() throws {
    let automatic = try BenchmarkCommandMetadata().provenance(.init(), commandLine: ["Benchmarks"])
    #if compiler(>=6) && compiler(<7) && swift(>=6) && swift(<7)
        let version = try #require(automatic.toolchainSource)
        #expect(version == .compilerRelease || version == .compilerBuild)
        guard case let .known(label) = automatic.toolchain else {
            Issue.record("Swift 6 compiler version was unavailable")
            return
        }
        #expect(label.hasPrefix("Swift 6."))
    #endif
    let build = BenchmarkEvidence.known("Custom Swift build 3e3a8b")
    let stamped = try BenchmarkCommandMetadata(toolchain: build).provenance(.init(), commandLine: ["Benchmarks"])
    #expect(stamped.toolchain == build)
    #expect(stamped.toolchainSource == .buildStamp)
    for provenance in [automatic, stamped] {
        let data = try JSONEncoder().encode(provenance)
        #expect(try JSONDecoder().decode(BenchmarkProvenance.self, from: data) == provenance)
    }

    let unknown = BenchmarkEvidence.unavailable(reason: "compiler identity was not stamped")
    let unrecorded = try BenchmarkCommandMetadata(toolchain: unknown).provenance(.init(), commandLine: ["Benchmarks"])
    #expect(unrecorded.toolchain == unknown && unrecorded.toolchainSource == nil)
    var invalid = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(unrecorded)) as? [String: Any])
    invalid["toolchainSource"] = "buildStamp"
    let data = try JSONSerialization.data(withJSONObject: invalid)
    #expect(throws: BenchmarkDocumentError.invalid("unavailable toolchain cannot have an identification source")) {
        try JSONDecoder().decode(BenchmarkProvenance.self, from: data)
    }
}

@Test func generatedCompilerStampMustAgreeWithCompiledToolchain() throws {
    let compiled = BenchmarkCommandMetadata.compiledToolchain
    let wrongRelease = BenchmarkCommandMetadata.validatedCompilerStamp("Swift version 0.1.0 (swift-0.1.0-RELEASE)")
    guard case let .unavailable(reason) = wrongRelease else {
        Issue.record("Accepted a compiler stamp with a different release")
        return
    }

    guard case let .known(label) = compiled.evidence else {
        #expect(reason.contains("did not record its compiler release"))
        return
    }
    let release = try #require(label.split(separator: " ").dropFirst().first)
    if release.hasPrefix("6.") {
        #expect(reason.contains("disagrees with CriterionCLI's compiler release"))
    }
    if compiled.source == .compilerBuild, release.hasPrefix("6.") {
        let wrongBuild = BenchmarkCommandMetadata.validatedCompilerStamp("Apple Swift version \(release) (swiftlang-0.1)")
        guard case let .unavailable(reason) = wrongBuild else {
            Issue.record("Accepted a compiler stamp with a different build number")
            return
        }
        #expect(reason.contains("disagrees with CriterionCLI's compiler build"))
    }
}

private func commandFixture(_ name: String) throws -> BenchmarkDocument {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try BenchmarkDocument.read(from: url)
}

@Test func compactTimingColumnsAlignAcrossDifferentNamesAndMagnitudes() throws {
    let document = try commandFixture("available")
    let names = ["sum/simple", "sum/complicated-but-fast"]
    let labels = Dictionary(uniqueKeysWithValues: zip(document.benchmarks.map(\.id), names))
    let text = TimingCommand.render(
        benchmarks: Array(document.benchmarks.prefix(2)),
        comparisons: [],
        estimates: [],
        view: .compact,
        nameWidth: names[1].count,
        label: { labels[$0]! }
    )

    let rows = text.components(separatedBy: "\n")
    #expect(rows.count == 2)
    #expect(rows[0] == "sum/simple                   20.000 ns/op (95% CI 20.000–20.000, ±0.0%)")
    #expect(rows[1] == "sum/complicated-but-fast     10.000 ns/op (95% CI 10.000–10.000, ±0.0%)")
    #expect(
        rows[0].range(of: " ns/op")?.lowerBound.utf16Offset(in: rows[0])
            == rows[1].range(of: " ns/op")?.lowerBound.utf16Offset(in: rows[1])
    )
}

@Test func detailedTimingUsesExistingEvidenceAndRetainsComparisons() throws {
    let document = try commandFixture("available")
    let text = TimingCommand.render(document, view: .detailed)
    #expect(text.contains("baseline\n  time          20.000 ns/op (95% CI 20.000–20.000, ±0.0%)"))
    #expect(text.contains("  fit           R² 1.0000; intercept 5.000 ns"))
    #expect(text.contains("  batch ns/op   median 23.750; p10–p90 22.500–25.000"))
    #expect(text.contains("                mean 23.750; std dev 1.443"))
    #expect(text.contains("  collection    4 samples; 2 iteration levels"))
    #expect(text.contains(": contender vs baseline: 1.73× (95% CI 1.67–1.80; 4 rounds), contender 1.73× faster"))
    #expect(!TimingCommand.render(document).contains("batch ns/op"))
}

@Test(arguments: ["zero", "partial-bootstrap"])
func timingViewsKeepUnavailableReasons(variant: String) throws {
    let document = try commandFixture(variant)
    for view in [BenchmarkArguments.View.compact, .detailed] {
        let text = TimingCommand.render(document, view: view)
        if variant == "zero" {
            #expect(text.contains("timing unavailable (nonPositiveSlope)"))
            #expect(text.contains("comparison unavailable"))
            if view == .detailed {
                #expect(text.contains("R² unavailable; intercept 0.000 ns"))
                #expect(text.contains("median 0.000"))
            }
        } else {
            #expect(text.contains("20.000 ns/op (CI unavailable: attemptBudgetExhausted)"))
        }
    }
}

@Test @MainActor
func forcedTimingPublicationPreservesPreviousEvidenceUntilPublish() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("run.json")
    let original = Data("old evidence".utf8)
    try original.write(to: destination)
    let arguments = quickArguments + ["-f", "-o", destination.path]

    enum Failure: Error { case setup }
    await #expect(throws: (any Error).self) {
        try await TimingCommand.run(commandSuite { throw Failure.setup }, arguments: arguments)
    }
    #expect(try Data(contentsOf: destination) == original)

    let result = try await TimingCommand.run(commandSuite(), arguments: arguments)
    #expect(result.overwrite)
    #expect(try Data(contentsOf: destination) == original)
    let reader = try FileHandle(forReadingFrom: destination)
    defer { try? reader.close() }
    #expect(try result.publish() == destination)
    #expect(try BenchmarkDocument.read(from: destination) == result.document)
    #expect(try reader.readToEnd() == original) // Replacement leaves the old inode intact.

    // A destination changed after preflight must fail without touching its contents.
    try FileManager.default.removeItem(at: destination)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    let sentinel = destination.appendingPathComponent("sentinel")
    try original.write(to: sentinel)
    #expect(throws: BenchmarkPublicationError.self) { try result.publish() }
    #expect(try Data(contentsOf: sentinel) == original)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["run.json"])
}

@Test func publicationRejectsSymlinksAndPreservesTargets() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let target = directory.appendingPathComponent("target.json")
    let link = directory.appendingPathComponent("link.json")
    let original = Data("old evidence".utf8)
    try original.write(to: target)
    let document = try BenchmarkDocument.read(
        from: #require(Bundle.module.resourceURL?.appendingPathComponent("Fixtures/available.json"))
    )

    for dangling in [false, true] {
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: dangling ? directory.appendingPathComponent("absent") : target
        )
        for overwrite in [false, true] {
            #expect(throws: BenchmarkPublicationError.self) {
                try BenchmarkDocument.preflightWrite(to: link, overwrite: overwrite)
            }
            #expect(throws: BenchmarkPublicationError.self) { try document.write(to: link, overwrite: overwrite) }
        }
        #expect(try Data(contentsOf: target) == original)
        _ = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        try FileManager.default.removeItem(at: link)
    }

    let fresh = directory.appendingPathComponent("fresh.json")
    try BenchmarkDocument.preflightWrite(to: fresh, overwrite: true)
    try document.write(to: fresh, overwrite: true)
    #expect(try BenchmarkDocument.read(from: fresh) == document)
    #expect(
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["fresh.json", "target.json"]
    )
}
