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
@testable import CriterionTool
import Foundation
import Testing
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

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
    #expect(output.contains("Criterion and CriterionCLI imported successfully"))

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
    scratch: URL,
    environment: [String: String] = [:],
    diagnostics: Diagnostics = .file,
    readyMarker: URL? = nil,
    whenReady: (_ parent: Int32, _ worker: Int32) -> Void = { _, _ in }
) throws -> (status: Int32, output: String, diagnostics: String) {
    let errorURL = scratch.appendingPathComponent("stderr.txt")
    try Data().write(to: errorURL)
    let errors = try diagnostics == .readOnlyFile ? FileHandle(forReadingFrom: errorURL) : FileHandle(forWritingTo: errorURL)
    defer { try? errors.close() }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, supplied in supplied }
    let pipe = Pipe()
    process.standardOutput = pipe
    let errorPipe = diagnostics == .disconnectedPipe ? Pipe() : nil
    if let errorPipe {
        process.standardError = errorPipe
    } else {
        process.standardError = errors
    }

    try process.run()
    if let readyMarker {
        for _ in 0 ..< 500 where process.isRunning && !FileManager.default.fileExists(atPath: readyMarker.path) {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(FileManager.default.fileExists(atPath: readyMarker.path), "worker did not reach the fixture")
        if process.isRunning {
            let marker = try readWorkerMarker(at: readyMarker)
            #expect(FileManager.default.fileExists(atPath: marker.transport.path))
            try errorPipe?.fileHandleForReading.close()
            whenReady(process.processIdentifier, marker.pid)
        }
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return try (
        process.terminationStatus,
        String(decoding: data, as: UTF8.self),
        String(contentsOf: errorURL, encoding: .utf8)
    )
}

private enum Diagnostics: String {
    case file
    case readOnlyFile
    case disconnectedPipe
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
    let binPath = bin.output.trimmingCharacters(in: .whitespacesAndNewlines)
    let executable = binPath + "/CommandConsumer"
    let timing = [executable, "--only-timing"]

    let listed = try invoke(timing + ["--list"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(listed.status == 0 && listed.output.contains("gpu [unsupported:"))
    let help = try invoke(timing + ["--samples=40", "-h"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(help.status == 0 && help.output.contains("USAGE: CommandConsumer") && help.output.contains("--target-ms"))
    let completion = try invoke(
        [executable, "--generate-completion-script=zsh"],
        environment: ["CRITERION_FORBID_SETUP": "1"]
    )
    #expect(completion.status == 0 && completion.output.hasPrefix("#compdef CommandConsumer\n"))
    // ArgumentParser embeds the name in shell code, so unsafe names use the fallback.
    let names = scratch.appendingPathComponent("completion-names")
    try FileManager.default.createDirectory(at: names, withIntermediateDirectories: false)
    for (name, expected) in [
        ("Bench.2-x", "Bench.2-x"),
        ("my bench", "benchmarks"),
        ("-bench", "benchmarks"),
        ("a$(id)", "benchmarks"),
        ("ünïcode", "benchmarks"),
    ] {
        let link = names.appendingPathComponent(name)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: executable)
        let script = try invoke([link.path, "--generate-completion-script=zsh"], environment: ["CRITERION_FORBID_SETUP": "1"])
        #expect(script.status == 0 && script.output.hasPrefix("#compdef \(expected)\n"), "\(name)")
    }
    let filtered = try invoke(timing + ["--filter", "gpu", "--smoke"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(filtered.status == 0 && filtered.output.contains("0 cases, 1 unsupported"))
    let invalid = try invoke(timing + ["--invalid"])
    #expect(invalid.status == 64 && invalid.output.contains("Unknown option") && invalid.output.contains("Usage:"))
    let conflictingModes = try invoke(
        timing + ["--only-memory"], environment: ["CRITERION_FORBID_SETUP": "1"]
    )
    #expect(conflictingModes.status == 64 && conflictingModes.output.contains("Choose one of --only-timing and --only-memory"))
    // Selection fails after parsing but should still print usage.
    let unselected = try invoke(timing + ["--list", "--filter", "absent"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(unselected.status == 64 && unselected.output.contains("See 'CommandConsumer --help'"))
    #expect(
        unselected.output.split(separator: "\n")
            == ["Error: no benchmark cases selected"] + invalid.output.split(separator: "\n").dropFirst()
    )
    let invalidSamples = try invoke(timing + ["--samples", "3"], environment: ["CRITERION_FORBID_SETUP": "1"])
    #expect(invalidSamples.status == 64)
    #expect(invalidSamples.output.contains("Error: --samples (3) must be at least the number of batch multipliers (5)"))
    #expect(
        !invalidSamples.output.contains("invalidConfiguration(")
            && !invalidSamples.output.contains("setup must not run")
    )

    let arguments = ["--only-timing", "--samples", "5", "--target-ms", "0.001", "--resamples", "10", "--max-iterations", "10"]
    let output = scratch.appendingPathComponent("success.json")
    let measured = try invokeStreamingCommand([executable] + arguments + ["--output", output.path], scratch: scratch)
    try #require(measured.status == 0, "Command failed: \(measured.output)")
    let lines = measured.output.split(separator: "\n")
    #expect(lines.filter { $0.hasPrefix("first ") }.count == 1)
    #expect(lines.filter { $0.hasPrefix("later ") }.count == 1)
    #expect(lines.filter { $0.hasPrefix("gpu ") && $0.contains("unsupported: ") }.count == 1)
    #expect(lines.last == "JSON: \(output.path)")
    #expect(!measured.output.contains("Running ") && !measured.output.contains("warning:"))
    let document = try BenchmarkDocument.read(from: output)
    var expectedDiagnostics = ["Running first…", "Running later…", "Running gpu…"]
    if case let .unavailable(reason) = document.provenance.toolchain {
        expectedDiagnostics.insert("warning: compiler identification unavailable (\(reason))", at: 0)
    }
    #expect(measured.diagnostics.split(separator: "\n").filter { !$0.hasPrefix("warning: within-worker timing diagnostics") }
        == expectedDiagnostics.map { $0[...] })
    #expect(document.benchmarks.count == 3 && document.benchmarks[2].result == nil)
    #expect(document.processPolicy == .freshWorkers)
    let processIDs = Set(document.benchmarks.compactMap { $0.result?.identity.processID })
    #expect(processIDs.count == 2 && !processIDs.contains(document.provenance.identity.processID))

    #if os(Linux)
        let interposer = try invoke(build + ["--product", "CriterionMemoryInterposer"])
        try #require(interposer.status == 0, "Command consumer interposer build failed: \(interposer.output)")
    #endif
    let memoryOutput = scratch.appendingPathComponent("memory.json")
    let bundleOutput = scratch.appendingPathComponent("bundle.json")
    let measurement = [executable, "--filter", "first", "--operations", "2"]
    let memory = try invoke(measurement + ["--only-memory", "-o", memoryOutput.path])
    try #require(memory.status == 0, "Memory collection failed: \(memory.output)")
    let combined = try invoke(measurement + arguments.dropFirst() + ["-o", bundleOutput.path])
    try #require(combined.status == 0, "Combined collection failed: \(combined.output)")
    let reader = try invoke([binPath + "/PackageConsumer", output.path, memoryOutput.path, bundleOutput.path])
    try #require(reader.status == 0, "External result reader failed: \(reader.output)")
    #expect(reader.output.contains("Validated timing, memory and bundled results"))

    try verifyUnmatchedComparison(executable: executable, arguments: arguments, scratch: scratch)

    // A launcher can pass a bare argv[0] that is not on PATH. Workers must not run code after main.
    let renamed = try invoke(
        ["bash", "-c", #"exec -a timing-consumer "$0" "$@""#, executable] + arguments,
        environment: ["CRITERION_AFTER_MAIN": "1"]
    )
    #expect(renamed.status == 0, "\(renamed.output)")
    #expect(renamed.output.components(separatedBy: "code after main").count == 2)

    let linked = scratch.appendingPathComponent("linked-timing")
    try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: executable)
    let throughLink = try invoke([linked.path] + arguments)
    #expect(throughLink.status == 0, "\(throughLink.output)")

    try verifyTimingExecutableReplacement(executable: executable, arguments: arguments, scratch: scratch)
    try verifyTimingInterruption(executable: executable, arguments: arguments, scratch: scratch)

    // A worker would rebuild the changed manifest and fail; unsupported-only units need none.
    let unsupportedOnly = try invoke(
        [executable] + arguments + ["--filter", "gpu"],
        environment: ["CRITERION_CHANGE_MANIFEST": "1"]
    )
    #expect(unsupportedOnly.status == 0 && unsupportedOnly.output.contains("unsupported: "), "\(unsupportedOnly.output)")

    let failed = scratch.appendingPathComponent("failed.json")
    let failure = try invoke([executable] + arguments + ["--output", failed.path], environment: ["CRITERION_FAIL": "1"])
    #expect(failure.status != 0 && failure.output.contains("first failed during warmup"))
    #expect(!failure.output.contains("LATER_CASE_STARTED") && !FileManager.default.fileExists(atPath: failed.path))
    let laterFailure = try invoke(
        [executable] + arguments + ["--output", failed.path],
        environment: ["CRITERION_FAIL_LATER": "1"]
    )
    #expect(laterFailure.status == 1 && laterFailure.output.contains("later failed during warmup"))
    #expect(laterFailure.output.split(separator: "\n").contains { $0.hasPrefix("first ") })
    #expect(!laterFailure.output.contains("Running gpu") && !FileManager.default.fileExists(atPath: failed.path))
    let recoveredFailure = try timingRecoveryFile(laterFailure.output)
    #expect(recoveredFailure.path == scratch.appendingPathComponent("failed.partial.json").path)
    try verifyTimingRecovery(recoveredFailure, complete: output, scratch: scratch)

    // A signal to the worker alone fails its unit with that signal; the parent was not interrupted.
    let terminated = try invoke(
        [executable] + arguments + ["--output", failed.path],
        environment: ["CRITERION_TERMINATE_WORKER": "1"]
    )
    #expect(
        terminated.status == 1 && terminated.output.contains("later [collection unit 2]: worker exited with signal 15"),
        "\(terminated.output)"
    )
    #expect(!terminated.output.contains("interrupted") && !FileManager.default.fileExists(atPath: failed.path))
    let recoveredSignal = try timingRecoveryFile(terminated.output)
    defer { try? FileManager.default.removeItem(at: recoveredSignal) }
    #expect(try BenchmarkReportSource.read(from: recoveredSignal).timingRecovery?.failure?.message.contains("signal 15") == true)
    // Workers keep the executable's other signal settings: a blocked signal stays pending, as in-process.
    for policy in [[], ["--in-process"]] {
        let blocked = try invoke([executable] + arguments + policy, environment: ["CRITERION_BLOCK_SIGUSR1": "1"])
        #expect(blocked.status == 0, "\(policy): \(blocked.output)")
    }
    let mismatched = try invoke(
        [executable] + arguments + ["--output", failed.path],
        environment: ["CRITERION_CHANGE_MANIFEST": "1", "CRITERION_FORBID_SETUP": "1"]
    )
    #expect(mismatched.status == 1 && mismatched.output.contains("parent/worker timing manifest mismatch"))
    #expect(!mismatched.output.contains("setup must not run") && !FileManager.default.fileExists(atPath: failed.path))
    let factoryFailure = try invoke(
        [executable] + arguments + ["--output", failed.path],
        environment: ["CRITERION_FAIL_WORKER_FACTORY": "1", "CRITERION_FORBID_SETUP": "1"]
    )
    #expect(factoryFailure.status == 1 && factoryFailure.output.contains("first [collection unit 1]: suiteFactory"))
    #expect(!factoryFailure.output.contains("setup must not run") && !FileManager.default.fileExists(atPath: failed.path))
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

    for context in ["main", "concurrent"] {
        var freshRun: BenchmarkDocument?
        for inProcess in [false, true] {
            let target = scratch.appendingPathComponent("\(context)-\(inProcess).json")
            let flags = inProcess ? ["--in-process"] : []
            let execution = try invoke(
                [executable] + arguments + flags + ["--output", target.path],
                environment: ["CRITERION_CONTEXT": context]
            )
            try #require(execution.status == 0, "\(context), in-process=\(inProcess): \(execution.output)")
            let result = try BenchmarkDocument.read(from: target)
            #expect(result.processPolicy == (inProcess ? .inProcess : .freshWorkers))
            #expect(result.benchmarks.map(\.name) == ["suspending", "sync", "sync"])
            #expect(result.benchmarks.map(\.description) == [nil, "first occurrence", "second occurrence"])
            let measured = result.benchmarks.compactMap(\.result)
            #expect(Set(measured.map(\.identity.processID)).count == (inProcess ? 1 : 3))
            #expect(measured.map(\.execution) == [.asynchronous, .synchronous, .synchronous])
            for (label, entry) in zip(["first", "second"], measured.dropFirst()) {
                let role = entry.firstBatchThread
                let threads = try #require(entry.firstBatchProcessThreadCount)
                #expect(threads >= (role == .secondary ? 2 : 1))
                let setup = execution.output.split(separator: "\n").filter { $0.hasPrefix("\(label) setup OS thread:") }
                #expect(setup.map(String.init) == ["\(label) setup OS thread: \(role.rawValue)"])
                if context == "concurrent" { #expect(role == .secondary) }
            }
            if inProcess {
                let comparison = try BenchmarkRunComparison(baseline: #require(freshRun), candidate: result)
                #expect(comparison.notices.contains { $0.field == "Process policy" && $0.isWarning })
            } else {
                freshRun = result
            }
        }
    }
}

private func verifyTimingRecovery(_ recovery: URL, complete: URL, scratch: URL) throws {
    defer { try? FileManager.default.removeItem(at: recovery) }
    let source = try BenchmarkReportSource.read(from: recovery)
    let timing = try #require(source.timingRecovery)
    #expect(timing.selected.map(\.descriptor.name) == ["first", "later", "gpu"])
    #expect(timing.evidence.benchmarks.map(\.name) == ["first"])
    #expect(timing.failure?.visit.unit == 2 && timing.failure?.visit.pass == 1)
    #expect(throws: (any Error).self) { try BenchmarkDocument.read(from: recovery) }
    #expect(throws: BenchmarkPlotError.self) {
        try SavedRunComparison(baseline: BenchmarkReportSource.read(from: complete), candidate: source)
    }

    var diagnostics: [String] = []
    TimingCommand.recover(timing, temporaryDirectory: scratch.appendingPathComponent("missing")) {
        diagnostics.append($0)
    }
    #expect(diagnostics.first?.contains("recovery file could not be saved") == true)
    #expect(diagnostics.dropFirst().first == "----- BEGIN CRITERION RESULT JSON -----")
    #expect(diagnostics.last == "----- END CRITERION RESULT JSON -----")
    let fallback = try #require(diagnostics.first { $0.hasPrefix("{") })
    #expect(Data(fallback.utf8) == source.data)

    var invalid = try #require(JSONSerialization.jsonObject(with: source.data) as? [String: Any])
    var failedVisit = try #require(invalid["failure"] as? [String: Any])
    failedVisit["visit"] = ["unit": 3, "pass": 1] // Unit 2 has no result and cannot be skipped.
    invalid["failure"] = failedVisit
    #expect(throws: BenchmarkDocumentError.invalid("timing failure is not the next scheduled unit")) {
        try BenchmarkReportSource(name: "modified", data: JSONSerialization.data(withJSONObject: invalid))
    }
}

private func timingRecoveryFile(_ diagnostics: String) throws -> URL {
    let prefix = "Incomplete benchmark JSON recovered to: "
    let line = try #require(diagnostics.split(separator: "\n").first { $0.hasPrefix(prefix) })
    return URL(fileURLWithPath: String(line.dropFirst(prefix.count)))
}

private func readWorkerMarker(at ready: URL) throws -> (pid: Int32, transport: URL) {
    let fields = try String(contentsOf: ready, encoding: .utf8).split(separator: "\n", maxSplits: 1)
    try #require(fields.count == 2)
    let pid = try #require(Int32(fields[0]))
    return (pid, URL(fileURLWithPath: String(fields[1])).deletingLastPathComponent())
}

private func verifyTimingInterruption(executable: String, arguments: [String], scratch: URL) throws {
    // A read-only stderr models write failure. A pipe can also lose its reader mid-run.
    for (diagnostics, number) in [(Diagnostics.file, SIGINT), (.readOnlyFile, SIGTERM), (.disconnectedPipe, SIGHUP)] {
        let name = "interrupt-\(diagnostics.rawValue)"
        let ready = scratch.appendingPathComponent("\(name)-ready.pid")
        let output = scratch.appendingPathComponent("\(name).json")
        let sidecar = scratch.appendingPathComponent("\(name).partial.json")
        let collision = diagnostics == .disconnectedPipe
        let original = Data("existing file".utf8)
        if collision {
            try original.write(to: output)
            try original.write(to: sidecar)
        }

        let started = ContinuousClock.now
        let interrupted = try invokeStreamingCommand(
            [executable] + arguments + ["--output", output.path] + (collision ? ["--force"] : []),
            scratch: scratch,
            environment: ["CRITERION_WAIT_READY": ready.path],
            diagnostics: diagnostics,
            readyMarker: ready
        ) { parent, _ in
            #expect(kill(parent, number) == 0, "could not signal the parent")
        }
        #expect(ContinuousClock.now - started < .seconds(10), "worker ran to the end of the fixture")
        #expect(interrupted.status == 1, "\(interrupted.diagnostics)")
        if diagnostics == .file {
            #expect(interrupted.diagnostics.contains("error: interrupted"))
            #expect(try timingRecoveryFile(interrupted.diagnostics) == sidecar)
            #expect(!interrupted.diagnostics.contains("Running gpu"))
        }
        let rows = interrupted.output.split(separator: "\n")
        #expect(rows.count == 1 && rows[0].hasPrefix("first "))
        let worker = try readWorkerMarker(at: ready)
        #expect(kill(worker.pid, 0) == -1 && errno == ESRCH, "interrupted worker still exists")
        if collision {
            #expect(try Data(contentsOf: output) == original)
            #expect(try Data(contentsOf: sidecar) == original)
        } else {
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
        #expect(!FileManager.default.fileExists(atPath: worker.transport.path))
        let recovered = collision ? scratch.appendingPathComponent("\(name).partial-2.json") : sidecar
        let source = try BenchmarkReportSource.read(from: recovered)
        let document = try #require(source.timingRecovery)
        #expect(document.evidence.benchmarks.map(\.name) == ["first"])
        let next = document.interruption?.nextVisit
        #expect(document.failure == nil && next?.unit == 2 && next?.pass == 1)

        if diagnostics == .file {
            var messages: [String] = []
            TimingCommand.recover(
                document, outputURL: scratch.appendingPathComponent("missing/output.json"), temporaryDirectory: scratch
            ) { messages.append($0) }
            #expect(messages.first?.contains("could not be saved beside") == true)
            let fallback = try timingRecoveryFile(messages.joined(separator: "\n"))
            #expect(try Data(contentsOf: fallback) == source.data)
            try FileManager.default.removeItem(at: fallback)
        }
    }

    // nohup ignores SIGHUP before exec; other cancellation signals still apply.
    let ready = scratch.appendingPathComponent("nohup-ready.pid")
    let ignored = try invokeStreamingCommand(
        ["nohup", executable] + arguments,
        scratch: scratch,
        environment: ["CRITERION_WAIT_READY": ready.path],
        readyMarker: ready
    ) { parent, worker in
        #expect(kill(parent, SIGHUP) == 0, "could not signal the parent")
        Thread.sleep(forTimeInterval: 0.2)
        #expect(kill(worker, 0) == 0, "SIGHUP under nohup stopped the worker")
        #expect(kill(parent, SIGTERM) == 0, "could not terminate the parent")
    }
    #expect(ignored.status == 1, "\(ignored.diagnostics)")
    #expect(ignored.diagnostics.contains("error: interrupted"))
    let recovered = try timingRecoveryFile(ignored.diagnostics)
    defer { try? FileManager.default.removeItem(at: recovered) }
    #expect(try BenchmarkReportSource.read(from: recovered).timingRecovery?.interruption != nil)
}

private func verifyTimingExecutableReplacement(executable: String, arguments: [String], scratch: URL) throws {
    let binary = scratch.appendingPathComponent("ReplacedCommandConsumer")
    let replacement = scratch.appendingPathComponent("replacement-timing")
    let output = scratch.appendingPathComponent("replaced-timing.json")
    for selection in [[], ["--filter", "first"]] {
        try FileManager.default.copyItem(atPath: executable, toPath: binary.path)
        try FileManager.default.copyItem(atPath: executable, toPath: replacement.path)
        let rebuilt = try invokeStreamingCommand(
            [binary.path] + arguments + selection + ["--output", output.path],
            scratch: scratch,
            environment: ["CRITERION_REPLACEMENT_EXECUTABLE": replacement.path]
        )
        #expect(rebuilt.status == 1 && rebuilt.diagnostics.contains("worker executable changed during collection"))
        #expect(rebuilt.output.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: replacement.path), "fixture did not replace the executable")
        #expect(!FileManager.default.fileExists(atPath: output.path))
        try FileManager.default.removeItem(at: binary)
    }
}

private func verifyUnmatchedComparison(executable: String, arguments: [String], scratch: URL) throws {
    let environment = ["CRITERION_COMPARISONS": "1"]
    // Even a filter that only matches the unsupported member selects the whole group.
    let selected = [executable] + arguments + ["--filter", "mixed/gpu", "--round-seed", "42"]
    for inProcess in [false, true] {
        let flags = inProcess ? ["--in-process"] : []
        let output = scratch.appendingPathComponent("mixed-\(inProcess).json")
        let execution = try invokeStreamingCommand(
            selected + flags + ["--output", output.path],
            scratch: scratch,
            environment: environment
        )
        try #require(execution.status == 0, "\(execution.diagnostics)\n\(execution.output)")
        #expect(execution.diagnostics.split(separator: "\n").filter {
            !$0.hasPrefix("warning: within-worker timing diagnostics") && !$0.hasPrefix("warning: compiler identification unavailable")
        } == ["Running mixed…"])
        let rows = execution.output.split(separator: "\n").filter { $0.hasPrefix("mixed/") }
        #expect(rows.map { $0.split(separator: " ")[0] } == ["mixed/first", "mixed/gpu", "mixed/later", "mixed/first"])
        #expect(rows.first?.hasPrefix("mixed/first [occurrence 1]") == true)
        #expect(rows.last?.hasPrefix("mixed/first [occurrence 4]") == true)

        let document = try BenchmarkDocument.read(from: output)
        #expect(document.processPolicy == (inProcess ? .inProcess : .freshWorkers))
        #expect(document.benchmarks.map(\.name) == ["mixed/first", "mixed/gpu", "mixed/later", "mixed/first"])
        let measured = document.benchmarks.compactMap(\.result)
        #expect(measured.map(\.name) == ["mixed/first", "mixed/later", "mixed/first"])
        #expect(measured.map(\.execution) == [.synchronous, .synchronous, .asynchronous])
        #expect(measured.last?.description == "suspending contender")
        let processIDs = Set(measured.map(\.identity.processID))
        let parent = document.provenance.identity.processID
        if inProcess {
            #expect(processIDs == [parent])
        } else {
            #expect(processIDs.count == 3 && !processIDs.contains(parent))
        }
        #expect(document.executionOrder.map(\.benchmarkID) == measured.flatMap { m in m.samples.map { _ in m.id } })

        let group = try #require(document.comparisons.first)
        #expect(document.comparisons.count == 1 && group.name == "mixed" && group.description == "fixture comparison")
        #expect([group.baselineID] + group.contenderIDs == document.benchmarks.map(\.id))
        #expect(group.rounds.isEmpty && group.ordering == .shuffledRoundsV1(seed: 42))
        #expect(document.comparisonEstimates.count == group.contenderIDs.count)
        for estimate in document.comparisonEstimates {
            if case .available = estimate.estimate {
                Issue.record("expected an unavailable estimate for the unmatched comparison")
            }
        }
    }

    // A failed member's worker is named by position, and the group publishes nothing.
    for (variable, message) in [
        ("CRITERION_FAIL_LATER", "mixed [collection unit 4, member 3]: mixed/later failed during warmup"),
        ("CRITERION_TERMINATE_WORKER", "mixed [collection unit 4, member 3]: worker exited with signal 15"),
    ] {
        let output = scratch.appendingPathComponent("mixed-\(variable).json")
        let failure = try invokeStreamingCommand(
            selected + ["--output", output.path],
            scratch: scratch,
            environment: environment.merging([variable: "1"]) { _, supplied in supplied }
        )
        #expect(failure.status == 1 && failure.diagnostics.contains(message), "\(failure.diagnostics)")
        #expect(failure.output.isEmpty && !FileManager.default.fileExists(atPath: output.path))
    }

    let unavailable = try invoke(
        [executable] + arguments + ["--filter", "unavailable/gpu"],
        environment: environment.merging(["CRITERION_CHANGE_MANIFEST": "1"]) { _, supplied in supplied }
    )
    // Re-entering the executable would cause a manifest mismatch.
    #expect(unavailable.status == 0 && unavailable.output.contains("comparison unavailable"), "\(unavailable.output)")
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
    let build = try invoke(["swift", "build"] + common + ["--product", "Benchmarks"])
    try #require(build.status == 0, "Example build failed: \(build.output)")
    let bin = try invoke(["swift", "build"] + common + ["--show-bin-path"])
    let executable = bin.output.trimmingCharacters(in: .whitespacesAndNewlines) + "/Benchmarks"
    let timing = [executable, "--only-timing"]

    let output = scratch.appendingPathComponent("example.json")
    let result = try invoke(timing + [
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

    let group = try #require(document.comparisons.first)
    let memberIDs = [group.baselineID] + group.contenderIDs
    let members = document.benchmarks.filter { memberIDs.contains($0.id) }
    let identities = Set(members.compactMap { $0.result?.identity })
    #expect(identities.count == 1 && !identities.contains(document.provenance.identity))
    let contender = try #require(members.last?.name)
    let list = try invoke(timing + ["--list", "--filter", contender])
    #expect(list.status == 0 && list.output.split(separator: "\n").count == members.count)
    for member in members {
        #expect(list.output.contains(member.name))
    }
    let smoke = try invoke(timing + ["--smoke", "--filter", contender])
    #expect(smoke.status == 0 && smoke.output.contains("\(members.count) cases"))
    for flags in [[], ["--in-process"]] {
        let selectedOutput = scratch.appendingPathComponent("selected-\(flags.count).json")
        let selected = try invoke(timing + [
            "--filter", contender, "--samples", "5", "--target-ms", "0.001", "--resamples", "10",
            "--max-iterations", "10", "--output", selectedOutput.path,
        ] + flags)
        try #require(selected.status == 0, "Filtered comparison failed: \(selected.output)")
        let selectedDocument = try BenchmarkDocument.read(from: selectedOutput)
        #expect(selectedDocument.benchmarks.map(\.name) == members.map(\.name))
        #expect(selectedDocument.comparisons.first?.rounds.count == 5)
        let identities = Set(selectedDocument.benchmarks.compactMap { $0.result?.identity })
        #expect(identities.count == 1)
        #expect(identities.contains(selectedDocument.provenance.identity) == flags.contains("--in-process"))
    }

    #if os(Linux)
        let interposer = try invoke(["swift", "build"] + common + ["--product", "CriterionMemoryInterposer"])
        try #require(interposer.status == 0, "Example interposer build failed: \(interposer.output)")
    #endif
    let combinedOutput = scratch.appendingPathComponent("combined.json")
    let combined = try invoke([
        executable, "--filter", contender, "--samples", "5", "--target-ms", "0.001", "--resamples", "10",
        "--max-iterations", "10", "--output", combinedOutput.path,
    ])
    try #require(combined.status == 0, "Combined comparison failed: \(combined.output)")
    let data = try Data(contentsOf: combinedOutput)
    _ = try BenchmarkReportSource(name: "combined.json", data: data)
    let bundle = try BenchmarkResultBundle.decode(data)
    #expect(bundle.timing.benchmarks.map(\.name) == members.map(\.name))
    #expect(bundle.timing.comparisons.first?.rounds.count == 5)
    #expect(bundle.memory.records.map(\.descriptor.name) == members.map(\.name))
}
