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

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() {
        throw NSError(domain: "ReportIntegration", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

@discardableResult
private func run(
    _ executable: URL,
    _ arguments: [String],
    status: Int32 = 0,
    directory: URL? = nil,
    environment: [String: String] = [:],
    contains expected: [String] = []
) throws -> String {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in override }
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    try require(
        process.terminationStatus == status,
        "unexpected exit \(process.terminationStatus) for \(arguments)\n\(output)"
    )
    for text in expected {
        try require(output.contains(text), "missing \(text) in output:\n\(output)")
    }
    return output
}

private func chartPayload(_ html: String) throws -> [[String: Any]] {
    let start = html.range(of: "<script type=\"application/json\" id=\"criterion-charts\">")!.upperBound
    let end = html.range(of: "</script>", range: start ..< html.endIndex)!.lowerBound
    return try JSONSerialization.jsonObject(with: Data(html[start ..< end].utf8)) as! [[String: Any]]
}

private func checkComparison(
    executable: URL,
    renderer: String,
    directory: URL,
    original: Data,
    memory: URL
) throws -> (baseline: URL, candidate: URL) {
    let baseline = directory.appendingPathComponent("baseline.json")
    let candidate = directory.appendingPathComponent("candidate.json")
    try original.write(to: baseline)
    var document = try JSONSerialization.jsonObject(with: original) as! [String: Any]
    var provenance = document["provenance"] as! [String: Any]
    var identity = provenance["identity"] as! [String: Any]
    identity["runID"] = UUID().uuidString
    identity["processID"] = UUID().uuidString
    provenance["identity"] = identity
    provenance["toolchain"] = ["status": "known", "value": "candidate Swift"]
    document["provenance"] = provenance
    var benchmarks = document["benchmarks"] as! [[String: Any]]
    for index in benchmarks.indices {
        var outcome = benchmarks[index]["outcome"] as! [String: Any]
        if var result = outcome["result"] as? [String: Any] {
            result["identity"] = identity
            outcome["result"] = result
            benchmarks[index]["outcome"] = outcome
        }
    }
    document["benchmarks"] = benchmarks
    let candidateData = try JSONSerialization.data(withJSONObject: document)
    try candidateData.write(to: candidate)

    let text = try run(
        executable,
        ["compare", baseline.path, candidate.path],
        contains: ["Warning: Toolchain:", "Baseline time/op", "Interval includes 1×"]
    )
    try require(text.hasPrefix("Unpaired comparison"), "comparison output did not start with its explanation")
    try run(executable, ["compare", baseline.path, baseline.path], status: 1, contains: ["same timing run"])
    let budget = ["--max-slowdown-percent", "5"]
    let gate = try run(executable, ["compare", baseline.path, candidate.path, "--json"] + budget, status: 3)
    let verdict = try JSONSerialization.jsonObject(with: Data(gate.utf8)) as! [String: Any]
    try require(
        verdict["kind"] as? String == "criterion-comparison-verdict" && verdict["schemaVersion"] as? Int == 1
            && verdict["status"] as? String == "inconclusive",
        "timing gate did not emit a versioned inconclusive verdict"
    )
    try run(executable, ["compare", baseline.path, baseline.path] + budget, status: 1, contains: ["same timing run"])
    try run(executable, ["compare", baseline.path, candidate.path, "--json"], status: 64)
    try run(executable, ["compare", baseline.path, candidate.path, "--max-slowdown-percent=-1"], status: 64)
    try run(executable, ["compare", baseline.path, candidate.path, "--help"], contains: ["USAGE:"])
    try run(
        executable,
        ["compare", baseline.path],
        status: 64,
        contains: ["Missing expected argument '<candidate.json>'", "Usage: criterion compare"]
    )
    try run(
        executable,
        ["compare", "--verbose", baseline.path, candidate.path],
        status: 64,
        contains: ["Unknown option '--verbose'"]
    )
    let dashedBaseline = directory.appendingPathComponent("--help")
    try original.write(to: dashedBaseline)
    try run(executable, ["compare", "--", "--help", candidate.path], directory: directory, contains: ["Baseline: --help"])
    try run(
        executable,
        ["compare", baseline.path, memory.path],
        status: 1,
        contains: ["share no measurement kind"]
    )
    try run(
        executable,
        ["compare", baseline.path, memory.path] + budget,
        status: 3,
        contains: ["Baseline: \(baseline.path)", "Candidate: \(memory.path)"]
    )
    try run(
        executable,
        ["compare", memory.path, memory.path] + budget,
        status: 1,
        contains: ["a slowdown budget requires timing evidence"]
    )
    try run(
        executable,
        ["compare", baseline.path, candidate.path, "--max-extra-bytes-per-operation", "0"],
        status: 1,
        contains: ["an allocation budget requires memory evidence"]
    )
    let output = directory.appendingPathComponent("comparison.html")
    let flags = ["-o", output.path, "--renderer", renderer]
    try run(executable, ["report", "--compare", baseline.path, memory.path] + flags, status: 1)
    try require(!FileManager.default.fileExists(atPath: output.path), "invalid comparison published HTML")
    let gateOutput = directory.appendingPathComponent("gated-comparison.html")
    try run(executable, ["report", baseline.path, "-o", gateOutput.path] + budget, status: 64)
    try run(
        executable,
        ["report", "--compare", memory.path, memory.path, "-o", gateOutput.path] + budget,
        status: 1,
        contains: ["a slowdown budget requires timing evidence"]
    )
    try run(executable, ["report", "--compare", baseline.path, memory.path, "-o", gateOutput.path] + budget)
    let missingGate = try String(contentsOf: gateOutput, encoding: .utf8)
    try require(
        missingGate.contains("Gate verdict: <span class=\"pill warn\">inconclusive</span>")
            && missingGate.contains("Both inputs must contain complete timing results")
            && missingGate.contains("download=\"baseline-source.json\"")
            && missingGate.contains("download=\"candidate-source.json\""),
        "gate report lost the verdict or source downloads for missing evidence"
    )
    try run(executable, ["report", "--compare", baseline.path, candidate.path] + flags)
    let html = try String(contentsOf: output, encoding: .utf8)
    try require(
        html.contains("Provenance warnings") && html.contains("Toolchain: synthetic Swift 6.3 → candidate Swift")
            && html.contains("data:application/json;base64," + original.base64EncodedString())
            && html.contains("data:application/json;base64," + candidateData.base64EncodedString())
            && html.contains("Interval includes 1×") && html.contains("Baseline time/op")
            && html.contains("window.vegaEmbed="),
        "cross-run evidence or runtime missing"
    )
    let charts = try chartPayload(html)
    try require(charts.count == 1 && charts[0]["kind"] as? String == "cross-run-comparison", "ratio chart missing")

    let incompatibleDirectory = directory.appendingPathComponent("incompatible-renderer")
    try FileManager.default.createDirectory(at: incompatibleDirectory, withIntermediateDirectories: false)
    let incompatible = incompatibleDirectory.appendingPathComponent("vl-convert")
    try Data("""
    #!/bin/sh
    echo 'vl-convert 1.9.1-rc.1'
    echo 'renderer startup warning' >&2
    """.utf8).write(to: incompatible)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: incompatible.path)
    let rendererDirectory = URL(fileURLWithPath: renderer).deletingLastPathComponent().path
    let shadowed = ["PATH": incompatibleDirectory.path + ":" + rendererDirectory]
    let tables = directory.appendingPathComponent("comparison-tables.html")
    let tableArgs = ["report", "--compare", baseline.path, candidate.path, "-o", tables.path]
    let hint = "scripts/install-vl-convert.sh"
    try run(
        executable, tableArgs, environment: shadowed,
        contains: ["warning: timing chart omitted", incompatible.path, "vl-convert 1.9.1-rc.1", hint, "--renderer"]
    )
    let tableHTML = try String(contentsOf: tables, encoding: .utf8)
    try require(
        tableHTML.contains("Timing chart omitted") && tableHTML.contains("--renderer /path/to/vl-convert")
            && tableHTML.contains("Baseline time/op") && !tableHTML.contains("window.vegaEmbed=")
            && tableHTML.contains(original.base64EncodedString())
            && tableHTML.contains(candidateData.base64EncodedString()),
        "renderer fallback lost its tables, inputs, or instructions"
    )
    try run(
        executable, tableArgs + ["--force"], environment: ["PATH": directory.path],
        contains: ["warning: timing chart omitted", "vl-convert 1.9.x not found on PATH", hint]
    )
    try run(
        executable, tableArgs + ["--force", "--renderer=\(incompatible.path)"], status: 1,
        contains: ["criterion report:", incompatible.path, "vl-convert 1.9.1-rc.1", "renderer startup warning", hint]
    )
    try require(String(contentsOf: tables, encoding: .utf8) == tableHTML, "invalid explicit renderer replaced report")
    try run(executable, tableArgs + ["--force", "--renderer=\(renderer)"], environment: shadowed)
    let charted = try String(contentsOf: tables, encoding: .utf8)
    let version = try run(URL(fileURLWithPath: renderer), ["--version"]).trimmingCharacters(in: .whitespacesAndNewlines)
    try require(
        !charted.contains("Timing chart omitted") && charted.contains("Charts: \(version)"),
        "renderer override failed or did not record the selected version"
    )

    let specification = directory.appendingPathComponent("comparison.vl.json")
    let svg = directory.appendingPathComponent("comparison.svg")
    try JSONSerialization.data(withJSONObject: charts[0]["spec"] as! [String: Any]).write(to: specification)
    try run(URL(fileURLWithPath: renderer), [
        "vl2svg",
        "--vl-version",
        "6.1",
        "--input",
        specification.path,
        "--output",
        svg.path,
    ])
    try require(String(contentsOf: svg, encoding: .utf8).contains("Baseline time"), "ratio chart axis missing")
    return (baseline, candidate)
}

private func checkTimingGate(
    executable: URL,
    renderer: String,
    directory: URL,
    original: Data
) throws -> (baseline: URL, candidate: URL) {
    func fixture(
        name: String,
        slope: Int,
        unsupported: [String],
        toolchain: [String: String] = ["status": "known", "value": "test Swift build"],
        toolchainSource: String? = "buildStamp",
        operatingSystem: String? = nil
    ) throws -> URL {
        var document = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        var provenance = document["provenance"] as! [String: Any]
        let parent = freshIdentity(provenance["identity"] as! [String: Any])
        provenance["identity"] = parent
        provenance["toolchain"] = toolchain
        provenance["toolchainSource"] = toolchainSource
        if let operatingSystem { provenance["operatingSystem"] = operatingSystem }
        let prototype = (document["benchmarks"] as! [[String: Any]])[0]
        var result = (prototype["outcome"] as! [String: Any])["result"] as! [String: Any]
        result.removeValue(forKey: "description")
        let batches = (result["samples"] as! [[String: Any]]).map { sample in
            let count = sample["iterations"] as! Int
            return ["iterations": count, "elapsedNanoseconds": String(slope * count)] as [String: Any]
        }
        result["samples"] = batches
        var statistics = result["statistics"] as! [String: Any]
        statistics.removeValue(forKey: "diagnostics")
        var interval = statistics["slopeBootstrap"] as! [String: Any]
        interval["lower"] = slope
        interval["upper"] = slope
        var descriptive = Dictionary(uniqueKeysWithValues:
            ["mean", "median", "p10", "p25", "p75", "p90"].map { ($0, slope) }
        )
        descriptive["count"] = batches.count
        descriptive["standardDeviation"] = 0
        statistics["descriptive"] = descriptive
        statistics["slopeBootstrap"] = interval
        statistics["regression"] = [
            "status": "available",
            "fit": ["slopeNanoseconds": slope, "interceptNanoseconds": 0, "residualSumOfSquares": 0, "rSquared": 1],
        ]
        result["statistics"] = statistics
        let names = ["work"] + unsupported
        let ids = names.map { _ in (0 ..< 10).map { _ in UUID().uuidString } }
        document["benchmarks"] = zip(names, ids).flatMap { label, group in
            group.map { id -> [String: Any] in
                if label == "work" {
                    result["id"] = id
                    result["name"] = label
                    result["identity"] = freshIdentity(parent)
                    return ["id": id, "name": label, "outcome": ["status": "measured", "result": result]]
                }
                return ["id": id, "name": label, "outcome": ["status": "unsupported", "reason": "fixture"]]
            }
        }
        document["executionOrder"] = ids[0].flatMap { id in
            batches.indices.map { ["benchmarkID": id, "sampleIndex": $0] as [String: Any] }
        }
        document["repeatedUnits"] = ids.map { ["repetitions": $0.map { [$0] }] }
        document["workerSummaries"] = [[
            "benchmarkID": ids[0][0], "workerCount": 10, "median": slope, "range": [slope, slope],
            "interval": [slope, slope], "unavailablePasses": [], "unusualPasses": [],
        ]]
        document["provenance"] = provenance
        document["processPolicy"] = "freshWorkers"
        document["comparisons"] = []
        document["comparisonEstimates"] = []
        document.removeValue(forKey: "timingEnvironment")
        let path = directory.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: document).write(to: path)
        return path
    }

    let before = try fixture(name: "gate-before.json", slope: 100, unsupported: ["GPU"])
    let after = try fixture(name: "gate-after.json", slope: 115, unsupported: ["GPU", "new"])
    let args = ["compare", before.path, after.path, "--json", "--max-slowdown-percent"]
    let pass = try run(executable, args + ["15"])
    let verdict = try JSONSerialization.jsonObject(with: Data(pass.utf8)) as! [String: Any]
    let rows = verdict["rows"] as! [[String: Any]]
    let skipped = verdict["skippedCases"] as! [[String: Any]]
    try require(
        verdict["status"] as? String == "pass" && rows.count == 1
            && skipped.map { $0["reason"] as! String } == ["unsupportedOnBothSides", "candidateOnly"],
        "timing gate misclassified the exact boundary or skipped cases"
    )
    try run(executable, args + ["14"], status: 2, contains: ["Worker interval exceeds the budget"])
    let legacy = ["status": "known", "value": "Swift 6.3.4 or later"]
    let oldBaseline = try fixture(
        name: "gate-legacy-baseline.json", slope: 100, unsupported: [], toolchain: legacy, toolchainSource: nil
    )
    let oldCandidate = try fixture(
        name: "gate-legacy-candidate.json", slope: 100, unsupported: [], toolchain: legacy, toolchainSource: nil
    )
    try run(
        executable,
        ["compare", oldBaseline.path, oldCandidate.path, "--max-slowdown-percent", "5", "--json"],
        status: 3,
        contains: ["Missing compiler build stamp (both runs)", "BenchmarkCommandMetadata(toolchain:)"]
    )
    for (name, toolchain, source) in [
        ("release", ["status": "known", "value": "Swift 6.4.3"], "compilerRelease"),
        ("compiler-build", ["status": "known", "value": "Swift 6.4.3 (compiler build 6.4.3.1.0)"], "compilerBuild"),
        ("unavailable", ["status": "unavailable", "reason": "not stamped"], nil),
        ("different-stamp", ["status": "known", "value": "changed Swift build"], "buildStamp"),
    ] {
        let candidate = try fixture(
            name: "gate-\(name).json", slope: 100, unsupported: ["GPU"], toolchain: toolchain, toolchainSource: source
        )
        try run(
            executable,
            ["compare", before.path, candidate.path, "--max-slowdown-percent", "5"],
            status: 3,
            contains: [source == "buildStamp" ? "Incompatible conditions (Toolchain)"
                : "Missing compiler build stamp (candidate)"]
        )
        let report = try run(executable, ["compare", before.path, candidate.path], contains: ["Warning: Toolchain:"])
        try require(!report.contains("compiler build stamp"), "plain compare added a gate-only requirement")
    }
    let failedBaseline = try fixture(
        name: "gate-failed-stamp-baseline.json",
        slope: 100,
        unsupported: [],
        toolchain: ["status": "unavailable", "reason": "SwiftPM did not provide swiftc"],
        toolchainSource: nil
    )
    let failedCandidate = try fixture(
        name: "gate-failed-stamp-candidate.json",
        slope: 100,
        unsupported: [],
        toolchain: ["status": "unavailable", "reason": "compiler stamp disagrees with CriterionCLI"],
        toolchainSource: nil,
        operatingSystem: "different test OS"
    )
    let failedOutput = try run(
        executable,
        ["compare", failedBaseline.path, failedCandidate.path, "--max-slowdown-percent", "5", "--json"],
        status: 3
    )
    let failedVerdict = try JSONSerialization.jsonObject(with: Data(failedOutput.utf8)) as! [String: Any]
    let failureReason = (failedVerdict["rows"] as! [[String: Any]])[0]["reason"] as! String
    try require(
        failureReason.contains("Missing compiler build stamp (both runs)")
            && failureReason.contains("Baseline compiler identification unavailable (SwiftPM did not provide swiftc)")
            && failureReason.contains("Candidate compiler identification unavailable (compiler stamp disagrees with CriterionCLI)")
            && failureReason.contains("Incompatible conditions (Operating system)")
            && !failureReason.contains("Use CriterionCompilerStamp"),
        "gate hid a failed stamp or incompatible condition: \(failureReason)"
    )
    try run(
        executable,
        ["compare", oldBaseline.path, failedCandidate.path, "--max-slowdown-percent", "5"],
        status: 3,
        contains: [
            "Missing compiler build stamp (both runs)",
            "Candidate compiler identification unavailable (compiler stamp disagrees with CriterionCLI)",
            "Use CriterionCompilerStamp or supply BenchmarkCommandMetadata(toolchain:) explicitly",
        ]
    )
    let decimalBaseline = try fixture(name: "gate-decimal-baseline.json", slope: 100_000, unsupported: [])
    for (percent, slope, ratio) in [("7.49", 107_490, 1.0749), ("7.6", 107_600, 1.076)] {
        let candidate = try fixture(name: "gate-\(percent)-candidate.json", slope: slope, unsupported: [])
        let args = ["compare", decimalBaseline.path, candidate.path, "--max-slowdown-percent", percent]
        try run(executable, args, contains: ["Gate: pass", "Slowdown budget \(ratio)×"])
        let output = try run(executable, args + ["--json"])
        let verdict = try JSONSerialization.jsonObject(with: Data(output.utf8)) as! [String: Any]
        let rows = verdict["rows"] as! [[String: Any]]
        let timing = rows[0]["timing"] as! [String: Double]
        try require(
            timing["maximumSlowdownRatio"] == ratio && timing["upperBound"] == ratio,
            "decimal timing budget or its boundary encoded with floating-point noise"
        )
    }

    let html = directory.appendingPathComponent("gate-timing.html")
    try run(executable, [
        "report",
        "--compare",
        before.path,
        after.path,
        "--max-slowdown-percent",
        "7.6",
        "-o",
        html.path,
        "--renderer",
        renderer,
    ])
    let page = try String(contentsOf: html, encoding: .utf8)
    try require(
        page.contains("Gate verdict: <span class=\"pill regression\">regression</span>")
            && page.contains("<aside class=\"comparison-warning\"><ul><li>Timing environment: unrecorded in both runs")
            && page.contains("GPU · timing · Unsupported on both sides")
            && page.contains("Slowdown budget 1.076×"),
        "gate report lost the regression badge, run warning, or skipped cases"
    )
    return (before, after)
}

private func checkMemoryComparison(
    executable: URL,
    directory: URL,
    baseline: URL,
    incomplete: Data
) throws -> (baseline: URL, candidate: URL) {
    var document = try JSONSerialization.jsonObject(with: incomplete) as! [String: Any]
    var parent = document["provenance"] as! [String: Any]
    parent["identity"] = freshIdentity(parent["identity"] as! [String: Any])
    parent["toolchain"] = ["status": "known", "value": "memory candidate Swift"]
    document["provenance"] = parent
    var records = document["records"] as! [[String: Any]]
    var result = records[0]["result"] as! [String: Any]
    var worker = records[0]["provenance"] as! [String: Any]
    worker["identity"] = freshIdentity(worker["identity"] as! [String: Any])
    result["identity"] = worker["identity"]
    result["allocationEvents"] = "0"
    result["requestedBytes"] = "0"
    records[0]["result"] = result
    records[0]["provenance"] = worker
    document["records"] = records
    // Make the failed occurrence unique so its status can be matched by name.
    var selected = document["selected"] as! [[String: Any]]
    selected[1]["name"] = "fails"
    document["selected"] = selected

    let candidate = directory.appendingPathComponent("memory-candidate.json")
    let data = try JSONSerialization.data(withJSONObject: document)
    try data.write(to: candidate)
    try run(executable, ["compare", baseline.path, candidate.path], contains: [
        "Memory comparison",
        "Warning: Toolchain:",
        "-18,446,744,073,709,551,615",
        "Candidate: failed (worker failed)",
        "Candidate: not attempted",
        "Tracked heap for both runs: unavailable (not implemented)",
    ])
    try run(executable, ["compare", baseline.path, baseline.path], status: 1, contains: ["same memory run"])

    let output = directory.appendingPathComponent("memory-comparison.html")
    try run(executable, [
        "report",
        "--compare",
        baseline.path,
        candidate.path,
        "-o",
        output.path,
        "--renderer",
        "/nonexistent/renderer",
    ])
    let html = try String(contentsOf: output, encoding: .utf8)
    try require(
        html.contains("Criterion memory comparison")
            && html.contains("-18,446,744,073,709,551,615")
            && html.contains("Candidate: failed (worker failed)")
            && html.contains("Candidate: not attempted")
            && html.contains("data:application/json;base64," + data.base64EncodedString())
            && !html.contains("window.vegaEmbed="),
        "memory comparison lost evidence or unexpectedly required a renderer"
    )

    let settings = ["operations": 2, "warmup": 1]
    document["configuration"] = settings
    result["configuration"] = settings
    records[0]["result"] = result
    document["records"] = records
    let changed = directory.appendingPathComponent("memory-changed-settings.json")
    try JSONSerialization.data(withJSONObject: document).write(to: changed)
    try run(executable, ["compare", baseline.path, changed.path], contains: [
        "Allocation and heap deltas withheld because collection settings differ",
        "Operations: 1 → 2",
        "Warmup operations: 0 → 1",
    ])
    try checkMemoryAvailability(executable: executable, directory: directory, original: incomplete)
    return (baseline, candidate)
}

private func checkMemoryAvailability(executable: URL, directory: URL, original: Data) throws {
    func fixture(_ name: String, _ limitations: [(heap: String, window: String?)]) throws -> URL {
        var document = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        var parent = document["provenance"] as! [String: Any]
        parent["identity"] = freshIdentity(parent["identity"] as! [String: Any])
        let template = (document["records"] as! [[String: Any]])[0]
        let records = limitations.enumerated().map { index, limitation in
            var record = template
            var descriptor = record["descriptor"] as! [String: Any]
            descriptor["name"] = "memory-case-\(index + 1)"
            descriptor["occurrence"] = index + 1
            var result = record["result"] as! [String: Any]
            var worker = record["provenance"] as! [String: Any]
            worker["identity"] = freshIdentity(worker["identity"] as! [String: Any])
            result["identity"] = worker["identity"]
            result["name"] = descriptor["name"]
            result["heap"] = ["status": "unavailable", "reason": limitation.heap]
            var resident = record["residentWorker"] as! [String: Any]
            var residentProvenance = resident["provenance"] as! [String: Any]
            residentProvenance["identity"] = freshIdentity(residentProvenance["identity"] as! [String: Any])
            resident["provenance"] = residentProvenance
            resident["window"] = limitation.window.map { ["status": "unavailable", "reason": $0] }
            record["descriptor"] = descriptor
            record["result"] = result
            record["provenance"] = worker
            record["residentWorker"] = resident
            return record
        }
        document["status"] = "complete"
        document["failure"] = nil
        document["provenance"] = parent
        document["selected"] = records.map { $0["descriptor"]! }
        document["records"] = records
        let url = directory.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: document).write(to: url)
        return url
    }

    let limitation: (heap: String, window: String?) = ("heap backend limitation", "RSS platform limitation")
    let shared = [limitation, limitation]
    let baseline = try fixture("memory-availability-baseline.json", shared)
    let candidate = try fixture("memory-availability-candidate.json", shared)
    let sharedNotes = [
        "Tracked heap for both runs: unavailable (heap backend limitation)",
        "RSS window for both runs: unavailable (RSS platform limitation)",
    ]
    let text = try run(executable, ["compare", baseline.path, candidate.path], contains: sharedNotes)
    let output = directory.appendingPathComponent("memory-availability-comparison.html")
    try run(executable, ["report", "--compare", baseline.path, candidate.path, "-o", output.path])
    let html = try String(contentsOf: output, encoding: .utf8)
    try require(
        html.contains("<aside class=\"comparison-warning\"><strong>Memory evidence</strong>"),
        "shared memory limitations should use the comparison notice style"
    )
    for presentation in [text, html] {
        for reason in ["heap backend limitation", "RSS platform limitation"] {
            try require(presentation.components(separatedBy: reason).count == 2, "repeated memory limitation \(reason)")
        }
        try require(sharedNotes.allSatisfy(presentation.contains), "comparison lost shared memory evidence")
    }

    let mixed = try fixture("memory-availability-mixed.json", [
        limitation,
        (heap: "other heap limitation", window: nil),
    ])
    let mixedText = try run(executable, ["compare", baseline.path, mixed.path], contains: [
        "Tracked heap for baseline: unavailable (heap backend limitation)",
        "RSS window for baseline: unavailable (RSS platform limitation)",
        "Candidate tracked heap: unavailable (heap backend limitation)",
        "Candidate tracked heap: unavailable (other heap limitation)",
        "Candidate RSS window: unavailable (RSS platform limitation)",
        "Candidate RSS window: unrecorded",
    ])
    try require(!mixedText.contains("for both runs:"), "a case-specific limitation was presented as run-wide")

    let legacy = try fixture("memory-availability-legacy.json", shared.map { (heap: $0.heap, window: nil) })
    let legacyText = try run(executable, ["compare", legacy.path, candidate.path], contains: [
        "RSS window for baseline: unrecorded",
        "RSS window for candidate: unavailable (RSS platform limitation)",
    ])
    try require(legacyText.components(separatedBy: "unrecorded").count == 2, "repeated unrecorded RSS window")
}

private func checkAllocationGate(
    executable: URL,
    directory: URL,
    original: Data
) throws -> (baseline: URL, candidate: URL) {
    func fixture(
        name: String,
        events: Int,
        bytes: Int,
        unsupported: [String],
        toolchainSource: String? = "buildStamp",
        workerToolchainSource: String? = "buildStamp",
        workerToolchainFailure: String? = nil
    ) throws -> URL {
        var document = try JSONSerialization.jsonObject(with: original) as! [String: Any]
        var parent = document["provenance"] as! [String: Any]
        parent["identity"] = freshIdentity(parent["identity"] as! [String: Any])
        parent["toolchainSource"] = toolchainSource
        document["provenance"] = parent
        let configuration = ["operations": 10, "warmup": 0]
        document["configuration"] = configuration
        var record = (document["records"] as! [[String: Any]])[0]
        var worker = record["provenance"] as! [String: Any]
        worker["identity"] = freshIdentity(worker["identity"] as! [String: Any])
        worker["toolchainSource"] = workerToolchainSource
        if let workerToolchainFailure {
            worker["toolchain"] = ["status": "unavailable", "reason": workerToolchainFailure]
        }
        var result = record["result"] as! [String: Any]
        result["identity"] = worker["identity"]
        result["configuration"] = configuration
        result["allocationEvents"] = String(events)
        result["requestedBytes"] = String(bytes)
        var resident = record["residentWorker"] as! [String: Any]
        var residentProvenance = resident["provenance"] as! [String: Any]
        residentProvenance["identity"] = freshIdentity(residentProvenance["identity"] as! [String: Any])
        resident["provenance"] = residentProvenance
        record["provenance"] = worker
        record["result"] = result
        record["residentWorker"] = resident
        let unavailable = unsupported.enumerated().map { index, label in
            ["name": label, "occurrence": index + 2, "role": "independent", "unsupportedReason": "fixture"] as [String: Any]
        }
        document["selected"] = [record["descriptor"]!] + unavailable
        document["records"] = [record] + unavailable.map { ["descriptor": $0] }
        let path = directory.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: document).write(to: path)
        return path
    }

    let before = try fixture(name: "allocation-before.json", events: 0, bytes: 0, unsupported: ["GPU"])
    let after = try fixture(name: "allocation-after.json", events: 5, bytes: 75, unsupported: ["GPU", "new"])
    let args = ["compare", before.path, after.path, "--max-extra-bytes-per-operation"]
    let pass = try run(executable, args + ["7.5", "--json"])
    let verdict = try JSONSerialization.jsonObject(with: Data(pass.utf8)) as! [String: Any]
    let rows = verdict["rows"] as! [[String: Any]]
    let skipped = verdict["skippedCases"] as! [[String: Any]]
    try require(
        verdict["status"] as? String == "pass" && rows.count == 1
            && skipped.map { $0["reason"] as! String } == ["unsupportedOnBothSides", "candidateOnly"],
        "allocation gate misclassified the exact boundary or skipped cases"
    )
    try run(executable, args + ["7.49"], status: 2, contains: ["observed change 15/2 per operation"])
    for (name, source, workerSource) in [
        ("unstamped-parent", nil, "buildStamp"),
        ("unstamped-worker", "buildStamp", "compilerRelease"),
    ] {
        let candidate = try fixture(
            name: "allocation-\(name).json",
            events: 0,
            bytes: 0,
            unsupported: ["GPU"],
            toolchainSource: source,
            workerToolchainSource: workerSource
        )
        try run(
            executable,
            ["compare", before.path, candidate.path, "--max-extra-bytes-per-operation", "0", "--json"],
            status: 3,
            contains: [
                name == "unstamped-parent" ? "Missing compiler build stamp (candidate)"
                    : "Missing allocation worker compiler build stamp (candidate)",
                "BenchmarkCommandMetadata(toolchain:)",
            ]
        )
    }
    let failedWorker = try fixture(
        name: "allocation-failed-stamp-worker.json",
        events: 0,
        bytes: 0,
        unsupported: ["GPU"],
        workerToolchainSource: nil,
        workerToolchainFailure: "compiler stamp disagrees with CriterionCLI"
    )
    let failedOutput = try run(
        executable,
        ["compare", before.path, failedWorker.path, "--max-extra-bytes-per-operation", "0", "--json"],
        status: 3
    )
    let failedVerdict = try JSONSerialization.jsonObject(with: Data(failedOutput.utf8)) as! [String: Any]
    let failureReason = (failedVerdict["rows"] as! [[String: Any]])[0]["reason"] as! String
    try require(
        failureReason.contains("Missing allocation worker compiler build stamp (candidate)")
            && failureReason.contains("Candidate compiler identification unavailable (compiler stamp disagrees with CriterionCLI)")
            && !failureReason.contains("Use CriterionCompilerStamp"),
        "gate hid a failed allocation worker stamp: \(failureReason)"
    )
    return (before, after)
}

private func checkCombinedGate(
    executable: URL,
    directory: URL,
    timing: (baseline: URL, candidate: URL),
    memory: (baseline: URL, candidate: URL)
) throws {
    func fixture(name: String, timing: URL, memory: URL, skipTiming: Bool) throws -> URL {
        var bundle = try resultBundle(timing: timing, memory: memory)
        if skipTiming {
            var document = bundle["timing"] as! [String: Any]
            let benchmarks = document["benchmarks"] as! [[String: Any]]
            document["benchmarks"] = [benchmarks.first { $0["name"] as? String == "GPU" }!]
            document["executionOrder"] = []
            document.removeValue(forKey: "repeatedUnits")
            document.removeValue(forKey: "workerSummaries")
            bundle["timing"] = document
        } else {
            var document = bundle["memory"] as! [String: Any]
            let descriptors = document["selected"] as! [[String: Any]]
            let unsupported = descriptors.first { $0["name"] as? String == "GPU" }!
            document["selected"] = [unsupported]
            document["records"] = [["descriptor": unsupported]]
            bundle["memory"] = document
        }
        let path = directory.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: bundle).write(to: path)
        return path
    }

    for skipTiming in [true, false] {
        let kind = skipTiming ? "timing" : "memory"
        let before = try fixture(
            name: "no-\(kind)-baseline.json",
            timing: timing.baseline,
            memory: memory.baseline,
            skipTiming: skipTiming
        )
        let after = try fixture(
            name: "no-\(kind)-candidate.json",
            timing: timing.candidate,
            memory: memory.candidate,
            skipTiming: skipTiming
        )
        let args = ["compare", before.path, after.path, "--max-extra-allocations-per-operation", "0.5"]
        let budgets = ["--max-slowdown-percent", "15", "--max-extra-bytes-per-operation", "7.5"]
        let output = try run(executable, args + budgets + ["--json"], status: 3)
        let verdict = try JSONSerialization.jsonObject(with: Data(output.utf8)) as! [String: Any]
        let rows = verdict["rows"] as! [[String: Any]]
        let expected = skipTiming ? ["inconclusive", "pass", "pass"] : ["pass", "inconclusive", "inconclusive"]
        try require(
            verdict["status"] as? String == "inconclusive"
                && rows.map { $0["metric"] as? String } == ["timing", "allocationEvents", "requestedBytes"]
                && rows.map { $0["status"] as? String } == expected,
            "combined gate passed without evaluating \(kind)"
        )
        try run(executable, args + budgets, status: 3, contains: [
            "Gate: inconclusive",
            "Skipped: GPU · \(kind) · Unsupported on both sides",
        ])

        let strictBudgets = ["--max-slowdown-percent", "14", "--max-extra-bytes-per-operation", "7.49"]
        try run(executable, args + strictBudgets, status: 2, contains: ["Gate: regression"])
    }
}

private func resultBundle(timing: URL, memory: URL) throws -> [String: Any] {
    try [
        "kind": "criterion-bundle",
        "schemaVersion": 1,
        "timing": JSONSerialization.jsonObject(with: Data(contentsOf: timing)),
        "memory": JSONSerialization.jsonObject(with: Data(contentsOf: memory)),
    ]
}

private func checkBundles(
    executable: URL,
    renderer: String,
    directory: URL,
    timing: (baseline: URL, candidate: URL),
    memory: (baseline: URL, candidate: URL)
) throws {
    let before = directory.appendingPathComponent("baseline-bundle.json")
    let after = directory.appendingPathComponent("candidate-bundle.json")
    let original = try resultBundle(timing: timing.baseline, memory: memory.baseline)
    let beforeData = try JSONSerialization.data(withJSONObject: original) + Data("\n".utf8)
    let afterData = try JSONSerialization.data(
        withJSONObject: resultBundle(timing: timing.candidate, memory: memory.candidate)
    )
    try beforeData.write(to: before)
    try afterData.write(to: after)

    let output = directory.appendingPathComponent("bundle.html")
    let flags = ["-o", output.path, "--renderer", renderer]
    try run(executable, ["report", before.path] + flags)
    let composed = try String(contentsOf: output, encoding: .utf8)
    try require(
        try composed.contains("2 evidence documents") && composed.contains("<h3>Timing</h3>")
            && composed.contains("<h3>Memory ") && composed.contains("18446744073709551615")
            && composed.components(separatedBy: beforeData.base64EncodedString()).count == 2
            && chartPayload(composed).contains { $0["kind"] as? String == "overview" },
        "bundle composition omitted evidence, charts or the exact bundle download"
    )
    let manifest = directory.appendingPathComponent("bundle-groups.json")
    let groups: [String: Any] = ["schemaVersion": 1, "groups": [
        ["name": "Bundle", "inputs": [before.lastPathComponent, memory.baseline.lastPathComponent]],
    ]]
    try JSONSerialization.data(withJSONObject: groups).write(to: manifest)
    try run(executable, ["report", "--manifest", manifest.path, "-f"] + flags)
    try require(
        String(contentsOf: output, encoding: .utf8).contains("3 evidence documents"),
        "manifest omitted standalone or bundled evidence"
    )

    try run(executable, ["compare", before.path, after.path], contains: [
        "Baseline time/op",
        "Memory comparison",
        "synthetic Swift 6.3 → candidate Swift",
        "synthetic Swift 6.3 → memory candidate Swift",
        "-18,446,744,073,709,551,615",
    ])
    try run(executable, ["report", "--compare", before.path, after.path, "-f"] + flags)
    let combined = try String(contentsOf: output, encoding: .utf8)
    try require(
        try combined.contains("<h2>Timing comparison</h2>") && combined.contains("<h2>Memory comparison</h2>")
            && combined.contains("synthetic Swift 6.3 → candidate Swift")
            && combined.contains("synthetic Swift 6.3 → memory candidate Swift")
            && combined.contains("-18,446,744,073,709,551,615")
            && combined.components(separatedBy: beforeData.base64EncodedString()).count == 2
            && combined.components(separatedBy: afterData.base64EncodedString()).count == 2
            && chartPayload(combined).count == 1,
        "bundle comparison lost analysis, provenance or exact downloads"
    )

    try run(executable, ["compare", before.path, timing.candidate.path], contains: [
        "Skipped memory comparison because the candidate has no memory evidence.",
        "Baseline time/op",
    ])
    try run(executable, [
        "report",
        "--compare",
        memory.baseline.path,
        after.path,
        "-f",
        "-o",
        output.path,
        "--renderer",
        "/nonexistent/renderer",
    ])
    let mixed = try String(contentsOf: output, encoding: .utf8)
    try require(
        try mixed.contains("Skipped timing comparison because the baseline has no timing evidence.")
            && mixed.contains("-18,446,744,073,709,551,615") && chartPayload(mixed).isEmpty,
        "mixed comparison failed to explain its missing kind or retain shared evidence"
    )

    let plots = directory.appendingPathComponent("bundle-plots")
    try run(executable, ["plot", before.path, plots.path, "--kind", "ecdf", "--format", "spec"], contains: ["[ecdf]: spec"])
    let sources = try FileManager.default.contentsOfDirectory(at: plots, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasSuffix("-source.json") }
    try require(sources.count == 1, "expected one standalone source file from bundle plots")
    let exported = sources[0]
    let evidence = try JSONSerialization.jsonObject(with: Data(contentsOf: exported)) as! [String: Any]
    try require(
        evidence["kind"] == nil && evidence["benchmarks"] != nil,
        "plot source must be standalone timing evidence"
    )
    try run(executable, ["compare", exported.path, timing.candidate.path], contains: ["Baseline time/op"])
    try run(
        executable,
        ["plot", memory.baseline.path, plots.path],
        status: 1,
        contains: ["criterion plot: \(memory.baseline.path): plotting requires timing evidence"]
    )

    let invalid = directory.appendingPathComponent("invalid-bundle.json")
    let badOutput = directory.appendingPathComponent("invalid-bundle.html")
    let malformed: [(String, Any?, String)] = [
        ("schemaVersion", 2, "unsupported result bundle schema version: 2"),
        ("timing", ["schemaVersion": 2], "invalid timing document in result bundle"),
        ("timing", original["memory"], "expected a standalone timing document"),
        ("memory", nil, "invalid memory document in result bundle"),
        ("memory", ["kind": "criterion-memory"], "invalid memory document in result bundle"),
    ]
    for (key, value, error) in malformed {
        var bad = original
        bad[key] = value
        try JSONSerialization.data(withJSONObject: bad).write(to: invalid)
        try run(
            executable,
            ["report", invalid.path, "-o", badOutput.path],
            status: 1,
            contains: ["criterion report: \(invalid.path): ", error]
        )
        try require(!FileManager.default.fileExists(atPath: badOutput.path), "invalid bundle published a report")
    }
    try run(executable, ["plot", invalid.path, plots.path, "--format", "spec"], status: 1, contains: [
        "invalid memory document in result bundle",
    ])
}

private func freshIdentity(_ original: [String: Any]) -> [String: Any] {
    var identity = original
    identity["runID"] = UUID().uuidString
    identity["processID"] = UUID().uuidString
    return identity
}

private func check() throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[1])
    let renderer = CommandLine.arguments[2]

    let help = try run(executable, ["--help"], contains: ["USAGE: criterion", "SUBCOMMANDS:", "plot", "report", "compare"])
    for command in ["plot", "report", "compare"] {
        try require(help.contains("\n  \(command) "), "missing \(command) in root help")
        try run(executable, ["help", command], contains: ["USAGE: criterion \(command)"])
    }
    let completion = try run(executable, ["--generate-completion-script", "zsh"])
    try require(completion.hasPrefix("#compdef criterion\n") && completion.contains("residuals-fitted"), "root completion")
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let directory = root.appendingPathComponent(".build/report-check-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let timing = directory.appendingPathComponent("timing.json")
    let original = try Data(
        contentsOf: root.appendingPathComponent("Tests/CriterionPackageTests/Fixtures/available.json")
    )
    var object = try JSONSerialization.jsonObject(with: original) as! [String: Any]
    var benchmarks = object["benchmarks"] as! [[String: Any]]
    let hostile = "</script><script>window.injected=true</script><img src=x onerror=alert(1)>"
    for index in benchmarks.indices {
        benchmarks[index]["name"] = hostile
        var outcome = benchmarks[index]["outcome"] as! [String: Any]
        if var result = outcome["result"] as? [String: Any] {
            result["name"] = hostile
            outcome["result"] = result
            benchmarks[index]["outcome"] = outcome
        }
    }
    object["benchmarks"] = benchmarks
    let provenance = object["provenance"] as! [String: Any]
    let macOS: [String: Any] = [
        "thermalState": ["status": "known", "value": "nominal"],
        "lowPowerMode": true,
    ]
    let snapshot = ["macOS": macOS]
    object["timingEnvironment"] = [["identity": provenance["identity"]!, "before": snapshot, "after": snapshot]]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        + Data("\n".utf8)
    try data.write(to: timing)

    let descriptor: [String: Any] = ["occurrence": 1, "name": "same", "execution": "synchronous", "role": "independent"]
    let failed: [String: Any] = ["occurrence": 2, "name": "same", "execution": "synchronous", "role": "independent"]
    let unattempted: [String: Any] = ["occurrence": 3, "name": "later", "execution": "synchronous", "role": "independent"]
    var worker = provenance
    var workerID = provenance["identity"] as! [String: Any]
    workerID["runID"] = UUID().uuidString
    workerID["processID"] = UUID().uuidString
    worker["identity"] = workerID
    var resident = worker
    var residentID = workerID
    residentID["runID"] = UUID().uuidString
    residentID["processID"] = UUID().uuidString
    resident["identity"] = residentID
    let result: [String: Any] = [
        "identity": workerID,
        "name": "same",
        "execution": "synchronous",
        "configuration": ["operations": 1, "warmup": 0],
        "backend": "darwin-malloc-logger-v1",
        "processIdentifier": 42,
        "allocationEvents": "18446744073709551615",
        "requestedBytes": "18446744073709551615",
        "heap": ["status": "unavailable", "reason": "not implemented"],
    ]
    var memory: [String: Any] = [
        "schemaVersion": 1,
        "kind": "criterion-memory",
        "method": "fixedCount-allProcessThreads-observeRelease-splitRSS-v1",
        "configuration": ["operations": 1, "warmup": 0],
        "status": "incomplete",
        "provenance": provenance,
        "selected": [descriptor, failed, unattempted],
        "records": [[
            "descriptor": descriptor,
            "result": result,
            "provenance": worker,
            "residentWorker": [
                "processIdentifier": 43,
                "provenance": resident,
                "processPeakResidentBytes": "1234",
                "residentSource": "getrusage.ru_maxrss-bytes-v1",
            ],
        ]],
        "failure": ["occurrence": 2, "message": "worker failed"],
    ]
    let memoryPath = directory.appendingPathComponent("memory.json")
    let incompleteMemory = try JSONSerialization.data(withJSONObject: memory)
    try incompleteMemory.write(to: memoryPath)

    let output = directory.appendingPathComponent("report.html")
    try run(
        executable,
        ["report", timing.path, memoryPath.path, "--output", output.path, "--renderer", renderer, "--title", hostile]
    )
    let html = try String(contentsOf: output, encoding: .utf8)
    try require(
        html.contains("Chart runtime license notices")
            && html.contains("vega-lite@6.1.0")
            && html.contains("University of Washington Interactive Data Lab")
            && html.contains("Redistribution and use"),
        "bundled chart runtime license notices are missing"
    )
    try require(html.components(separatedBy: "window.vegaEmbed=").count == 2, "browser runtime must occur once")
    try require(!html.contains("<script src=") && !html.contains("<iframe"), "report must be offline with one runtime")
    try require(
        html.contains("18446744073709551615")
            && html.contains(">incomplete</span></h3>")
            && html.contains("Not attempted")
            && html.contains("Failed: worker failed"),
        "memory outcomes lost"
    )
    try require(!html.contains(hostile), "unescaped evidence entered HTML/script context")
    try require(
        html.contains("data:application/json;base64," + data.base64EncodedString()),
        "exact source download lost"
    )
    try require(
        html.contains("Recorded timing comparisons") && html.contains("Full statistical diagnostics"),
        "timing summary/details missing"
    )
    try require(
        html.contains("<summary>Timing environment</summary>")
            && html.contains("<summary>Snapshots</summary>")
            && html.contains("Low Power Mode: on"),
        "timing environment and snapshot details missing"
    )
    let charts = try chartPayload(html)
    let plotKinds: Set = ["kde", "ecdf", "fit", "residuals", "residuals-fitted", "order"]
    let plots = charts.filter { plotKinds.contains($0["kind"] as? String ?? "") }
    try require(plots.count == 12, "expected six plots per measured occurrence")
    try require(
        charts.contains { $0["kind"] as? String == "overview" }
            && charts.contains { $0["kind"] as? String == "comparison" },
        "expected overview and comparison charts"
    )
    let spec = plots[0]["spec"] as! [String: Any]
    try require(
        (spec["title"] as! [String: Any])["text"] as? String == hostile + " — kde",
        "escaped script JSON must retain original plot label"
    )

    let before = try Data(contentsOf: output)
    try run(executable, ["report", timing.path, "--output", output.path, "--renderer", renderer], status: 1)
    try require(Data(contentsOf: output) == before, "existing report changed")
    try run(executable, ["report", timing.path, "-o", output.path, "--force", "--help"], contains: ["USAGE:", "--force"])
    try run(executable, ["report", "--compare", "-h"], contains: ["USAGE:", "--manifest"])
    try require(Data(contentsOf: output) == before, "help changed the existing report")
    try run(
        executable,
        ["report", "--compare", timing.path, "-o", output.path],
        status: 64,
        contains: ["--compare requires exactly two inputs", "Usage:"]
    )
    let superseded = directory.appendingPathComponent("superseded.html")
    try run(
        executable,
        ["report", memoryPath.path, "-o", superseded.path, "-fo", output.path, "--title=Replacement"]
    )
    try require(!FileManager.default.fileExists(atPath: superseded.path), "did not use the last output path")
    let replacement = try Data(contentsOf: output)
    try require(
        replacement != before && String(decoding: replacement, as: UTF8.self).contains("<title>Replacement</title>"),
        "force did not replace the report"
    )

    let manifest: [String: Any] = ["schemaVersion": 1, "groups": [
        ["name": "Arrays", "inputs": ["timing.json", "memory.json"]],
        ["name": "Other", "inputs": ["memory.json"]],
    ]]
    let manifestPath = directory.appendingPathComponent("groups.json")
    try JSONSerialization.data(withJSONObject: manifest).write(to: manifestPath)
    let grouped = directory.appendingPathComponent("grouped.html")
    try run(
        executable,
        ["report", "--manifest", manifestPath.path, "--output", grouped.path, "--renderer", renderer],
        directory: root
    )
    let groupedHTML = try String(contentsOf: grouped, encoding: .utf8)
    try require(
        groupedHTML.contains("id=\"group-2\"") && groupedHTML.contains("id=\"document-3\""),
        "manifest groups/repeated sources missing"
    )

    memory["status"] = "complete"
    memory["selected"] = [descriptor]
    memory.removeValue(forKey: "failure")
    try JSONSerialization.data(withJSONObject: memory).write(to: memoryPath)
    try run(executable, [
        "report",
        memoryPath.path,
        "--output",
        directory.appendingPathComponent("memory.html").path,
        "--renderer",
        "/nonexistent/renderer",
    ])

    let missing = directory.appendingPathComponent("invalid.html")
    for arguments in [
        ["--manifest", manifestPath.path, timing.path],
        ["--title", " "],
        ["--unknown", "x"],
    ] {
        try run(
            executable,
            ["report"] + arguments + ["--output", missing.path],
            status: 64,
            contains: ["Usage: criterion report"]
        )
    }
    try run(executable, ["report", "--manifest", timing.path, "--output", missing.path], status: 1)

    let invalid = directory.appendingPathComponent("invalid.json")
    try Data(#"{"schemaVersion":99}"#.utf8).write(to: invalid)
    try run(executable, ["report", invalid.path, "--output", missing.path], status: 1)

    let fake = directory.appendingPathComponent("bad-renderer")
    try Data(
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'vl-convert 1.9.0'; exit 0; fi\nexit 7\n".utf8
    ).write(to: fake)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    try run(executable, ["report", timing.path, "--output", missing.path, "--renderer", fake.path], status: 1)
    try require(!FileManager.default.fileExists(atPath: missing.path), "failure published partial HTML")
    try run(executable, ["report", timing.path, "-o", output.path, "--force", "--renderer", fake.path], status: 1)
    try require(Data(contentsOf: output) == replacement, "failed replacement changed the existing report")

    let link = directory.appendingPathComponent("dangling.html")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missing)
    try run(executable, ["report", memoryPath.path, "--output", link.path], status: 1)
    try run(executable, ["report", memoryPath.path, "-o", link.path, "--force"], status: 1)
    try require(
        FileManager.default.destinationOfSymbolicLink(atPath: link.path) == missing.path,
        "dangling output link changed"
    )

    let timings = try checkComparison(
        executable: executable,
        renderer: renderer,
        directory: directory,
        original: original,
        memory: memoryPath
    )

    let memories = try checkMemoryComparison(
        executable: executable,
        directory: directory,
        baseline: memoryPath,
        incomplete: incompleteMemory
    )

    try checkBundles(
        executable: executable,
        renderer: renderer,
        directory: directory,
        timing: timings,
        memory: memories
    )

    let timingGate = try checkTimingGate(
        executable: executable,
        renderer: renderer,
        directory: directory,
        original: original
    )
    let allocationGate = try checkAllocationGate(
        executable: executable,
        directory: directory,
        original: Data(contentsOf: memoryPath)
    )
    try checkCombinedGate(executable: executable, directory: directory, timing: timingGate, memory: allocationGate)

    print(
        "Report integration passed: combined evidence, offline runtime, exact downloads, safe labels, "
            + "manifest groups, saved comparisons, bundle comparison and plotting, help and atomic publication"
    )
}

do {
    try check()
} catch {
    FileHandle.standardError.write(Data("Report integration failed: \(error)\n".utf8))
    exit(1)
}
