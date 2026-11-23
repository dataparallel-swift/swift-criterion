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
import Foundation
import Testing

@Test
func libraryProductsCanBeConsumedByAStandaloneExecutable() throws {
    let testsDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let fixture = testsDirectory.appendingPathComponent("Fixtures/PackageConsumer")
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("criterion-consumer-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }

    // Build as an independent client, rather than importing package-internal
    // targets with @testable. A private scratch path avoids the outer test
    // process's SwiftPM build lock and works on Linux and native macOS.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
        "swift",
        "run",
        "--package-path",
        fixture.path,
        "--configuration",
        "release",
        "--scratch-path",
        scratch.path,
        "PackageConsumer",
    ]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)

    try #require(process.terminationStatus == 0, "Consumer build/run failed:\n\(output)")
    #expect(output.contains("Criterion and CriterionTimingCLI imported successfully"))

    try verifyCommandConsumer(fixture: fixture, scratch: scratch)
}

private func invoke(
    _ arguments: [String],
    environment: [String: String] = [:]
) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, supplied in supplied }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe

    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// Capture the actual executable's channels independently. File-backed stderr
/// cannot fill a pipe while the parent drains stdout.
private func invokeStreamingCommand(
    _ arguments: [String],
    scratch: URL
) throws -> (status: Int32, output: String, diagnostics: String) {
    let errorURL = scratch.appendingPathComponent("stderr.txt")
    try Data().write(to: errorURL)
    let errors = try FileHandle(forWritingTo: errorURL)
    defer { try? errors.close() }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = errors

    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return try (
        process.terminationStatus,
        String(decoding: data, as: UTF8.self),
        String(contentsOf: errorURL, encoding: .utf8)
    )
}

private func verifyCommandConsumer(fixture: URL, scratch: URL) throws {
    let build = [
        "swift",
        "build",
        "--package-path",
        fixture.path,
        "--configuration",
        "release",
        "--scratch-path",
        scratch.path,
    ]
    let compiled = try invoke(build + ["--product", "CommandConsumer"])
    try #require(compiled.status == 0, "Command consumer build failed: \(compiled.output)")
    let bin = try invoke(build + ["--show-bin-path"])
    let executable = bin.output.trimmingCharacters(in: .whitespacesAndNewlines) + "/CommandConsumer"

    let listed = try invoke([executable, "--list"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(listed.status == 0 && listed.output.contains("gpu [unsupported:"))
    let help = try invoke([executable, "--samples=40", "-h"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(help.status == 0 && help.output.contains("USAGE: CommandConsumer") && help.output.contains("--target-ms"))
    let completion = try invoke(
        [executable, "--generate-completion-script=zsh"],
        environment: ["CRITERION_FORBID_SETUP": "1"]
    )
    #expect(completion.status == 0 && completion.output.hasPrefix("#compdef CommandConsumer\n"))
    let filtered = try invoke([executable, "--filter", "gpu", "--smoke"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(filtered.status == 0 && filtered.output.contains("0 cases, 1 unsupported"))
    let invalid = try invoke([executable, "--invalid"])
    #expect(invalid.status == 64 && invalid.output.contains("Unknown option") && invalid.output.contains("Usage:"))
    let invalidSamples = try invoke([executable, "--samples", "3"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(invalidSamples.status == 64)
    #expect(invalidSamples.output.contains("Error: --samples (3) must be at least the number of batch multipliers (5)"))
    #expect(
        !invalidSamples.output.contains("invalidConfiguration(")
            && !invalidSamples.output.contains("setup must not run")
    )

    let arguments = ["--samples", "5", "--target-ms", "0.001", "--resamples", "10", "--max-iterations", "10"]
    let output = scratch.appendingPathComponent("success.json")
    let measured = try invokeStreamingCommand([executable] + arguments + ["--output", output.path], scratch: scratch)
    try #require(measured.status == 0, "Command failed: \(measured.output)")
    let lines = measured.output.split(separator: "\n")
    #expect(lines.filter { $0.hasPrefix("first ") }.count == 1)
    #expect(lines.filter { $0.hasPrefix("later ") }.count == 1)
    #expect(lines.filter { $0.hasPrefix("gpu ") && $0.contains("unsupported: ") }.count == 1)
    #expect(lines.last == "JSON: \(output.path)")
    #expect(!measured.output.contains("Running ") && !measured.output.contains("warning:"))
    #expect(measured.diagnostics.split(separator: "\n") == ["Running first…", "Running later…", "Running gpu…"])
    let document = try BenchmarkDocument.read(from: output)
    #expect(document.benchmarks.count == 3 && document.benchmarks[2].result == nil)

    let failed = scratch.appendingPathComponent("failed.json")
    let failure = try invoke([executable] + arguments + ["--output", failed.path], environment: ["CRITERION_FAIL": "1"])
    #expect(failure.status != 0 && failure.output.contains("first failed during warmup"))
    #expect(!failure.output.contains("LATER_CASE_STARTED") && !FileManager.default.fileExists(atPath: failed.path))
    let existing = try invoke(
        [executable] + arguments + ["--output", output.path],
        environment: ["CRITERION_FORBID_SETUP": "1"]
    )
    #expect(existing.status != 0 && existing.output.contains(output.path))
    #expect(try BenchmarkDocument.read(from: output) == document)

    let beforeForce = try Data(contentsOf: output)
    let forcedFailure = try invoke(
        [executable] + arguments + ["--force", "--output", output.path],
        environment: ["CRITERION_FAIL": "1"]
    )
    #expect(try forcedFailure.status == 1 && Data(contentsOf: output) == beforeForce)
    let forced = try invoke([executable] + arguments + ["--force", "--output", output.path])
    #expect(forced.status == 0)
    #expect(try BenchmarkDocument.read(from: output).provenance.commandLine.contains("--force"))

    let missing = scratch.appendingPathComponent("missing/out.json")
    let preflight = try invoke(
        [executable] + arguments + ["--output", missing.path],
        environment: ["CRITERION_FORBID_SETUP": "1"]
    )
    #expect(preflight.status == 1 && preflight.output.contains(missing.path))
    #expect(!preflight.output.contains("setup must not run"))

    let unwritable = scratch.appendingPathComponent("unwritable")
    try FileManager.default.createDirectory(at: unwritable, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: unwritable.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unwritable.path) }
    let denied = unwritable.appendingPathComponent("out.json")
    let permission = try invoke([executable] + arguments + ["--output", denied.path], environment: [
        "CRITERION_UNPRIVILEGED": "1",
        "CRITERION_FORBID_SETUP": "1",
    ])
    #expect(permission.status == 1 && permission.output.contains(denied.path))
    #expect(!permission.output.contains("setup must not run"))
    #expect(try FileManager.default.contentsOfDirectory(atPath: unwritable.path).isEmpty)

    let race = scratch.appendingPathComponent("occupied.json")
    let publication = try invoke(
        [executable] + arguments + ["--output", race.path],
        environment: ["CRITERION_OCCUPY_OUTPUT": race.path]
    )
    #expect(publication.status == 1 && publication.output.contains("first "))
    #expect(publication.output.contains(race.path))
    let recoveryLine = try #require(publication.output.split(separator: "\n").first {
        $0.hasPrefix("Complete benchmark JSON recovered to: ")
    })
    let recovery = URL(fileURLWithPath: String(recoveryLine.dropFirst("Complete benchmark JSON recovered to: ".count)))
    defer { try? FileManager.default.removeItem(at: recovery) }
    let recovered = try BenchmarkDocument.read(from: recovery)
    #expect(recovered.benchmarks.count == 3)
    #expect(try String(contentsOf: race, encoding: .utf8) == "existing content")
}

@Test
func standaloneExampleChecksAnswersAndRunsMixedPairedSuite() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let example = root.appendingPathComponent("Examples/Comparisons")
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("criterion-example-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }
    let common = ["--package-path", example.path, "--configuration", "release", "--scratch-path", scratch.path]

    let answers = try invoke(["swift", "test"] + common)
    try #require(answers.status == 0, "Example answer checks failed: \(answers.output)")
    let build = try invoke(["swift", "build"] + common + ["--product", "TimingBenchmarks"])
    try #require(build.status == 0, "Example build failed: \(build.output)")
    let bin = try invoke(["swift", "build"] + common + ["--show-bin-path"])
    let executable = bin.output.trimmingCharacters(in: .whitespacesAndNewlines) + "/TimingBenchmarks"

    let output = scratch.appendingPathComponent("example.json")
    let result = try invoke([
        executable,
        "--samples",
        "5",
        "--target-ms",
        "0.001",
        "--resamples",
        "10",
        "--round-seed",
        "42",
        "--max-iterations",
        "10",
        "--output",
        output.path,
    ])
    try #require(result.status == 0, "Example execution failed: \(result.output)")

    let document = try BenchmarkDocument.read(from: output)
    #expect(document.comparisons.count == 1 && document.comparisons[0].rounds.count == 5)
    #expect(document.comparisons[0].ordering == .shuffledRoundsV1(seed: 42))
    #expect(document.benchmarks.first { $0.name == "async/sum" }?.result?.execution == .asynchronous)
    #expect(result.output.contains("sum:") && result.output.contains("unsupported"))
}
