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

private func run(
    _ executable: URL,
    _ arguments: [String],
    succeeds: Bool = true,
    directory: URL? = nil,
    contains expected: [String] = []
) throws {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.currentDirectoryURL = directory
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    try require((process.terminationStatus == 0) == succeeds, "unexpected exit for \(arguments)\n\(output)")
    for text in expected {
        try require(output.contains(text), "missing \(text) in output:\n\(output)")
    }
}

private func check() throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[1])
    let renderer = CommandLine.arguments[2]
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
    let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        + Data("\n".utf8)
    try data.write(to: timing)

    let provenance = object["provenance"] as! [String: Any]
    let descriptor: [String: Any] = ["occurrence": 1, "name": "same", "execution": "synchronous", "role": "independent"]
    let failed: [String: Any] = ["occurrence": 2, "name": "same", "execution": "synchronous", "role": "independent"]
    let unattempted: [String: Any] = ["occurrence": 3, "name": "later", "execution": "synchronous", "role": "independent"]
    var worker = provenance
    var workerID = provenance["identity"] as! [String: Any]
    workerID["runID"] = UUID().uuidString
    workerID["processID"] = UUID().uuidString
    worker["identity"] = workerID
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
        "processPeakResidentBytes": "1234",
        "residentSource": "getrusage.ru_maxrss-bytes-v1",
    ]
    var memory: [String: Any] = [
        "schemaVersion": 1,
        "kind": "criterion-memory",
        "method": "fixedCount-allProcessThreads-observeRelease-v1",
        "configuration": ["operations": 1, "warmup": 0],
        "status": "incomplete",
        "provenance": provenance,
        "selected": [descriptor, failed, unattempted],
        "records": [["descriptor": descriptor, "result": result, "provenance": worker]],
        "failure": ["occurrence": 2, "message": "worker failed"],
    ]
    let memoryPath = directory.appendingPathComponent("memory.json")
    try JSONSerialization.data(withJSONObject: memory).write(to: memoryPath)

    let output = directory.appendingPathComponent("report.html")
    try run(
        executable,
        [timing.path, memoryPath.path, "--output", output.path, "--renderer", renderer, "--title", hostile]
    )
    let html = try String(contentsOf: output, encoding: .utf8)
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
    let start = html.range(of: "<script type=\"application/json\" id=\"criterion-charts\">")!.upperBound
    let end = html.range(of: "</script>", range: start ..< html.endIndex)!.lowerBound
    let charts = try JSONSerialization.jsonObject(with: Data(html[start ..< end].utf8)) as! [[String: Any]]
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
    try run(executable, [timing.path, "--output", output.path, "--renderer", renderer], succeeds: false)
    try require(Data(contentsOf: output) == before, "existing report changed")
    try run(
        executable,
        [timing.path, "-o", output.path, "--output", output.path],
        succeeds: false,
        contains: ["duplicate option: --output"]
    )
    try run(executable, [timing.path, "-o", output.path, "--force", "--help"], contains: ["Usage:", "--force"])
    try run(executable, ["--compare", "-h"], contains: ["Usage:"])
    try require(Data(contentsOf: output) == before, "help changed the existing report")
    try run(executable, [memoryPath.path, "-o", output.path, "-f", "--title", "Replacement"])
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
        ["--manifest", manifestPath.path, "--output", grouped.path, "--renderer", renderer],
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
        ["--manifest", timing.path],
    ] {
        try run(executable, arguments + ["--output", missing.path], succeeds: false)
    }

    let invalid = directory.appendingPathComponent("invalid.json")
    try Data(#"{"schemaVersion":99}"#.utf8).write(to: invalid)
    try run(executable, [invalid.path, "--output", missing.path], succeeds: false)

    let fake = directory.appendingPathComponent("bad-renderer")
    try Data(
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'vl-convert 1.9.0'; exit 0; fi\nexit 7\n".utf8
    ).write(to: fake)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    try run(executable, [timing.path, "--output", missing.path, "--renderer", fake.path], succeeds: false)
    try require(!FileManager.default.fileExists(atPath: missing.path), "failure published partial HTML")
    try run(executable, [timing.path, "-o", output.path, "--force", "--renderer", fake.path], succeeds: false)
    try require(Data(contentsOf: output) == replacement, "failed replacement changed the existing report")

    let link = directory.appendingPathComponent("dangling.html")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missing)
    try run(executable, [memoryPath.path, "--output", link.path], succeeds: false)
    try run(executable, [memoryPath.path, "-o", link.path, "--force"], succeeds: false)
    try require(
        FileManager.default.destinationOfSymbolicLink(atPath: link.path) == missing.path,
        "dangling output link changed"
    )

    print(
        "Report integration passed: combined evidence, offline runtime, exact downloads, safe labels, "
            + "manifest groups, help and atomic publication"
    )
}

do {
    try check()
} catch {
    FileHandle.standardError.write(Data("Report integration failed: \(error)\n".utf8))
    exit(1)
}
