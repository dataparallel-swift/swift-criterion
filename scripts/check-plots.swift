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
func run(_ executable: URL, _ arguments: [String], succeeds: Bool = true, directory: URL? = nil) throws -> String {
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.currentDirectoryURL = directory
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try require((process.terminationStatus == 0) == succeeds, "unexpected exit for \(arguments)")
    return String(decoding: output, as: UTF8.self)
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
            [fixtureRoot.appendingPathComponent(fixture + ".json").path, output.path, "--renderer", renderer.path]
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
            [fixtureRoot.appendingPathComponent(fixture + ".json").path, output.path, "--kind", "ecdf", "--format", "spec"]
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
    let html = scratch.appendingPathComponent("html")
    try run(
        executable,
        [input, html.path, "--kind", "order", "--occurrence", "1", "--format", "html", "--renderer", renderer.path]
    )
    let htmlManifest = try json(manifest(html))
    let htmlPlots = htmlManifest["plots"] as! [[String: Any]]
    try require(htmlPlots.count == 1, "occurrence selection failed")
    let htmlText = try String(
        contentsOf: html.appendingPathComponent(htmlPlots[0]["artifact"] as! String),
        encoding: .utf8
    )
    try require(
        !htmlText.contains("<script src=") && htmlText.contains("tooltip"),
        "HTML not bundled or missing tooltips"
    )

    let specs = scratch.appendingPathComponent("specs")
    try run(
        executable,
        [input, specs.path, "--format", "spec", "--filter", "baseline", "--filter", "contender", "--kind", "ecdf"]
    )
    let specManifest = try json(manifest(specs))
    try require((specManifest["plots"] as! [[String: Any]]).count == 2, "OR filtering failed")

    let unsupported = scratch.appendingPathComponent("unsupported")
    try run(executable, [input, unsupported.path, "--occurrence", "3", "--renderer", "/no-such-renderer"])
    let unsupportedManifest = try json(manifest(unsupported))
    try require(
        (unsupportedManifest["plots"] as! [[String: Any]]).allSatisfy { $0["status"] as? String == "unavailable" },
        "unsupported selection needs no renderer"
    )

    let shared = scratch.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
    let unrelated = shared.appendingPathComponent("unrelated.txt")
    try Data("keep me".utf8).write(to: unrelated)
    try run(executable, [input, ".", "--format", "spec", "--kind", "ecdf"], directory: shared)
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
    try run(executable, [input, notDirectory.path, "--format", "spec"], succeeds: false)
    try run(executable, [input, "/proc", "--format", "spec"], succeeds: false)

    let missing = scratch.appendingPathComponent("missing")
    for flags in [
        ["--kind", "bad"],
        ["--format", "bad"],
        ["--occurrence", "0"],
        ["--occurrence", "999"],
        ["--filter", "nomatch"],
        ["--kind", "ecdf", "--kind", "ecdf"],
        ["--format", "spec", "--format", "svg"],
        ["--unknown", "x"],
    ] {
        try run(executable, [input, missing.path] + flags, succeeds: false)
        try require(!FileManager.default.fileExists(atPath: missing.path), "invalid selection created output")
    }

    let malformed = scratch.appendingPathComponent("malformed.json")
    try Data("{}".utf8).write(to: malformed)
    try run(executable, [malformed.path, missing.path, "--format", "spec"], succeeds: false)
    try require(!FileManager.default.fileExists(atPath: missing.path), "invalid evidence created output")

    let failingRenderer = scratch.appendingPathComponent("failing-renderer")
    try Data(
        "#!/bin/sh\nif [ \"$1\" = --version ]; then echo 'vl-convert 1.9.0'; exit 0; fi\nexit 7\n".utf8
    ).write(to: failingRenderer)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: failingRenderer.path)
    let recovery = scratch.appendingPathComponent("recovery")
    try run(executable, [input, recovery.path, "--renderer", failingRenderer.path], succeeds: false)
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
    try run(executable, [input, collision.path, "--renderer", collisionRenderer.path], succeeds: false)
    let collisionFiles = try FileManager.default.contentsOfDirectory(at: collision, includingPropertiesForKeys: nil)
    let conflicting = collisionFiles.filter { $0.pathExtension == "svg" }
    try require(conflicting.count == 1, "missing competing artifact")
    let sentinel = try String(contentsOf: conflicting[0], encoding: .utf8)
    try require(sentinel == "sentinel", "overwrote a file created after preflight")

    try run(executable, ["--help"])
    try run(executable, [input, collision.path, "-h"])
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
