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
import FoundationXML

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw NSError(domain: "PlotIntegration", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

@discardableResult
func run(
    _ executable: URL,
    _ arguments: [String],
    status: Int32 = 0,
    directory: URL? = nil,
    environment: [String: String] = [:]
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
    return output
}

func json(_ url: URL) throws -> [String: Any] {
    guard let result = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
        throw NSError(domain: "PlotIntegration", code: 2)
    }
    return result
}

func manifest(_ directory: URL) throws -> URL {
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasSuffix("-manifest.json") }
    try require(files.count == 1, "expected exactly one export manifest")
    return files[0]
}

func main() throws {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let executable = URL(fileURLWithPath: CommandLine.arguments[1])
    let renderer = URL(fileURLWithPath: CommandLine.arguments[2])
    let scratch = root.appendingPathComponent(".build/plot-integration-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let fixtureRoot = root.appendingPathComponent("Tests/CriterionPackageTests/Fixtures")
    var conversions = 0

    for fixture in ["available", "zero", "partial-bootstrap"] {
        let output = scratch.appendingPathComponent(fixture)
        try run(
            executable,
            ["plot", fixtureRoot.appendingPathComponent(fixture + ".json").path, output.path, "--renderer", renderer.path]
        )
        let exportManifest = try json(manifest(output))
        let plots = exportManifest["plots"] as! [[String: Any]]
        try require(plots.count == 18, "missing occurrence or plot kind")
        for plot in plots {
            if let artifact = plot["artifact"] as? String {
                let data = try Data(contentsOf: output.appendingPathComponent(artifact))
                let text = String(decoding: data, as: UTF8.self)
                try require(XMLParser(data: data).parse(), "invalid SVG XML")
                try require(
                    (text.contains("ns/op") || text.contains("(ns)"))
                        && !text.contains("NaN")
                        && !text.contains("Infinity"),
                    "invalid SVG coordinates/labels"
                )
                try require(text.contains("font-family=\"Liberation Sans\""), "missing bundled font family")
                let specification = try json(output.appendingPathComponent(plot["specification"] as! String))
                try require(specification["usermeta"] != nil, "lost evidence identity")
                conversions += 1
            } else {
                try require(
                    plot["status"] as? String == "unavailable" && plot["reason"] is String,
                    "hidden unavailable result"
                )
            }
        }

        let existing = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        let snapshots = try existing.map { try ($0, Data(contentsOf: $0)) }
        try run(
            executable,
            ["plot", fixtureRoot.appendingPathComponent(fixture + ".json").path, output.path, "--kind", "ecdf", "--format", "spec"]
        )
        for (file, data) in snapshots {
            let after = try Data(contentsOf: file)
            try require(after == data, "changed a file from an earlier export")
        }
        let all = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        try require(
            all.filter { $0.lastPathComponent.hasSuffix("-manifest.json") }.count == 2,
            "repeated export did not create a fresh namespace"
        )
    }

    let input = fixtureRoot.appendingPathComponent("available.json").path
    let patchRenderer = scratch.appendingPathComponent("vl-convert")
    try Data("""
    #!/bin/sh
    if [ "$1" = --version ]; then
        echo 'renderer startup warning' >&2
        echo 'vl-convert 1.9.7'
        exit 0
    fi
    exec "$CRITERION_TEST_RENDERER" "$@"
    """.utf8).write(to: patchRenderer)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: patchRenderer.path)
    let html = scratch.appendingPathComponent("html")
    let htmlOutput = try run(
        executable,
        ["plot", input, html.path, "--kind", "order", "--occurrence", "1", "--format", "html"],
        environment: ["PATH": scratch.path, "CRITERION_TEST_RENDERER": renderer.path]
    )
    try require(!htmlOutput.contains("renderer startup warning"), "successful version probe printed stderr")
    let htmlManifest = try json(manifest(html))
    try require(htmlManifest["renderer"] as? String == "vl-convert 1.9.7", "patch version missing from manifest")
    let htmlPlots = htmlManifest["plots"] as! [[String: Any]]
    try require(htmlPlots.count == 1, "occurrence selection failed")
    let htmlText = try String(
        contentsOf: html.appendingPathComponent(htmlPlots[0]["artifact"] as! String),
        encoding: .utf8
    )
    try require(
        htmlText.contains("Chart runtime license notices")
            && htmlText.contains("vega-lite@6.1.0")
            && htmlText.contains("University of Washington Interactive Data Lab")
            && htmlText.contains("Redistribution and use"),
        "bundled chart runtime license notices are missing"
    )
    try require(
        !htmlText.contains("<script src=") && htmlText.contains("tooltip"),
        "HTML not bundled or missing tooltips"
    )

    let specs = scratch.appendingPathComponent("specs")
    try run(
        executable,
        [
            "plot",
            "--format",
            "svg",
            "--format=spec",
            "--renderer=/no-such-renderer",
            "--filter",
            "baseline",
            "--filter=contender",
            "--kind=ecdf",
            input,
            specs.path,
        ]
    )
    let specManifest = try json(manifest(specs))
    try require((specManifest["plots"] as! [[String: Any]]).count == 2, "OR filtering failed")
    try require(specManifest["renderer"] as? String == "not invoked", "spec export invoked the renderer")

    let unsupported = scratch.appendingPathComponent("unsupported")
    try run(executable, ["plot", input, unsupported.path, "--occurrence", "3", "--renderer", "/no-such-renderer"])
    let unsupportedManifest = try json(manifest(unsupported))
    try require(
        (unsupportedManifest["plots"] as! [[String: Any]]).allSatisfy { $0["status"] as? String == "unavailable" },
        "unsupported selection needs no renderer"
    )

    let shared = scratch.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
    let unrelated = shared.appendingPathComponent("unrelated.txt")
    try Data("keep me".utf8).write(to: unrelated)
    try run(executable, ["plot", input, ".", "--format", "spec", "--kind", "ecdf"], directory: shared)
    let unrelatedContents = try String(contentsOf: unrelated, encoding: .utf8)
    try require(unrelatedContents == "keep me", "current-directory export changed unrelated file")
    let sharedManifest = try json(manifest(shared))
    let sharedPlots = sharedManifest["plots"] as! [[String: Any]]
    let sourceName = sharedManifest["source"] as! String
    for entry in sharedPlots where entry["specification"] != nil {
        let spec = try json(shared.appendingPathComponent(entry["specification"] as! String))
        try require(
            (spec["usermeta"] as! [String: Any])["source"] as? String == sourceName,
            "wrong source link after export namespacing"
        )
    }

    let notDirectory = scratch.appendingPathComponent("file.txt")
    try Data("keep me".utf8).write(to: notDirectory)
    try run(executable, ["plot", input, notDirectory.path, "--format", "spec"], status: 1)
    try run(executable, ["plot", input, "/proc", "--format", "spec"], status: 1)

    let missing = scratch.appendingPathComponent("missing")
    let unavailableRenderer = scratch.appendingPathComponent("missing-renderer")
    let unavailable = try run(
        executable, ["plot", input, missing.path, "--renderer=\(unavailableRenderer.path)"], status: 1
    )
    try require(
        [unavailableRenderer.path, "could not run --version", "scripts/install-vl-convert.sh", "--format spec"]
            .allSatisfy(unavailable.contains),
        "renderer launch failure omitted recovery instructions"
    )
    try require(!FileManager.default.fileExists(atPath: missing.path), "unavailable renderer created output")
    let invalidInvocations: [([String], Int32)] = [
        (["--kind", "bad"], 64),
        (["--format", "bad"], 64),
        (["--occurrence", "0"], 64),
        (["--occurrence", "999"], 1),
        (["--filter", "nomatch"], 1),
        (["--kind", "ecdf", "--kind", "ecdf"], 64),
        (["--unknown", "x"], 64),
    ]
    for (flags, status) in invalidInvocations {
        try run(executable, ["plot", input, missing.path] + flags, status: status)
        try require(!FileManager.default.fileExists(atPath: missing.path), "invalid selection created output")
    }

    let malformed = scratch.appendingPathComponent("malformed.json")
    try Data("{}".utf8).write(to: malformed)
    try run(executable, ["plot", malformed.path, missing.path, "--format", "spec"], status: 1)
    try require(!FileManager.default.fileExists(atPath: missing.path), "invalid evidence created output")

    let failingRenderer = scratch.appendingPathComponent("failing-renderer")
    try Data(
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'vl-convert 1.9.0'; exit 0; fi\nexit 7\n".utf8
    ).write(to: failingRenderer)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failingRenderer.path)
    let recovery = scratch.appendingPathComponent("recovery")
    try run(executable, ["plot", input, recovery.path, "--renderer", failingRenderer.path], status: 1)
    let recoveryManifest = try json(manifest(recovery))
    let recoveryPlots = recoveryManifest["plots"] as! [[String: Any]]
    try require(recoveryPlots.count == 18, "renderer failure lost specifications")
    try require(
        FileManager.default.fileExists(
            atPath: recovery.appendingPathComponent(recoveryManifest["source"] as! String).path
        ),
        "renderer failure lost evidence"
    )
    try require(
        recoveryPlots.filter { $0["status"] as? String == "prepared" }.count == 12,
        "renderer failure hidden in manifest"
    )
    try require(recoveryPlots.allSatisfy { $0["artifact"] == nil }, "failed renderer recorded an artifact")

    // Introduce a filename conflict after preflight, while the renderer runs.
    // The final exclusive write must preserve the competing file.
    let collisionRenderer = scratch.appendingPathComponent("collision-renderer")
    let collisionScript = #"""
    #!/bin/sh
    if [ "$1" = --version ]; then echo 'vl-convert 1.9.0'; exit 0; fi
    target="$(dirname "$0")/collision"
    for spec in "$target"/criterion-*-1-kde.vl.json; do
      printf sentinel > "${spec%.vl.json}.svg"
    done
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --output ]; then
        shift
        printf '<svg xmlns="http://www.w3.org/2000/svg"/>' > "$1"
        exit 0
      fi
      shift
    done
    exit 1
    """#
    try Data(collisionScript.utf8).write(to: collisionRenderer)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: collisionRenderer.path)
    let collision = scratch.appendingPathComponent("collision")
    try run(executable, ["plot", input, collision.path, "--renderer", collisionRenderer.path], status: 1)
    let collisionFiles = try FileManager.default.contentsOfDirectory(at: collision, includingPropertiesForKeys: nil)
    let conflicting = collisionFiles.filter { $0.pathExtension == "svg" }
    try require(conflicting.count == 1, "missing competing artifact")
    let sentinel = try String(contentsOf: conflicting[0], encoding: .utf8)
    try require(sentinel == "sentinel", "overwrote a file created after preflight")

    let help = try run(executable, ["plot", input, collision.path, "-h"])
    try require(help.contains("USAGE:") && help.contains("--kind"), "generated plot help")
    let completion = try run(executable, ["--generate-completion-script", "zsh"])
    try require(
        completion.contains("*.json") && completion.contains("_files -/") && completion.contains("'residuals-fitted'"),
        "JSON, directory and plot-kind completions"
    )
    print(
        "Plot integration passed: \(conversions) SVGs, bundled HTML, selection, existing directories, "
            + "conflict protection and renderer-failure recovery"
    )
}

do {
    try main()
} catch {
    FileHandle.standardError.write(Data("plot integration: \(error.localizedDescription)\n".utf8))
    exit(1)
}
