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

let binary = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL.path
let rssBinary = URL(fileURLWithPath: binary).deletingLastPathComponent().appendingPathComponent("TimingBenchmarks").path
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
    executable: String = binary,
    environment: [String: String] = [:],
    status: Int32 = 0,
    interruptWhenReady: URL? = nil,
    interruptWorker: Bool = false,
    interruptSignal: Int32 = SIGINT,
    diagnostics: Diagnostics = .file
) throws -> (output: String, errors: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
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

func mutateResult(_ document: inout [String: Any], key: String, value: Any) {
    var rows = records(document)
    var result = rows[0]["result"] as! [String: Any]
    result[key] = value
    rows[0]["result"] = result
    document["records"] = rows
}

func save(_ document: [String: Any], to url: URL) throws {
    try JSONSerialization.data(withJSONObject: document).write(to: url)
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

    let selfTest = try invoke(["--self-test"])
    try require(selfTest.output.contains("SELF TEST PASSED"), "direct library self-test")
    print(selfTest.output, terminator: "")

    let linked = root.appendingPathComponent("linked-memory")
    try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: binary)
    _ = try invoke(["--occurrence", "1", "--operations", "1"], executable: linked.path)

    let invalid = try invoke(["--invalid-backend"], environment: ["CRITERION_MEMORY_TEST_LEDGER_LIMIT": "65536"])
    try require(invalid.output.contains("INVALID BACKEND CHECK PASSED"), "invalid backend evidence escaped")

    let help = try invoke(["--operations=5", "-h", "--help"], environment: environment)
    try require(
        help.output.contains("USAGE: MemoryConsumer") && !help.output.contains("--criterion-memory-worker"),
        "public help"
    )
    let completion = try invoke(["--generate-completion-script", "zsh"], environment: environment)
    try require(completion.output.hasPrefix("#compdef MemoryConsumer\n"), "completion uses the executable name")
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
        let provenance = resident["provenance"] as! [String: Any]
        let command = provenance["commandLine"] as! [String]
        try require(command.contains("--criterion-rss-worker"), "missing RSS worker command")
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

    let missingRSS = root.appendingPathComponent("missing-timing")
    let beforeMissingRSS = try setupLog()
    let missing = try invoke(
        ["--occurrence", "1", "--rss-executable", missingRSS.path], environment: environment, status: 1
    )
    try require(missing.errors.contains("cannot run RSS executable") && setupLog() == beforeMissingRSS, "RSS preflight")
    _ = try invoke(["--occurrence", "6", "--rss-executable", missingRSS.path], environment: environment)

    // The same fixture must be set up, run and torn down exactly once in each
    // worker. Exercise sync and awaited work with default and zero warmup.
    for occurrence in [1, 2] {
        for warmup in [0, 1] {
            let trace = root.appendingPathComponent("trace-\(occurrence)-\(warmup).txt")
            let path = root.appendingPathComponent("trace-\(occurrence)-\(warmup).json")
            let flags = warmup == 0 ? ["--warmup", "0"] : []
            _ = try invoke(
                ["--occurrence", "\(occurrence)", "--operations", "3", "--rss-executable", rssBinary, "-o", path.path] + flags,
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

    let decoded = try invoke(["--decode", output.path])
    try require(
        equal(JSONSerialization.jsonObject(with: Data(decoded.output.utf8)) as! [String: Any], document),
        "round trip"
    )

    var wide = document
    mutateResult(&wide, key: "allocationEvents", value: "18446744073709551615")
    mutateResult(&wide, key: "requestedBytes", value: "18446744073709551615")
    let wideURL = root.appendingPathComponent("wide.json")
    try save(wide, to: wideURL)
    let decodedWide = try invoke(["--decode", wideURL.path])
    try require(
        equal(JSONSerialization.jsonObject(with: Data(decodedWide.output.utf8)) as! [String: Any], wide),
        "UInt64 precision"
    )

    let mutations: [(inout [String: Any]) -> Void] = [
        { $0["schemaVersion"] = 2 },
        { $0["method"] = "unknown" },
        { $0["status"] = "incomplete" },
        { $0["records"] = Array(records($0).reversed()) },
        { mutateResult(&$0, key: "allocationEvents", value: 1) },
        { mutateResult(&$0, key: "allocationEvents", value: "01") },
        { mutateResult(&$0, key: "allocationEvents", value: "18446744073709551616") },
        { mutateResult(&$0, key: "backend", value: "unknown") },
        { mutateResult(&$0, key: "configuration", value: ["operations": 0, "warmup": 0]) },
        { mutateResult(&$0, key: "allocationEvents", value: "0") },
        { document in
            var rows = records(document)
            rows[0].removeValue(forKey: "residentWorker")
            document["records"] = rows
        },
        { document in
            var rows = records(document)
            var resident = rows[0]["residentWorker"] as! [String: Any]
            resident["provenance"] = rows[0]["provenance"]
            rows[0]["residentWorker"] = resident
            document["records"] = rows
        },
        { document in // a worker cannot share the parent's process token
            var rows = records(document)
            let parent = ((document["provenance"] as! [String: Any])["identity"] as! [String: Any])["processID"]!
            var result = rows[0]["result"] as! [String: Any]
            var identity = result["identity"] as! [String: Any]
            identity["processID"] = parent
            result["identity"] = identity
            rows[0]["result"] = result
            var provenance = rows[0]["provenance"] as! [String: Any]
            provenance["identity"] = identity
            rows[0]["provenance"] = provenance
            document["records"] = rows
        },
    ]
    for (index, mutate) in mutations.enumerated() {
        var bad = document
        mutate(&bad)
        let url = root.appendingPathComponent("bad-\(index).json")
        try save(bad, to: url)
        // --decode deliberately catches malformed evidence and exits 1.
        _ = try invoke(["--decode", url.path], status: 1)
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
    try require(Data(contentsOf: output) == preserved, "failed forced run replaced old evidence")
    let recoveryPrefix = "Memory JSON recovered to: "
    if let line = forceFailure.errors.split(separator: "\n").first(where: { $0.hasPrefix(recoveryPrefix) }) {
        let recovered = URL(fileURLWithPath: String(line.dropFirst(recoveryPrefix.count)))
        defer { try? FileManager.default.removeItem(at: recovered) }
        try require(object(recovered)["status"] as? String == "incomplete", "forced failure recovery")
    } else {
        throw CheckFailure(description: "forced failure did not recover JSON: \(forceFailure.errors)")
    }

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

    _ = try invoke(["--decode", partial.path])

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
    try require(object(recovered)["status"] as? String == "complete", "complete recovery")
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

    let replacedBinary = root.appendingPathComponent("ReplacedMemoryConsumer")
    let replacement = root.appendingPathComponent("replacement-memory")
    let replacementOutput = root.appendingPathComponent("replaced-memory.json")
    let rebuildLog = root.appendingPathComponent("rebuild-setup.log")
    let destination = ["--output", replacementOutput.path]
    let duringWorker = ["MEMORY_REPLACEMENT_EXECUTABLE": replacement.path, "MEMORY_SETUP_LOG": rebuildLog.path]
    for (prefix, destination, environment, expectedSetup) in [
        ([], [], duringWorker, "allocate\nallocate\nasync\n"),
        ([], destination, duringWorker, "allocate\nallocate\nasync\n"),
        (["--replace-between-workers", replacement.path], destination, ["MEMORY_SETUP_LOG": rebuildLog.path], "allocate\nallocate\n"),
    ] {
        try FileManager.default.copyItem(atPath: binary, toPath: replacedBinary.path)
        try FileManager.default.copyItem(atPath: binary, toPath: replacement.path)
        try Data().write(to: rebuildLog)
        let rebuilt = try invoke(
            prefix
                + ["--filter", "allocate", "--filter", "async", "--filter", "after", "--operations", "1"]
                + ["--rss-executable", rssBinary]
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
                && !rebuilt.errors.contains("Memory JSON") && !rebuilt.errors.contains("CRITERION MEMORY JSON"),
            "rebuild published or recovered memory JSON"
        )
        try FileManager.default.removeItem(at: replacedBinary)
    }

    let rssReplacement = root.appendingPathComponent("rss-replacement")
    let replacedRSS = root.appendingPathComponent("replaced-rss")
    try FileManager.default.copyItem(atPath: rssBinary, toPath: rssReplacement.path)
    try FileManager.default.copyItem(atPath: rssBinary, toPath: replacedRSS.path)
    let rssRebuilt = try invoke(
        ["--occurrence", "2", "--rss-executable", replacedRSS.path, "--output", replacementOutput.path],
        environment: ["MEMORY_REPLACE_RSS": "1", "MEMORY_REPLACEMENT_EXECUTABLE": rssReplacement.path],
        status: 1
    )
    try require(
        rssRebuilt.errors.contains("error: async [occurrence 2]: worker executable changed during collection")
            && !FileManager.default.fileExists(atPath: replacementOutput.path)
            && !rssRebuilt.errors.contains("Memory JSON"),
        "RSS executable change published evidence"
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

    print("Memory integration passed: \(checks) checks")
}

do {
    try runChecks()
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
