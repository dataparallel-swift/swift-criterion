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
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

let benchmarkBinary = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
var checks = 0
struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

func require(_ value: Bool, _ message: String) throws {
    guard value else { throw CheckFailure(description: message) }
    checks += 1
}

func readWorkerMarker(at ready: URL) throws -> (pid: Int32, transport: URL) {
    let fields = try String(contentsOf: ready, encoding: .utf8).split(separator: "\n", maxSplits: 1)
    guard fields.count == 2, let pid = Int32(fields[0]), pid > 0 else {
        throw CheckFailure(description: "invalid worker readiness marker")
    }
    return (pid, URL(fileURLWithPath: String(fields[1])).deletingLastPathComponent())
}

enum Diagnostics: String, CaseIterable {
    case file
    case readOnlyFile
    case disconnectedPipe
}

func invoke(
    _ arguments: [String],
    executable: String? = nil,
    environment: [String: String] = [:],
    status: Int32 = 0,
    interruptWhenReady: URL? = nil,
    interruptWorker: Bool = false,
    interruptSignal: Int32 = SIGINT,
    diagnostics: Diagnostics = .file
) throws -> (output: String, errors: String) {
    let process = Process()
    process.executableURL = executable.map { URL(fileURLWithPath: $0) } ?? benchmarkBinary
    process.arguments = executable == nil ? ["--only-memory"] + arguments : arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
    let pipe = Pipe()
    let errorURL = FileManager.default.temporaryDirectory.appendingPathComponent("criterion-errors-\(UUID()).txt")
    defer { try? FileManager.default.removeItem(at: errorURL) }
    try Data().write(to: errorURL)
    let errors = try diagnostics == .readOnlyFile ? FileHandle(forReadingFrom: errorURL) : FileHandle(forWritingTo: errorURL)
    defer { try? errors.close() }
    process.standardOutput = pipe
    let errorPipe = diagnostics == .disconnectedPipe ? Pipe() : nil
    if let errorPipe {
        process.standardError = errorPipe
    } else {
        process.standardError = errors
    }

    try process.run()
    if let ready = interruptWhenReady {
        // The worker writes its process ID and request path once it reaches the fixture.
        var worker: (pid: Int32, transport: URL)?
        for _ in 0 ..< 500 where process.isRunning && worker == nil {
            worker = try? readWorkerMarker(at: ready)
            if worker == nil {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        guard let worker else { throw CheckFailure(description: "worker did not reach cancellation fixture") }
        try require(FileManager.default.fileExists(atPath: worker.transport.path), "worker transport missing at readiness")
        try errorPipe?.fileHandleForReading.close()
        try require(
            kill(interruptWorker ? worker.pid : process.processIdentifier, interruptSignal) == 0,
            "could not signal the cancellation fixture"
        )
    }
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    let errorText = try String(contentsOf: errorURL, encoding: .utf8)

    try require(
        process.terminationReason == .exit && process.terminationStatus == status,
        "\(arguments): \(process.terminationReason) \(process.terminationStatus)\n\(output)\n\(errorText)"
    )
    return (output, errorText)
}

func object(_ url: URL) throws -> [String: Any] {
    guard let value = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
        throw CheckFailure(description: "expected JSON object")
    }
    return value
}

func equal(_ a: [String: Any], _ b: [String: Any]) -> Bool {
    NSDictionary(dictionary: a).isEqual(to: b)
}

func records(_ document: [String: Any]) -> [[String: Any]] {
    document["records"] as! [[String: Any]]
}

func results(_ document: [String: Any]) -> [[String: Any]] {
    records(document).compactMap { $0["result"] as? [String: Any] }
}

func checkDiagnostics(at root: URL) throws {
    let executable = benchmarkBinary.path
    let environment = ["DIAGNOSTIC_CANARY": "1"]
    let destination = root.appendingPathComponent("diagnostics.json")
    let mode = ["--diagnostics", "resources"]
    let listing = try invoke(mode + ["--list", "--occurrence", "2"], executable: executable, environment: environment)
    try require(listing.output.contains("diagnostic-parallel [occurrence 2]"), "diagnostic listing")
    try require(!listing.output.contains("diagnostic-scope"), "diagnostic occurrence selection")
    for option in ["--only-timing", "--only-memory", "--smoke", "--observe-environment", "--in-process"] {
        _ = try invoke(mode + [option], executable: executable, status: 64)
    }
    let duplicate = try invoke(mode + mode, executable: executable, status: 64)
    try require(duplicate.errors.contains("profiles must be distinct"), "duplicate diagnostics accepted")
    let collected = try invoke(
        mode + ["--operations", "2", "-o", destination.path],
        executable: executable,
        environment: environment
    )
    try require(collected.output.contains("minor faults") && collected.output.contains("unsupported"), "diagnostic output")
    let document = try object(destination)
    try require(document["kind"] as? String == "criterion-diagnostics", "diagnostic document kind")
    try require(document["source"] as? String == "getrusage.RUSAGE_SELF-v1", "diagnostic source")
    let rows = records(document)
    try require(rows.count == 4, "expected four diagnostic records")
    try require(rows.last?["observation"] == nil, "unsupported diagnostic launched a worker")
    let observations = rows.compactMap { $0["observation"] as? [String: Any] }
    try require(observations.count == 3, "expected three diagnostic workers")
    let counters = observations.compactMap { $0["resources"] as? [String: String] }
    try require(counters.count == 3, "expected counters from all diagnostic workers")
    let faults = UInt64(counters[0]["minorFaults"] ?? "") ?? 0
    try require((512 ..< 1024).contains(faults), "diagnostic faults include work outside the operation batch: \(faults)")
    let cpu = (UInt64(counters[1]["userMicroseconds"] ?? "") ?? 0)
        + (UInt64(counters[1]["systemMicroseconds"] ?? "") ?? 0)
    try require(cpu >= 15000, "diagnostic worker did not count CPU across async tasks: \(cpu)")
    try require(observations[2]["elapsedNanoseconds"] is String, "missing empty batch window")
    let workerTokens = rows.compactMap {
        ($0["workerProvenance"] as? [String: Any])?["identity"] as? [String: Any]
    }.compactMap { $0["processID"] as? String }
    try require(Set(workerTokens).count == 3, "diagnostic workers share process identity")
    for profile in ["hardware", "cache", "branches"] {
        let path = root.appendingPathComponent("diagnostic-\(profile).json")
        _ = try invoke(
            ["--diagnostics", profile, "--occurrence", "3", "-o", path.path],
            executable: executable,
            environment: environment
        )
        let diagnosticRun = try object(path)
        try require(diagnosticRun["profile"] as? String == profile, "missing diagnostic profile")
        let observation = records(diagnosticRun)[0]["observation"] as? [String: Any]
        try require(observation?["resources"] != nil, "hardware collection omitted OS resources")
        let hardware = observation?["hardware"] as? [String: Any]
        let reason = hardware?["unavailableReason"] as? String
        if let counters = hardware?["counters"] as? [String: Any] {
            try require(reason == nil && counters["pmu"] is String, "invalid available hardware evidence")
        } else {
            try require(reason?.isEmpty == false, "missing hardware unavailability reason")
        }
    }
    let bundleURL = root.appendingPathComponent("diagnostic-bundle.json")
    let combined = try invoke(
        ["--diagnostics", "cache", "--diagnostics", "branches", "--occurrence", "3", "-o", bundleURL.path],
        executable: executable,
        environment: environment
    )
    let headings = combined.output.split(separator: "\n").filter { $0.hasPrefix("Diagnostics (") }
    try require(headings == ["Diagnostics (cache)", "Diagnostics (branches)"], "missing or reordered diagnostics headings")
    let bundle = try object(bundleURL)
    try require(bundle["kind"] as? String == "criterion-diagnostic-bundle", "missing diagnostic bundle")
    let profiles = bundle["profiles"] as? [[String: Any]] ?? []
    try require(profiles.compactMap { $0["profile"] as? String } == ["cache", "branches"], "diagnostic profiles out of order")
    let bundledRows = profiles.flatMap { records($0) }
    try require(bundledRows.count == 2, "expected one worker record per profile")
    let bundleProcesses = bundledRows.compactMap {
        ($0["workerProvenance"] as? [String: Any])?["identity"] as? [String: Any]
    }.compactMap { $0["processID"] as? String }
    try require(Set(bundleProcesses).count == 2, "profiles reused a diagnostic worker")
    _ = try invoke(mode + ["-o", destination.path], executable: executable, environment: environment, status: 1)

    let failedURL = root.appendingPathComponent("failed-diagnostics.json")
    let failingEnvironment = environment.merging(["DIAGNOSTIC_FAIL_REQUEST": "2-resources.request.json"]) { _, new in new }
    let failed = try invoke(
        mode + ["--operations", "2", "--force", "-o", failedURL.path],
        executable: executable,
        environment: failingEnvironment,
        status: 1
    )
    try require(
        failed.output.contains("Incomplete JSON") && failed.errors.contains("diagnostic-parallel"),
        "failed diagnostics status"
    )
    let partial = try object(failedURL)
    try require(records(partial).count == 1 && partial["failure"] != nil, "failed diagnostics lost completed record")

    let previous = try Data(contentsOf: destination)
    let forcedFailure = try invoke(
        mode + ["--operations", "2", "--force", "-o", destination.path],
        executable: executable,
        environment: failingEnvironment,
        status: 1
    )
    let sidecar = root.appendingPathComponent("diagnostics.partial.json")
    let recoveredFailure = try object(sidecar)
    try require(
        Data(contentsOf: destination) == previous
            && forcedFailure.errors.contains("Diagnostics JSON recovered to: \(sidecar.path)")
            && records(recoveredFailure).count == 1 && recoveredFailure["failure"] != nil,
        "forced diagnostic failure replaced the output or lost its completed record"
    )

    let timeoutURL = root.appendingPathComponent("timed-out-diagnostic-bundle.json")
    let timedOut = try invoke(
        mode + ["--diagnostics", "cache", "--operations", "2", "--timeout", "2", "-o", timeoutURL.path],
        executable: executable,
        environment: environment.merging(["DIAGNOSTIC_WAIT_REQUEST": "2-cache.request.json"]) { _, new in new },
        status: 1
    )
    try require(timedOut.errors.contains("exceeded --timeout 2 s"), "missing diagnostic timeout")
    let completed = try object(timeoutURL)["profiles"] as? [[String: Any]] ?? []
    try require(completed.compactMap { $0["profile"] as? String } == ["resources", "cache"], "timeout lost profile bundle")
    try require(completed.map { records($0).count } == [4, 1], "timeout lost completed diagnostic records")
    try require(completed.last?["failure"] != nil, "timed out diagnostic profile is not marked incomplete")

    let invalidURL = root.appendingPathComponent("invalid-diagnostic-worker.json")
    let invalid = try invoke(
        mode + ["--diagnostics", "cache", "--operations", "2", "-o", invalidURL.path],
        executable: executable,
        environment: [
            "DIAGNOSTIC_CANARY": "1",
            "DIAGNOSTIC_REUSE_REQUEST": "2-cache.request.json",
            "DIAGNOSTIC_REUSE_FROM": "2-resources.result.json",
        ],
        status: 1
    )
    try require(invalid.errors.contains("repeated diagnostic worker identity"), "invalid worker lost its diagnostic")
    let recovered = try object(invalidURL)["profiles"] as? [[String: Any]] ?? []
    try require(recovered.map { records($0).count } == [4, 1], "invalid worker lost completed diagnostic records")
    try require(recovered.last?["failure"] != nil, "invalid diagnostic profile is not marked incomplete")
}

/// The caller pins this integration run to a supported PMU before starting it.
func checkHardwareCoverage(at root: URL) throws {
    guard ProcessInfo.processInfo.environment["CRITERION_TEST_HARDWARE"] == "1" else { return }
    for warmup in ["0", "1"] {
        let path = root.appendingPathComponent("hardware-coverage-\(warmup).json")
        _ = try invoke(
            ["--diagnostics", "hardware", "--warmup", warmup, "-o", path.path],
            executable: benchmarkBinary.path,
            environment: ["HARDWARE_CANARY": "1"]
        )
        let counters = try records(object(path)).map { record in
            let observation = record["observation"] as? [String: Any]
            let evidence = observation?["hardware"] as? [String: Any]
            guard let counters = evidence?["counters"] as? [String: Any],
                  let instructions = counters["instructions"] as? [String: String],
                  let value = UInt64(instructions["value"] ?? ""),
                  let enabled = UInt64(instructions["enabledNanoseconds"] ?? ""),
                  enabled > 0,
                  enabled == UInt64(instructions["runningNanoseconds"] ?? "")
            else { throw CheckFailure(description: "expected a fully scheduled hardware canary: \(record)") }
            return value
        }
        try require(counters.count == 4 && counters[0] > 1_000_000, "missing hardware canary control")
        for parallel in counters[1 ... 2] {
            try require(
                abs(Double(parallel) / Double(counters[0]) - 1) < 0.01,
                "hardware worker omitted or overcounted parallel instructions"
            )
        }
        try require(counters[3] < counters[0] / 100, "hardware worker counted child instructions")
    }
}

func checkHardwareProfiles(at root: URL) throws {
    guard ProcessInfo.processInfo.environment["CRITERION_TEST_HARDWARE"] == "1" else { return }
    for (profile, denominator, numerator) in [
        ("cache", "l1d_cache", "l1d_cache_refill"),
        ("branches", "br_retired", "br_mis_pred_retired"),
    ] {
        let path = root.appendingPathComponent("hardware-\(profile)-canaries.json")
        _ = try invoke(
            ["--diagnostics", profile, "--filter", profile, "-o", path.path],
            executable: benchmarkBinary.path,
            environment: ["HARDWARE_PROFILE_CANARY": "1"]
        )
        let counts = try records(object(path)).map { record in
            let observation = record["observation"] as? [String: Any]
            let hardware = observation?["hardware"] as? [String: Any]
            let counters = hardware?["counters"] as? [String: Any]
            return try [denominator, numerator].map { key in
                guard let reading = counters?[key] as? [String: String],
                      let count = UInt64(reading["value"] ?? ""),
                      let enabled = UInt64(reading["enabledNanoseconds"] ?? ""),
                      enabled > 0, enabled == UInt64(reading["runningNanoseconds"] ?? "")
                else { throw CheckFailure(description: "expected a fully scheduled \(profile) group: \(record)") }
                return Double(count)
            }
        }
        try require(counts.count == 2 && counts[0][0] > 1_000_000, "missing \(profile) control counts")
        try require(abs(counts[1][0] / counts[0][0] - 1) < 0.05, "\(profile) denominator changed substantially")
        try require(counts[1][1] > 10 * counts[0][1] && counts[1][1] > 100_000, "\(profile) canary did not increase misses")
    }
}

func checkUnifiedCommand(at root: URL) throws {
    let executable = benchmarkBinary.path
    let help = try invoke(["--help"], executable: executable)
    let completion = try invoke(["--generate-completion-script", "zsh"], executable: executable)
    try require(
        help.output.contains("USAGE: Benchmarks") && !help.output.contains("SUBCOMMANDS:")
            && help.output.contains("--only-timing") && help.output.contains("--only-memory")
            && help.output.contains("--samples") && help.output.contains("--operations"),
        "unified help"
    )
    try require(
        completion.output.hasPrefix("#compdef Benchmarks\n") && completion.output.contains("memory"),
        "unified shell completion"
    )
    let unknownOption = try invoke(["--only-memory", "--rss-executable", executable], executable: executable, status: 64)
    let unselected = try invoke(["--only-memory", "--list", "--filter", "absent"], executable: executable, status: 64)
    let unselectedLines = unselected.errors.split(separator: "\n")
    try require(
        unselectedLines.first == "Error: no benchmark cases selected"
            && unselected.errors.contains("See 'Benchmarks --help'")
            && Array(unselectedLines.dropFirst()) == Array(unknownOption.errors.split(separator: "\n").dropFirst()),
        "empty memory selection lost usage: \(unselected.errors)"
    )
    let timing = root.appendingPathComponent("unified-timing.json")
    _ = try invoke([
        "--only-timing", "--filter", "async", "--samples", "5", "--target-ms", "1", "--resamples", "20", "-o", timing.path,
    ], executable: executable)
    let timingDocument = try object(timing)
    let asyncBenchmark = (timingDocument["benchmarks"] as? [[String: Any]])?.first
    try require(
        timingDocument["schemaVersion"] as? Int == 1
            && (timingDocument["benchmarks"] as? [[String: Any]])?.count == 1
            && asyncBenchmark?["comparisonKey"] as? String == "fixture.async"
            && (asyncBenchmark?["workload"] as? [String: Any])?["settings"] as? [String: String]
            == ["executor": "caller"],
        "unified calibrated timing did not publish"
    )

    let memory = root.appendingPathComponent("unified-memory.json")
    _ = try invoke(
        ["--only-memory", "--occurrence", "1", "--warmup", "0", "--operations", "5", "-o", memory.path],
        executable: executable,
        environment: ["MEMORY_CHECK_PRELOAD_ENVIRONMENT": "1"]
    )
    let document = try object(memory)
    let row = records(document)[0]
    let result = row["result"] as! [String: Any]
    let allocation = row["provenance"] as! [String: Any]
    let resident = (row["residentWorker"] as! [String: Any])["provenance"] as! [String: Any]
    let commands = [allocation, resident].map { $0["commandLine"] as! [String] }
    let parent = document["provenance"] as! [String: Any]
    let publicCommand = parent["commandLine"] as! [String]
    try require(
        result["allocationEvents"] as? String == "5" && result["requestedBytes"] as? String == "640",
        "unified allocation traffic was not captured exactly"
    )
    try require(
        commands.allSatisfy { $0 == publicCommand } && publicCommand[1] == "--only-memory",
        "private transport arguments leaked into worker provenance"
    )
    let toolchain = parent["toolchain"] as? [String: String]
    let source = parent["toolchainSource"] as? String
    let timingProvenance = timingDocument["provenance"] as! [String: Any]
    try require(
        toolchain?["status"] == "known" && toolchain?["value"]?.hasPrefix("Swift ") == true
            && (source == "compilerRelease" || source == "compilerBuild")
            && [allocation, resident, timingProvenance].allSatisfy {
                $0["toolchain"] as? [String: String] == toolchain && $0["toolchainSource"] as? String == source
            },
        "timing and memory processes did not record the same compiler information"
    )

    let combinedPath = root.appendingPathComponent("combined.json")
    let quickTiming = ["--samples", "5", "--target-ms", "0.001", "--resamples", "10", "--max-iterations", "10"]
    let repeatedPath = root.appendingPathComponent("repeated-timing.json")
    let repeated = try invoke(
        quickTiming + [
            "--only-timing", "--observe-environment", "--filter", "allocate",
            "--worker-repetitions", "3", "-o", repeatedPath.path,
        ],
        executable: executable
    )
    let repeatedDocument = try object(repeatedPath)
    let repeatedUnits = (repeatedDocument["repeatedUnits"] as! [[String: Any]]).map { $0["repetitions"] as! [[String]] }
    let timeline = (repeatedDocument["executionOrder"] as! [[String: Any]]).map { $0["benchmarkID"] as! String }
    let passByID = Dictionary(uniqueKeysWithValues: repeatedUnits.flatMap { unit in
        unit.enumerated().flatMap { pass, members in members.map { ($0, pass) } }
    })
    let timelinePasses = timeline.map { passByID[$0]! }
    let firstInPass = Dictionary(zip(timelinePasses, timeline), uniquingKeysWith: { first, _ in first })
    let independentStarts = repeatedUnits[0].enumerated().map { pass, members in firstInPass[pass] == members[0] }
    let processByID = Dictionary(uniqueKeysWithValues: (repeatedDocument["benchmarks"] as! [[String: Any]]).map { record in
        let outcome = record["outcome"] as! [String: Any]
        let result = outcome["result"] as! [String: Any]
        let identity = result["identity"] as! [String: Any]
        return (record["id"] as! String, identity["processID"] as! String)
    })
    let workersByUnit = repeatedUnits.flatMap { unit in unit.map { Set($0.map { processByID[$0]! }) } }
    let workerSummaries = repeatedDocument["workerSummaries"] as! [[String: Any]]
    try checkTimingEnvironment(repeatedDocument)
    try require(
        repeatedUnits.map { $0.map(\.count) } == [[1, 1, 1], [2, 2, 2]]
            && timelinePasses == timelinePasses.sorted()
            && Set(independentStarts) == [false, true]
            && (repeatedDocument["comparisons"] as! [[String: Any]]).count == 3
            && workersByUnit.allSatisfy { $0.count == 1 } && Set(workersByUnit.flatMap { $0 }).count == 6
            && workerSummaries.count == 4
            && workerSummaries.last?["comparisonID"] != nil
            && workerSummaries.allSatisfy { $0["workerCount"] as? Int == 3 }
            && repeated.errors.contains("Running comparison [pass 3/3]")
            && repeated.output.contains("3 workers"),
        "timing repetitions did not preserve collection units and launch passes"
    )
    let nextTiming = root.appendingPathComponent("repeated-combined.json")
    _ = try invoke(
        quickTiming + ["--filter", "allocate", "--worker-repetitions", "2", "-o", nextTiming.path],
        executable: executable
    )
    let repeatedBundle = try object(nextTiming)
    try require(
        ((repeatedBundle["timing"] as! [String: Any])["benchmarks"] as! [[String: Any]]).count == 6
            && records(repeatedBundle["memory"] as! [String: Any]).count == 3,
        "combined collection repeated memory passes or lost repeated timing evidence"
    )
    for options in [["--in-process"], ["--only-memory"], ["--list"], ["--smoke"]] {
        let invalid = try invoke(options + ["--worker-repetitions", "2"], executable: executable, status: 64)
        try require(invalid.errors.contains("--worker-repetitions requires"), "timing repetition accepted with \(options)")
    }
    for mode in ["--list", "--smoke", "--only-memory"] {
        let invalid = try invoke([mode, "--observe-environment"], executable: executable, status: 64)
        try require(
            invalid.errors.contains("--observe-environment requires a full timing run."),
            "environment observation accepted with \(mode)"
        )
    }
    for mode in [[], ["--in-process"]] {
        let path = root.appendingPathComponent("unsupported-environment\(mode.first ?? "").json")
        _ = try invoke(
            ["--only-timing", "--observe-environment", "--filter", "gpu", "-o", path.path] + mode,
            executable: executable
        )
        try require(
            (object(path)["timingEnvironment"] as? [[String: Any]])?.isEmpty == true,
            "unsupported-only timing observation should be empty with \(mode)"
        )
    }
    _ = try invoke(
        quickTiming + ["--filter", "allocate", "--operations", "5", "--warmup", "0", "-o", combinedPath.path],
        executable: executable
    )
    let combined = try object(combinedPath)
    let combinedMemory = combined["memory"] as! [String: Any]
    let combinedTiming = combined["timing"] as! [String: Any]
    let combinedAllocation = results(combinedMemory)[0]
    try require(
        combined["kind"] as? String == "criterion-bundle" && combined["schemaVersion"] as? Int == 1
            && (combinedTiming["benchmarks"] as? [[String: Any]])?.map { $0["name"] as? String }
            == ["allocate", "comparison/allocate", "comparison/allocate"]
            && combinedMemory["status"] as? String == "complete"
            && combinedAllocation["allocationEvents"] as? String == result["allocationEvents"] as? String
            && combinedAllocation["requestedBytes"] as? String == result["requestedBytes"] as? String,
        "default collection did not write the timing and memory bundle"
    )

    let timingRecords = combinedTiming["benchmarks"] as! [[String: Any]]
    let memoryDescriptors = combinedMemory["selected"] as! [[String: Any]]
    try require(
        (timingRecords + memoryDescriptors).allSatisfy { record in
            let workload = record["workload"] as? [String: Any]
            return record["comparisonKey"] as? String == "fixture.allocate"
                && workload?["elementsPerOperation"] as? Int == 16
                && workload?["logicalBytesPerOperation"] as? Int == 128
                && workload?["settings"] as? [String: String] == ["scratch": "reused"]
        },
        "combined output lost workload metadata across workers or comparison name qualification"
    )
    let changedWorkload = root.appendingPathComponent("timing-workload-changed.json")
    let rejectedWorkload = try invoke(
        quickTiming + ["--only-timing", "--filter", "allocate", "-o", changedWorkload.path],
        executable: executable,
        environment: ["TIMING_CHANGE_WORKLOAD": "1"],
        status: 1
    )
    try require(
        rejectedWorkload.errors.contains("manifest mismatch")
            && !FileManager.default.fileExists(atPath: changedWorkload.path),
        "timing accepted changed workload metadata in a fresh worker"
    )

    let original = try Data(contentsOf: combinedPath)
    let sidecar = combinedPath.deletingPathExtension().appendingPathExtension("partial.json")
    let earlierRecovery = Data("previous recovery".utf8)
    try earlierRecovery.write(to: sidecar)
    let numbered = combinedPath.deletingPathExtension().appendingPathExtension("partial-2.json")
    let combinedArguments = quickTiming + ["--filter", "allocate", "--filter", "async", "--force", "-o", combinedPath.path]
    let failed = try invoke(
        combinedArguments,
        executable: executable,
        environment: ["MEMORY_FAIL_RSS": "1"],
        status: 1
    )
    try require(failed.errors.contains("Benchmark bundle JSON recovered to: \(numbered.path)"), failed.errors)
    let recoveredBundle = try object(numbered)
    let recoveredMemory = recoveredBundle["memory"] as! [String: Any]
    let recoveredTiming = recoveredBundle["timing"] as! [String: Any]
    try require(
        Data(contentsOf: combinedPath) == original
            && Data(contentsOf: sidecar) == earlierRecovery
            && (recoveredTiming["benchmarks"] as? [[String: Any]])?.count == 4
            && recoveredMemory["status"] as? String == "incomplete" && records(recoveredMemory).count == 1,
        "failed combined run replaced a bundle or lost completed evidence"
    )

    let ready = root.appendingPathComponent("combined-rss-ready.pid")
    _ = try invoke(
        combinedArguments,
        executable: executable,
        environment: ["MEMORY_WAIT_READY": ready.path, "MEMORY_WAIT_RSS": "1"],
        status: 1,
        interruptWhenReady: ready,
        interruptSignal: SIGHUP,
        diagnostics: .disconnectedPipe
    )
    let interrupted = try object(combinedPath.deletingPathExtension().appendingPathExtension("partial-3.json"))
    let interruptedMemory = interrupted["memory"] as! [String: Any]
    let interruptedTiming = interrupted["timing"] as! [String: Any]
    let interruption = interruptedMemory["failure"] as? [String: Any]
    try require(
        Data(contentsOf: combinedPath) == original && Data(contentsOf: sidecar) == earlierRecovery
            && equal(object(numbered), recoveredBundle)
            && (interruptedTiming["benchmarks"] as? [[String: Any]])?.count == 4
            && interruptedMemory["status"] as? String == "incomplete" && records(interruptedMemory).count == 1
            && interruption?["occurrence"] as? Int == 2 && interruption?["message"] as? String == "interrupted",
        "interrupted memory phase replaced prior evidence or lost the completed prefix"
    )
    let interruptedWorker = try readWorkerMarker(at: ready)
    try require(kill(interruptedWorker.pid, 0) == -1 && errno == ESRCH, "interrupted combined RSS worker still exists")
    try require(!FileManager.default.fileExists(atPath: interruptedWorker.transport.path), "combined RSS transport survived")

    let race = root.appendingPathComponent("combined-occupied.json")
    let raceSidecar = root.appendingPathComponent("combined-occupied.partial.json")
    let occupied = try invoke(
        quickTiming + ["--filter", "allocate", "-o", race.path],
        executable: executable,
        environment: ["MEMORY_OCCUPY_OUTPUT": race.path],
        status: 1
    )
    let complete = try object(raceSidecar)
    let completeTiming = complete["timing"] as! [String: Any]
    let completeMemory = complete["memory"] as! [String: Any]
    try require(
        occupied.errors.contains("cannot publish benchmark results to \(race.path)")
            && occupied.errors.contains("Benchmark bundle JSON recovered to: \(raceSidecar.path)")
            && Data(contentsOf: race) == Data("occupied".utf8)
            && (completeTiming["benchmarks"] as? [[String: Any]])?.count == 3
            && completeMemory["status"] as? String == "complete" && records(completeMemory).count == 3,
        "failed combined publication replaced the destination or lost complete evidence"
    )

    let partial = root.appendingPathComponent("unified-partial.json")
    _ = try invoke(
        ["--only-memory", "--filter", "allocate", "--filter", "async", "--force", "--output", partial.path],
        executable: executable,
        environment: ["MEMORY_FAIL_RSS": "1"],
        status: 1
    )
    try require(records(object(partial)).count == 1, "unified memory failure lost the completed prefix")

    #if os(Linux)
        let mixed = benchmarkBinary.deletingLastPathComponent().appendingPathComponent("MixedBenchmarks").path
        for arguments in [
            [], ["--only-timing", "--smoke"], ["--only-timing", "--in-process"],
            ["--only-memory"], ["--criterion-rss-worker"], ["--criterion-memory-worker"],
        ] {
            let mixedResult = try invoke(arguments, executable: mixed, status: 1)
            try require(
                mixedResult.errors.contains("benchmark executable defines allocator symbol")
                    && mixedResult.errors.contains("Remove linked allocator overrides")
                    && !mixedResult.output.contains("MIXED SUITE CONSTRUCTED"),
                "mixed executable reached benchmark dispatch"
            )
        }
        let name = "libCriterionMemoryInterposer.so"
        let deployed = root.appendingPathComponent("deployment with spaces:and colon")
        try FileManager.default.createDirectory(at: deployed, withIntermediateDirectories: false)
        let standalone = deployed.appendingPathComponent("bench")
        try FileManager.default.copyItem(at: benchmarkBinary, to: standalone)
        let library = deployed.appendingPathComponent(name)
        let missingAllocator = root.appendingPathComponent("missing-allocator.json")
        let timingOnly = root.appendingPathComponent("timing-without-allocator.json")
        _ = try invoke(["--only-timing", "--smoke", "--filter", "async"], executable: standalone.path)
        _ = try invoke(["--only-memory", "--list"], executable: standalone.path)
        _ = try invoke(
            quickTiming + ["--only-timing", "--filter", "async", "-o", timingOnly.path], executable: standalone.path
        )
        let timingWithoutAllocator = try object(timingOnly)["benchmarks"] as! [[String: Any]]
        try require(
            timingWithoutAllocator.count == 1 && timingWithoutAllocator[0]["name"] as? String == "async"
                && (timingWithoutAllocator[0]["outcome"] as? [String: Any])?["result"] != nil,
            "missing timing result"
        )
        let missing = try invoke(
            ["--only-memory", "--occurrence", "1", "-o", missingAllocator.path], executable: standalone.path, status: 1
        )
        try require(
            missing.errors.contains("missing allocator library")
                && missing.errors.contains(library.path)
                && missing.errors.contains("swift build -c release --product CriterionMemoryInterposer")
                && !missing.errors.contains("--only-timing")
                && !FileManager.default.fileExists(atPath: missingAllocator.path),
            "missing allocator reached collection"
        )
        let missingCombined = try invoke(
            quickTiming + ["--filter", "allocate", "-o", missingAllocator.path], executable: standalone.path, status: 1
        )
        try require(
            missingCombined.errors.contains("missing allocator library")
                && missingCombined.errors.contains("--only-timing to skip memory")
                && !missingCombined.errors.contains("Running")
                && !FileManager.default.fileExists(atPath: missingAllocator.path),
            "combined run measured timing before checking the memory prerequisite"
        )
        try Data("invalid shared library".utf8).write(to: library)
        let invalid = root.appendingPathComponent("invalid-allocator.json")
        let invalidSetup = root.appendingPathComponent("invalid-allocator-setup.txt")
        try Data().write(to: invalidSetup)
        let rejected = try invoke(
            ["--only-memory", "--occurrence", "1", "-o", invalid.path],
            executable: standalone.path,
            environment: ["MEMORY_SETUP_LOG": invalidSetup.path],
            status: 1
        )
        try require(
            rejected.errors.contains("expected allocator library is missing")
                && records(object(invalid)).isEmpty && Data(contentsOf: invalidSetup).isEmpty,
            "an invalid allocator reached setup or produced a result"
        )
        try FileManager.default.removeItem(at: library)
        let stale = benchmarkBinary.deletingLastPathComponent().appendingPathComponent("libStaleCriterionMemoryInterposer.so")
        try FileManager.default.copyItem(at: stale, to: library)
        let staleOutput = root.appendingPathComponent("stale-allocator.json")
        let mismatch = try invoke(
            ["--only-memory", "--occurrence", "1", "-o", staleOutput.path],
            executable: standalone.path,
            environment: ["MEMORY_SETUP_LOG": invalidSetup.path],
            status: 1
        )
        try require(
            mismatch.errors.contains("allocator library revision mismatch")
                && mismatch.errors.contains("Rebuild it with swift build -c release --product CriterionMemoryInterposer")
                && records(object(staleOutput)).isEmpty && Data(contentsOf: invalidSetup).isEmpty,
            "an outdated allocator reached setup or produced a result"
        )
        try FileManager.default.removeItem(at: library)
        let provider = benchmarkBinary.deletingLastPathComponent().appendingPathComponent(name)
        try FileManager.default.copyItem(at: provider, to: library)
        let portable = root.appendingPathComponent("portable.json")
        _ = try invoke(["--only-memory", "--occurrence", "1", "-o", portable.path], executable: standalone.path)
        try require(results(object(portable))[0]["allocationEvents"] as? String == "1", "relocated interposer")

        let replacement = deployed.appendingPathComponent("replacement.so")
        try FileManager.default.copyItem(at: provider, to: replacement)
        let changed = root.appendingPathComponent("changed-allocator.json")
        let rebuild = try invoke(
            ["--only-memory", "--occurrence", "2", "-o", changed.path],
            executable: standalone.path,
            environment: ["MEMORY_ALLOCATOR_PATH": library.path, "MEMORY_REPLACE_ALLOCATOR": replacement.path],
            status: 1
        )
        try require(
            rebuild.errors.contains("allocator library changed during collection")
                && !FileManager.default.fileExists(atPath: changed.path) && !rebuild.errors.contains("Memory JSON"),
            "changed allocator library published evidence"
        )

        let stray = try invoke(
            ["--only-timing", "--smoke"],
            executable: executable,
            environment: ["LD_PRELOAD": provider.path],
            status: 1
        )
        try require(stray.errors.contains("outside the allocation worker"), "timing proceeded with interposer loaded")
    #endif
}

func checkDisturbedTimingWorker(at root: URL) throws {
    let path = root.appendingPathComponent("timing-with-slow-worker.json")
    let arguments = [
        "--only-timing", "--worker-repetitions", "5", "--samples", "8", "--target-ms", "8",
        "--resamples", "50", "-o", path.path,
    ]
    // Transport paths use a zero-based pass index.
    let environment = ["TIMING_DISTURB_PASS": "2"]
    let completed = try invoke(arguments, executable: benchmarkBinary.path, environment: environment)
    let document = try object(path)
    let summaries = document["workerSummaries"] as! [[String: Any]]
    let summary = summaries[0]
    let median = summary["median"] as! Double
    let range = summary["range"] as! [Double]
    try require(
        summary["unusualPasses"] as? [Int] == [3]
            && median < 4_000_000 && range[1] > 7_000_000
            && completed.output.contains("unusual passes 3"),
        "sustained slow worker was dropped or hidden from the repeated timing estimate"
    )

    let original = try Data(contentsOf: path)
    let failed = try invoke(
        arguments + ["--force"],
        executable: benchmarkBinary.path,
        environment: environment.merging(["TIMING_FAIL_DISTURBED_PASS": "1"]) { _, replacement in replacement },
        status: 1
    )
    try require(
        failed.errors.contains("worker-delay [collection unit 1, pass 3/5]")
            && !failed.errors.contains("pass 4/5")
            && Data(contentsOf: path) == original,
        "a late worker failure lost its pass number or replaced prior evidence"
    )
    let recovered = try timingRecoveryURL(failed.errors)
    defer { try? FileManager.default.removeItem(at: recovered) }
    try require(
        recovered.path == root.appendingPathComponent("timing-with-slow-worker.partial.json").path,
        "timing failure recovery was not saved beside the requested output"
    )
    try require(
        (object(recovered)["completed"] as? [[String: Any]])?.count == 2,
        "timing failure lost the two completed worker passes"
    )
}

func timingRecoveryURL(_ errors: String) throws -> URL {
    let prefix = "Incomplete benchmark JSON recovered to: "
    guard let line = errors.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
        throw CheckFailure(description: "timing failure did not recover evidence: \(errors)")
    }
    return URL(fileURLWithPath: String(line.dropFirst(prefix.count)))
}

func checkTimingEnvironment(_ document: [String: Any]) throws {
    let benchmarks = document["benchmarks"] as! [[String: Any]]
    let timeline = document["executionOrder"] as! [[String: Any]]
    let identities = Dictionary(uniqueKeysWithValues: benchmarks.compactMap { record -> (String, String)? in
        let outcome = record["outcome"] as! [String: Any]
        guard let result = outcome["result"] as? [String: Any], let identity = result["identity"] as? [String: Any]
        else { return nil }
        return (record["id"] as! String, identity["runID"] as! String)
    })
    var seen = Set<String>()
    let ordered = timeline.compactMap { identities[$0["benchmarkID"] as! String] }.filter { seen.insert($0).inserted }
    guard let observations = document["timingEnvironment"] as? [[String: Any]] else {
        throw CheckFailure(description: "timing environment is missing")
    }
    #if os(Linux)
        let platform = "linux"
    #else
        let platform = "macOS"
    #endif
    try require(
        observations.compactMap { ($0["identity"] as? [String: Any])?["runID"] as? String } == ordered
            && observations.allSatisfy {
                ($0["before"] as? [String: Any])?[platform] != nil && ($0["after"] as? [String: Any])?[platform] != nil
            },
        "timing environment does not describe the completed processes in launch order"
    )
}

func checkShuffledTimingRecovery(at root: URL) throws {
    let output = root.appendingPathComponent("interrupted-combined.json")
    let existing = Data("previous results".utf8)
    let arguments = [
        "--samples", "5", "--target-ms", "0.001", "--resamples", "10", "--observe-environment",
        "--filter", "allocate", "--filter", "async", "--filter", "gpu",
        "--worker-repetitions", "3", "--seed", "1", "--round-seed", "18446744073709551615", "-o", output.path,
    ]
    for mode in [["--only-timing"], ["--force"]] {
        let combined = mode == ["--force"]
        if combined {
            try existing.write(to: output)
        }
        let result = try invoke(
            arguments + mode,
            executable: benchmarkBinary.path,
            environment: ["TIMING_FAIL_REQUEST": "1.0.request.json"],
            status: 1
        )
        try require(
            result.errors.contains("allocate [collection unit 1, pass 2/3]: operation")
                && result.errors.contains("Recovering 6 completed collection units.")
                && !result.errors.contains("pass 3/3")
                && !result.output.split(separator: "\n").contains("Memory"),
            "collection continued after the timing failure or lost its diagnostic"
        )
        if combined {
            try require(Data(contentsOf: output) == existing, "combined failure changed the forced destination")
        } else {
            try require(!FileManager.default.fileExists(atPath: output.path), "timing failure published to the requested path")
        }

        let url = try timingRecoveryURL(result.errors)
        defer { try? FileManager.default.removeItem(at: url) }
        try require(
            url.path == root.appendingPathComponent("interrupted-combined.partial.json").path,
            "shuffled failure recovery was not saved beside the requested output"
        )
        let recovery = try object(url)
        let selection = recovery["selected"] as! [[String: Any]]
        let completed = recovery["completed"] as! [[String: Any]]
        let visits = completed.map { $0["visit"] as! [String: Int] }
        let failure = recovery["failure"] as! [String: Any]
        let evidence = recovery["evidence"] as! [String: Any]
        try checkTimingEnvironment(evidence)
        let benchmarks = evidence["benchmarks"] as! [[String: Any]]
        let comparisons = evidence["comparisons"] as! [[String: Any]]
        let ordering = recovery["comparisonOrderingOverride"] as? [String: String]
        try require(
            recovery["kind"] as? String == "criterion-timing-recovery"
                && recovery["workerRepetitions"] as? Int == 3 && selection.compactMap { $0["unit"] as? Int } == [1, 2, 6, 10]
                && ordering?["seed"] == "18446744073709551615",
            "timing recovery lost the original plan"
        )
        try require(
            visits.compactMap { $0["unit"] } == [10, 6, 2, 1, 2, 6]
                && visits.compactMap { $0["pass"] } == [1, 1, 1, 1, 2, 2]
                && failure["visit"] as? [String: Int] == ["unit": 1, "pass": 2],
            "timing recovery did not retain the exact prefix of the shuffled schedule"
        )
        try require(
            completed.flatMap { $0["members"] as! [String] } == benchmarks.compactMap { $0["id"] as? String }
                && comparisons.count == 1 && (comparisons[0]["rounds"] as? [[String: Any]])?.count == 5
                && evidence["workerSummaries"] == nil,
            "timing recovery lost matched rounds or pooled the uneven prefix"
        )
    }

    // Drop diagnostics during a combined run's second pass, while a matched
    // comparison is in flight. Its first pass is part of the retained prefix.
    let ready = root.appendingPathComponent("interrupted-timing.pid")
    let interrupted = try invoke(
        arguments + ["--force"],
        executable: benchmarkBinary.path,
        environment: ["TIMING_WAIT_REQUEST": "1.9.request.json", "TIMING_WAIT_READY": ready.path],
        status: 1,
        interruptWhenReady: ready,
        interruptSignal: SIGHUP,
        diagnostics: .disconnectedPipe
    )
    let sidecar = root.appendingPathComponent("interrupted-combined.partial.json")
    let recovery = try object(sidecar)
    let completed = recovery["completed"] as! [[String: Any]]
    let visits = completed.map { $0["visit"] as! [String: Int] }
    let interruption = recovery["interruption"] as! [String: Any]
    let evidence = recovery["evidence"] as! [String: Any]
    try checkTimingEnvironment(evidence)
    let comparisons = evidence["comparisons"] as! [[String: Any]]
    let worker = try readWorkerMarker(at: ready)
    try require(
        recovery["failure"] == nil && interruption["nextVisit"] as? [String: Int] == ["unit": 10, "pass": 2]
            && visits.compactMap { $0["unit"] } == [10, 6, 2, 1, 2, 6, 1]
            && visits.compactMap { $0["pass"] } == [1, 1, 1, 1, 2, 2, 2]
            && comparisons.count == 1 && (comparisons[0]["rounds"] as? [[String: Any]])?.count == 5,
        "interrupted timing run lost completed visits or included the active comparison"
    )
    try require(
        Data(contentsOf: output) == existing && !interrupted.output.split(separator: "\n").contains("Memory"),
        "interrupted timing run changed the destination or proceeded to memory"
    )
    try require(kill(worker.pid, 0) == -1 && errno == ESRCH, "interrupted timing worker still exists")
    try require(!FileManager.default.fileExists(atPath: worker.transport.path), "interrupted timing transport survived")
}

func checkMeasurementBoundaries(at root: URL) throws {
    let operations = 5
    let traffic = root.appendingPathComponent("scoped-allocations.json")
    _ = try invoke(
        ["--operations", String(operations), "--warmup", "1", "-o", traffic.path],
        environment: ["MEMORY_CHECK_SCOPED_ALLOCATIONS": "1"]
    )
    let measuredTraffic = try results(object(traffic))
    try require(
        measuredTraffic.compactMap { $0["name"] as? String } == ["output", "async-empty", "async-allocate"],
        "missing scoped allocation results"
    )
    let counts = measuredTraffic.map { result in
        (events: UInt64(result["allocationEvents"] as! String)!, bytes: UInt64(result["requestedBytes"] as! String)!)
    }
    try require(counts[0].bytes >= UInt64(operations * 333), "output destruction escaped the allocation scope")
    let empty = counts[1]
    let allocating = counts[2]
    try require(
        allocating.events == empty.events + UInt64(operations)
            && allocating.bytes == empty.bytes + UInt64(operations * 256),
        "async allocation delta was not exact: empty \(empty), allocating \(allocating)"
    )

    let output = root.appendingPathComponent("rss-boundary.json")
    let log = root.appendingPathComponent("rss-after-teardown.txt")
    let collection = try invoke(["--warmup", "0", "-o", output.path], environment: ["MEMORY_RSS_TEARDOWN_LOG": log.path])
    let resident = try records(object(output))[0]["residentWorker"] as! [String: Any]
    let measured = UInt64(resident["processPeakResidentBytes"] as! String)!
    let duringTeardown = try UInt64(String(contentsOf: log, encoding: .utf8))!
    try require(
        measured >= 96 * 1024 * 1024 && duringTeardown > measured + 32 * 1024 * 1024,
        "process RSS missed the earlier peak or included teardown: peak \(measured), teardown \(duringTeardown)"
    )
    let window = resident["window"] as! [String: Any]

    #if os(Linux)
        if window["status"] as? String == "available" {
            let value = window["value"] as! [String: Any]
            let baseline = UInt64(value["baselineBytes"] as! String)!
            let peak = UInt64(value["peakBytes"] as! String)!
            try require(
                baseline > 0 && peak >= baseline + 44 * 1024 * 1024 && peak < measured - 32 * 1024 * 1024
                    && peak <= baseline + 60 * 1024 * 1024
                    && value["method"] as? String == "linux-vmhwm-setup-through-operations-v1",
                "RSS window missed setup or the transient operation, or included teardown"
            )
            try require(
                collection.output.contains("RSS window: baseline \(baseline) bytes; peak increase \(peak - baseline) bytes"),
                "missing RSS window metrics in command output"
            )
        } else {
            try require(
                window["status"] as? String == "unavailable"
                    && window["reason"] as? String == "cannot reset peak RSS using /proc/self/clear_refs"
                    && collection.output.contains("RSS window: unavailable"),
                "expected an RSS window or an unavailable reset"
            )
        }
    #else
        try require(
            window["status"] as? String == "unavailable"
                && window["reason"] as? String == "platform does not expose a resettable RSS high-water mark"
                && collection.output.contains("RSS window: unavailable"),
            "expected explicit RSS window unavailability on macOS"
        )
    #endif

    #if os(Linux)
        let invalid = root.appendingPathComponent("invalid-capacity.json")
        let teardown = root.appendingPathComponent("invalid-capacity-teardown.txt")
        let result = try invoke(
            ["--warmup", "0", "-o", invalid.path],
            environment: ["CRITERION_MEMORY_TEST_LEDGER_LIMIT": "65536", "MEMORY_CAPACITY_TEARDOWN_LOG": teardown.path],
            status: 1
        )
        let document = try object(invalid)
        try require(
            result.errors.contains("allocation ledger could not grow")
                && document["status"] as? String == "incomplete" && records(document).isEmpty
                && String(contentsOf: teardown, encoding: .utf8) == "teardown",
            "invalid backend evidence escaped or skipped teardown"
        )
    #endif
}

func runChecks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("criterion-memory-integration-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let log = root.appendingPathComponent("setup.log")
    try Data().write(to: log)
    let environment = ["MEMORY_SETUP_LOG": log.path]
    func setupLog() throws -> String {
        try String(contentsOf: log, encoding: .utf8)
    }

    let linked = root.appendingPathComponent("linked-memory")
    try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: benchmarkBinary.path)
    _ = try invoke(["--only-memory", "--occurrence", "1", "--operations", "1"], executable: linked.path)

    let help = try invoke(["--operations=5", "-h", "--help"], environment: environment)
    try require(
        help.output.contains("USAGE: Benchmarks") && !help.output.contains("--criterion-memory-worker"),
        "public help"
    )
    let completion = try invoke(["--generate-completion-script", "zsh"], executable: benchmarkBinary.path, environment: environment)
    try require(completion.output.hasPrefix("#compdef Benchmarks\n"), "completion uses the executable name")
    let listing = try invoke(["--list"], environment: environment)
    try require(
        listing.output.contains("comparison/allocate [occurrence 10]")
            && listing.output.contains("comparison/allocate [occurrence 11]"),
        "duplicate selectors"
    )
    try require(setupLog() == "", "help, completion or list ran setup")

    for args in [
        ["--operations", "0"],
        ["--warmup", "-1"],
        ["--operations", "9007199254740992"],
        ["--filter", "missing"],
        ["--occurrence", "999"],
        ["--unknown"],
        ["--force"],
        ["--timeout", "0"],
        ["--list", "--force", "--output", "a.json"],
    ] {
        _ = try invoke(args, environment: environment, status: 64)
    }
    try require(setupLog() == "", "invalid arguments ran setup")

    let output = root.appendingPathComponent("success.json")
    let completed = try invoke(
        [
            "--filter",
            "allocate",
            "--filter",
            "async",
            "--filter",
            "gpu",
            "--operations",
            "3",
            "--operations=5",
            "--warmup",
            "2",
            "--output",
            root.appendingPathComponent("superseded.json").path,
            "--force",
            "-fo",
            output.path,
        ],
        environment: environment
    )
    try require(
        !FileManager.default.fileExists(atPath: root.appendingPathComponent("superseded.json").path),
        "last output wins"
    )
    let document = try object(output)
    try require(
        document["kind"] as? String == "criterion-memory"
            && document["schemaVersion"] as? Int == 1
            && document["status"] as? String == "complete",
        "memory envelope"
    )
    let selectors = records(document).map { ($0["descriptor"] as! [String: Any])["occurrence"] as! Int }
    try require(selectors == [1, 2, 6, 10, 11], "selection and duplicate retention")
    let measured = results(document)
    var processes = measured.map { ($0["identity"] as! [String: Any])["processID"] as! String }
    for row in records(document) where row["result"] != nil {
        let resident = row["residentWorker"] as! [String: Any]
        let allocation = row["result"] as! [String: Any]
        let provenance = resident["provenance"] as! [String: Any]
        try require(
            UInt64(resident["processPeakResidentBytes"] as? String ?? "") ?? 0 > 0
                && resident["residentSource"] is String
                && resident["window"] is [String: Any]
                && allocation["processPeakResidentBytes"] == nil && allocation["residentSource"] == nil
                && allocation["window"] == nil,
            "peak RSS was not scoped to its worker"
        )
        processes.append((provenance["identity"] as! [String: Any])["processID"] as! String)
    }
    try require(Set(processes).count == 8, "workers reused a process")
    let parentProcess = ((document["provenance"] as! [String: Any])["identity"] as! [String: Any])["processID"] as! String
    try require(!processes.contains(parentProcess), "parent measured itself")

    for result in measured {
        let configuration = result["configuration"] as! [String: Any]
        try require(
            configuration["operations"] as? Int == 5 && configuration["warmup"] as? Int == 2,
            "effective counts"
        )
        try require(result["allocationEvents"] is String && result["requestedBytes"] is String, "integer encoding")
        if (result["name"] as! String).hasSuffix("allocate") {
            try require(
                result["allocationEvents"] as? String == "5" && result["requestedBytes"] as? String == "640",
                "known allocations must be exact"
            )
        }
        let heap = result["heap"] as! [String: Any]
        #if os(macOS)
            try require(
                heap["status"] as? String == "unavailable" && result["ledgerCapacity"] == nil,
                "macOS heap capability"
            )
        #else
            let slots = result["ledgerCapacity"] as? Int ?? 0
            try require(
                heap["status"] as? String == "available" && slots >= 4096 && slots & (slots - 1) == 0,
                "Linux heap capability"
            )
        #endif
    }

    try require(
        setupLog().split(separator: "\n").map(String.init) == [
            "allocate", "allocate", "async", "async", "allocate", "allocate", "allocate", "allocate",
        ],
        "unselected/parent setup or deduplication"
    )
    try require(
        completed.output.components(separatedBy: "comparison/allocate [occurrence 10] [baseline]:").count == 2,
        "repeated output row"
    )
    try require(!completed.output.contains("Running") && completed.errors.contains("Running"), "status channel")

    _ = try invoke(["--occurrence", "6"], environment: environment)

    // The same fixture must be set up, run and torn down exactly once in each
    // worker. Exercise sync and awaited work with default and zero warmup.
    for occurrence in [1, 2] {
        for warmup in [0, 1] {
            let trace = root.appendingPathComponent("trace-\(occurrence)-\(warmup).txt")
            let path = root.appendingPathComponent("trace-\(occurrence)-\(warmup).json")
            let flags = warmup == 0 ? ["--warmup", "0"] : []
            _ = try invoke(
                ["--occurrence", "\(occurrence)", "--operations", "3", "-o", path.path] + flags,
                environment: ["MEMORY_LIFECYCLE_LOG": trace.path]
            )
            let row = try records(object(path))[0]
            let allocation = row["result"] as! [String: Any]
            let rss = row["residentWorker"] as! [String: Any]
            let expected = [allocation, rss].flatMap { evidence in
                let pid = evidence["processIdentifier"] as! Int
                return (["setup"] + Array(repeating: "operation", count: 3 + warmup) + ["teardown"])
                    .map { "\(pid) \($0)" }
            }
            let observed = try String(contentsOf: trace, encoding: .utf8).split(separator: "\n")
            let roles = observed.map { $0.suffix(1) }
            try require(
                observed.map { String($0.dropLast(2)) } == expected
                    && Array(roles.prefix(5 + warmup)) == Array(roles.suffix(5 + warmup)),
                "allocation and RSS lifecycle or thread role mismatch"
            )
        }
    }

    let before = try setupLog()
    _ = try invoke(["--filter", "allocate", "--output", output.path], environment: environment, status: 1)
    _ = try invoke(
        ["--filter", "allocate", "--output", root.appendingPathComponent("missing/out.json").path],
        environment: environment,
        status: 1
    )
    try require(setupLog() == before && equal(object(output), document), "preflight protection")

    let preserved = try Data(contentsOf: output)
    let forceFailure = try invoke(
        ["--filter", "failure", "--force", "--output", output.path],
        environment: environment,
        status: 1
    )
    let sidecar = root.appendingPathComponent("success.partial.json")
    try require(
        Data(contentsOf: output) == preserved
            && forceFailure.errors.contains("Memory JSON recovered to: \(sidecar.path)")
            && object(sidecar)["status"] as? String == "incomplete",
        "forced memory failure replaced the output or lost its incomplete evidence"
    )

    _ = try invoke(["--filter", "allocate", "-f", "-o", output.path], environment: environment)
    try require(
        object(output)["status"] as? String == "complete" && !equal(object(output), document),
        "forced memory replacement"
    )

    let selected = root.appendingPathComponent("selected.json")
    _ = try invoke(["--occurrence", "11", "--output", selected.path], environment: environment)
    try require(records(object(selected)).count == 1, "occurrence selector")

    let partial = root.appendingPathComponent("partial.json")
    _ = try invoke(
        ["--filter", "allocate", "--filter", "failure", "--filter", "after", "--output", partial.path],
        environment: environment,
        status: 1
    )
    let partialDocument = try object(partial)
    try require(
        (partialDocument["failure"] as! [String: Any])["message"] as? String == "allocation worker 4: operation",
        "worker diagnostic missing from evidence"
    )
    try require(
        partialDocument["status"] as? String == "incomplete"
            && records(partialDocument).count == 1
            && (partialDocument["failure"] as! [String: Any])["occurrence"] as? Int == 4,
        "completed prefix preservation"
    )
    try require(!setupLog().split(separator: "\n").contains("after"), "continued after failure")

    let partialRSS = root.appendingPathComponent("partial-rss.json")
    let failedRSS = try invoke(
        ["--filter", "allocate", "--filter", "async", "--filter", "after", "--output", partialRSS.path],
        environment: ["MEMORY_FAIL_RSS": "1"],
        status: 1
    )
    let partialRSSDocument = try object(partialRSS)
    try require(
        records(partialRSSDocument).count == 1
            && (partialRSSDocument["failure"] as! [String: Any])["occurrence"] as? Int == 2
            && failedRSS.errors.contains("RSS worker 2:")
            && failedRSS.errors.contains("teardown"),
        "RSS failure published half a measurement or lost completed evidence"
    )

    let blank = root.appendingPathComponent("blank.json")
    _ = try invoke(
        ["--filter", "allocate", "--filter", "failure", "--output", blank.path],
        environment: environment.merging(["MEMORY_BLANK_FAILURE": "1"]) { _, value in value },
        status: 1
    )
    let blankDocument = try object(blank)
    try require(
        blankDocument["status"] as? String == "incomplete"
            && records(blankDocument).count == 1
            && !((blankDocument["failure"] as! [String: Any])["message"] as! String).isEmpty,
        "blank worker error lost completed evidence"
    )

    let timeout = root.appendingPathComponent("timeout.json")
    let started = Date()
    _ = try invoke(
        ["--filter", "allocate", "--filter", "output", "--timeout", "1", "--output", timeout.path],
        environment: environment.merging(["MEMORY_HANG": "1"]) { _, value in value },
        status: 1
    )
    try require(Date().timeIntervalSince(started) < 60, "timed-out worker was not terminated promptly")
    let timedOut = try object(timeout)
    try require(
        timedOut["status"] as? String == "incomplete"
            && records(timedOut).count == 1
            && ((timedOut["failure"] as! [String: Any])["message"] as! String).contains("--timeout 1 s"),
        "worker timeout must fail the run and keep earlier records"
    )

    let crashed = root.appendingPathComponent("crashed.json")
    _ = try invoke(["--filter", "crash", "--output", crashed.path], environment: environment, status: 1)
    try require(records(object(crashed)).isEmpty, "crash fabricated evidence")

    let mismatch = root.appendingPathComponent("mismatch.json")
    let beforeMismatch = try setupLog()
    _ = try invoke(
        ["--filter", "allocate", "--output", mismatch.path],
        environment: environment.merging(["MEMORY_CHANGE_MANIFEST": "1"]) { _, value in value },
        status: 1
    )
    try require(
        setupLog() == beforeMismatch && object(mismatch)["status"] as? String == "incomplete",
        "manifest mismatch reached setup"
    )
    let rssMismatch = root.appendingPathComponent("rss-mismatch.json")
    let beforeRSSMismatch = try setupLog()
    _ = try invoke(
        ["--occurrence", "1", "--output", rssMismatch.path],
        environment: environment.merging(["MEMORY_CHANGE_RSS_MANIFEST": "1"]) { _, value in value },
        status: 1
    )
    try require(
        setupLog() == beforeRSSMismatch + "allocate\n" && records(object(rssMismatch)).isEmpty,
        "RSS manifest mismatch reached RSS setup or published a half-result"
    )

    let factoryFailure = root.appendingPathComponent("rss-factory-failure.json")
    let beforeFactoryFailure = try setupLog()
    _ = try invoke(
        ["--occurrence", "1", "--output", factoryFailure.path],
        environment: environment.merging(["MEMORY_FAIL_RSS_FACTORY": "1"]) { _, value in value },
        status: 1
    )
    let failedFactoryDocument = try object(factoryFailure)
    let failure = failedFactoryDocument["failure"] as? [String: Any]
    try require(
        setupLog() == beforeFactoryFailure + "allocate\n"
            && records(failedFactoryDocument).isEmpty
            && (failure?["message"] as? String)?.contains("RSS suite factory failed") == true,
        "RSS suite factory failure lost its diagnostic or published a half-result"
    )

    let noisy = root.appendingPathComponent("noisy.json")
    let noise = try invoke(["--filter", "noisy", "--output", noisy.path], environment: environment)
    try require(
        noise.output.contains("BENCHMARK STDOUT IS NOT JSON") && object(noisy)["status"] as? String == "complete",
        "stdout corrupted protocol"
    )

    func recoveryURL(_ diagnostics: String) throws -> URL {
        let prefix = "Memory JSON recovered to: "
        guard let line = diagnostics.split(separator: "\n").first(where: { $0.hasPrefix(prefix) }) else {
            throw CheckFailure(description: diagnostics)
        }
        return URL(fileURLWithPath: String(line.dropFirst(prefix.count)))
    }

    let race = root.appendingPathComponent("occupied.json")
    let recovery = try invoke(
        ["--occurrence", "1", "--output", race.path],
        environment: environment.merging(["MEMORY_OCCUPY_OUTPUT": race.path]) { _, value in value },
        status: 1
    )
    try require(String(contentsOf: race, encoding: .utf8) == "occupied", "publication replaced existing destination")
    let recovered = try recoveryURL(recovery.errors)
    try require(
        recovered.path == root.appendingPathComponent("occupied.partial.json").path
            && object(recovered)["status"] as? String == "complete",
        "memory publication failure did not recover complete evidence beside the output"
    )
    try FileManager.default.removeItem(at: recovered)

    let failedRecovery = try invoke(["--filter", "failure"], environment: environment, status: 1)
    let recoveredFailure = try recoveryURL(failedRecovery.errors)
    try require(object(recoveredFailure)["status"] as? String == "incomplete", "incomplete recovery")
    try FileManager.default.removeItem(at: recoveredFailure)

    let ready = root.appendingPathComponent("ready.pid")
    let interrupted = try invoke(
        ["--occurrence", "2", "--operations", "1", "--warmup", "0"],
        environment: environment.merging(["MEMORY_WAIT_READY": ready.path]) { _, value in value },
        status: 1,
        interruptWhenReady: ready
    )
    let interruptedRecovery = try recoveryURL(interrupted.errors)
    try require(
        object(interruptedRecovery)["status"] as? String == "incomplete"
            && records(object(interruptedRecovery)).isEmpty,
        "cancelled worker produced a measurement"
    )
    let childPID = try readWorkerMarker(at: ready).pid
    try require(kill(childPID, 0) == -1 && errno == ESRCH, "cancelled worker still exists")
    try FileManager.default.removeItem(at: interruptedRecovery)

    // A read-only stderr models write failure. A pipe can also lose its reader mid-run.
    for diagnostics in Diagnostics.allCases {
        let name = "hangup-\(diagnostics.rawValue)"
        let hangupReady = root.appendingPathComponent("\(name)-ready.pid")
        let hangupOutput = root.appendingPathComponent("\(name).json")
        let hangupArguments = ["--filter", "allocate", "--filter", "async", "--filter", "after"]
            + ["--operations", "1", "--warmup", "0", "--output", hangupOutput.path]
        let hangupStarted = ContinuousClock.now
        let hungUp = try invoke(
            hangupArguments,
            environment: ["MEMORY_WAIT_READY": hangupReady.path],
            status: 1,
            interruptWhenReady: hangupReady,
            interruptSignal: SIGHUP,
            diagnostics: diagnostics
        )
        try require(ContinuousClock.now - hangupStarted < .seconds(10), "worker ran to the end of the fixture")
        try require(
            diagnostics != .file || (
                hungUp.errors.contains("error: async [occurrence 2]: interrupted")
                    && !hungUp.errors.contains("Running after")
            ),
            "SIGHUP diagnostic or scheduling: \(hungUp.errors)"
        )
        let hangupDocument = try object(hangupOutput)
        let hangupFailure = hangupDocument["failure"] as? [String: Any]
        try require(
            hangupDocument["status"] as? String == "incomplete"
                && records(hangupDocument).count == 1
                && results(hangupDocument).count == 1
                && hangupFailure?["occurrence"] as? Int == 2
                && hangupFailure?["message"] as? String == "interrupted",
            "SIGHUP did not preserve only the completed measurement"
        )
        let hangupWorker = try readWorkerMarker(at: hangupReady)
        try require(kill(hangupWorker.pid, 0) == -1 && errno == ESRCH, "worker still exists after SIGHUP")
        try require(!FileManager.default.fileExists(atPath: hangupWorker.transport.path), "transport survived SIGHUP")
    }

    let replacedBinary = root.appendingPathComponent("ReplacedBenchmarks")
    let replacement = root.appendingPathComponent("replacement-memory")
    let replacementOutput = root.appendingPathComponent("replaced-memory.json")
    let rebuildLog = root.appendingPathComponent("rebuild-setup.log")
    let destination = ["--output", replacementOutput.path]
    #if os(Linux)
        let interposer = "libCriterionMemoryInterposer.so"
        try FileManager.default.copyItem(
            at: benchmarkBinary.deletingLastPathComponent().appendingPathComponent(interposer),
            to: root.appendingPathComponent(interposer)
        )
    #endif
    let duringWorker = ["MEMORY_REPLACEMENT_EXECUTABLE": replacement.path, "MEMORY_SETUP_LOG": rebuildLog.path]
    for (destination, environment, expectedSetup) in [
        ([], duringWorker, "allocate\nallocate\nasync\n"),
        (destination, duringWorker, "allocate\nallocate\nasync\n"),
        (
            destination,
            duringWorker.merging(["MEMORY_REPLACE_RSS": "1"]) { _, value in value },
            "allocate\nallocate\nasync\nasync\n"
        ),
    ] {
        try FileManager.default.copyItem(at: benchmarkBinary, to: replacedBinary)
        try FileManager.default.copyItem(at: benchmarkBinary, to: replacement)
        try Data().write(to: rebuildLog)
        let rebuilt = try invoke(
            ["--only-memory", "--filter", "allocate", "--filter", "async", "--filter", "after", "--operations", "1"]
                + destination,
            executable: replacedBinary.path,
            environment: environment,
            status: 1
        )
        try require(
            rebuilt.errors.contains("error: async [occurrence 2]: worker executable changed during collection"),
            "replacement diagnostic: \(rebuilt.errors)"
        )
        try require(!FileManager.default.fileExists(atPath: replacement.path), "fixture did not replace the executable")
        try require(String(contentsOf: rebuildLog, encoding: .utf8) == expectedSetup, "setup after rebuild")
        let rows = rebuilt.output.split(separator: "\n").filter { !$0.hasPrefix(" ") }
        try require(rows.count == 1 && rows[0].hasPrefix("allocate ["), "displayed evidence from a changed executable")
        try require(
            !FileManager.default.fileExists(atPath: replacementOutput.path)
                && !rebuilt.errors.contains("Memory JSON") && !rebuilt.errors.contains("BEGIN CRITERION"),
            "rebuild published or recovered memory JSON"
        )
        try FileManager.default.removeItem(at: replacedBinary)
    }

    // The timing worker must reject a replacement even with a recoverable prefix.
    try FileManager.default.copyItem(at: benchmarkBinary, to: replacedBinary)
    try FileManager.default.copyItem(at: benchmarkBinary, to: replacement)
    let replacedTiming = try invoke(
        [
            "--only-timing", "--filter", "allocate", "--filter", "async",
            "--samples", "5", "--target-ms", "0.001", "--resamples", "10",
        ] + destination,
        executable: replacedBinary.path,
        environment: ["MEMORY_REPLACEMENT_EXECUTABLE": replacement.path],
        status: 1
    )
    try require(
        replacedTiming.output.hasPrefix("allocate ")
            && replacedTiming.errors.contains("async [collection unit 2]: worker executable changed during collection")
            && !replacedTiming.errors.contains("recovered to:") && !replacedTiming.errors.contains("BEGIN CRITERION")
            && !FileManager.default.fileExists(atPath: replacementOutput.path),
        "timing recovery accepted a changed executable"
    )

    let replacedCombinedOutput = root.appendingPathComponent("replaced-combined.json")
    let replacedCombinedRecovery = root.appendingPathComponent("replaced-combined.partial.json")
    try FileManager.default.removeItem(at: replacedBinary)
    try FileManager.default.copyItem(at: benchmarkBinary, to: replacedBinary)
    try FileManager.default.copyItem(at: benchmarkBinary, to: replacement)
    let replacedCombined = try invoke(
        [
            "--filter", "allocate", "--filter", "async", "--operations", "1", "--warmup", "0",
            "--samples", "5", "--target-ms", "0.001", "--resamples", "10", "-o", replacedCombinedOutput.path,
        ],
        executable: replacedBinary.path,
        environment: ["MEMORY_REPLACEMENT_EXECUTABLE": replacement.path, "MEMORY_REPLACE_RSS": "1"],
        status: 1
    )
    let recoveredTiming = try object(replacedCombinedRecovery)
    try require(
        replacedCombined.errors.contains("async [occurrence 2]: worker executable changed during collection")
            && replacedCombined.errors.contains("Complete benchmark JSON recovered to: \(replacedCombinedRecovery.path)")
            && !FileManager.default.fileExists(atPath: replacedCombinedOutput.path)
            && recoveredTiming["memory"] == nil
            && (recoveredTiming["benchmarks"] as? [[String: Any]])?.count == 4,
        "replacement during memory collection lost completed timing or published memory evidence"
    )

    let rssReady = root.appendingPathComponent("rss-ready.pid")
    let cancelledRSSURL = root.appendingPathComponent("cancelled-rss.json")
    _ = try invoke(
        ["--filter", "allocate", "--filter", "async", "--warmup", "0", "-o", cancelledRSSURL.path],
        environment: ["MEMORY_WAIT_READY": rssReady.path, "MEMORY_WAIT_RSS": "1"],
        status: 1,
        interruptWhenReady: rssReady,
        interruptSignal: SIGHUP
    )
    let cancelledRSS = try object(cancelledRSSURL)
    let cancelledRSSWorker = try readWorkerMarker(at: rssReady)
    try require(
        records(cancelledRSS).count == 1 && (cancelledRSS["failure"] as! [String: Any])["occurrence"] as? Int == 2,
        "RSS cancellation published half a record or lost the completed prefix"
    )
    try require(kill(cancelledRSSWorker.pid, 0) == -1 && errno == ESRCH, "cancelled RSS worker still exists")
    try require(
        !FileManager.default.fileExists(atPath: cancelledRSSWorker.transport.path),
        "cancelled RSS worker transport remained"
    )

    // A signal to the worker alone fails that worker with its signal; the parent was not interrupted.
    for number in [SIGINT, SIGHUP] {
        let workerReady = root.appendingPathComponent("worker-ready-\(number).pid")
        let signalled = try invoke(
            ["--occurrence", "2", "--operations", "1", "--warmup", "0"],
            environment: environment.merging(["MEMORY_WAIT_READY": workerReady.path]) { _, value in value },
            status: 1,
            interruptWhenReady: workerReady,
            interruptWorker: true,
            interruptSignal: number
        )
        try require(signalled.errors.contains("worker 2 exited with signal \(number)"), "worker signal: \(signalled.errors)")
        try FileManager.default.removeItem(at: recoveryURL(signalled.errors))
    }

    try checkMeasurementBoundaries(at: root)
    try checkDiagnostics(at: root)
    try checkHardwareCoverage(at: root)
    try checkHardwareProfiles(at: root)
    try checkUnifiedCommand(at: root)
    try checkDisturbedTimingWorker(at: root)
    try checkShuffledTimingRecovery(at: root)
    print("Memory integration passed: \(checks) checks")
}

do {
    try runChecks()
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
