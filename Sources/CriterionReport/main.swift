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

import ArgumentParser
import Criterion
import CriterionReporting
import Foundation

private struct Manifest: Decodable {
    let schemaVersion: Int
    let groups: [Group]

    struct Group: Decodable {
        let name: String
        let inputs: [String]
    }
}

private struct ReportCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "criterion-report",
        abstract: "Compose saved results into an offline HTML report.",
        discussion: """
        Common invocations
          criterion-report timing.json memory.json -o report.html
          criterion-report --manifest groups.json -o report.html
          criterion-report --compare baseline.json candidate.json -o comparison.html

        Inputs may be standalone timing or memory results or timing/memory bundles.
        Positional inputs form one group. A manifest defines multiple named groups
        and its inputs resolve relative to the manifest. In composition mode, each
        timing and memory input is presented independently. Source evidence and
        editable plot specifications are embedded for download.
        """
    )

    @Argument(help: .init("Saved result JSON files.", valueName: "input.json"), completion: .file(extensions: ["json"]))
    var inputs: [String] = []

    @Option(name: .shortAndLong, help: "Output HTML path. Parent directory must exist.")
    var output: String

    @Flag(name: "-f --force", help: "Atomically replace an existing regular output file.")
    var overwrite = false

    @Option(help: "Report title (default for composition: Criterion report).")
    var title: String?

    @Flag(help: "Compare each shared measurement kind, baseline first.")
    var compare = false

    @Option(
        help: """
        Schema-1 group manifest, for example \
        {"schemaVersion": 1, "groups": [{"name": "Program", "inputs": ["timing.json", "memory.json"]}]}.
        """,
        completion: .file(extensions: ["json"])
    )
    var manifest: String?

    @Option(help: """
    Path to vl-convert 1.9.0 for charts. By default, search PATH. Comparison tables can render without it.
    """)
    var renderer: String?

    func validate() throws {
        for (flag, value) in [
            ("--output", output),
            ("--title", title),
            ("--manifest", manifest),
            ("--renderer", renderer),
        ] {
            if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("\(flag) requires a nonblank value.")
            }
        }
        if compare {
            guard manifest == nil, inputs.count == 2 else {
                throw ValidationError("--compare requires exactly two inputs: BASELINE.json CANDIDATE.json")
            }
        } else {
            let hasManifest = manifest != nil
            let hasInputs = !inputs.isEmpty
            guard hasManifest != hasInputs else {
                throw ValidationError("Provide input files or --manifest.")
            }
        }
    }

    func run() throws {
        do {
            try generateReport(self)
        } catch {
            FileHandle.standardError.write(Data("criterion-report: \(error)\n".utf8))
            throw ExitCode.failure
        }
    }

    func positionalSources() throws -> [BenchmarkReportSource] {
        try inputs.map { try BenchmarkReportSource.read(from: URL(fileURLWithPath: $0)) }
    }

    func groups() throws -> [BenchmarkReportGroup] {
        guard let manifest = manifest.map({ URL(fileURLWithPath: $0) }) else {
            return try [BenchmarkReportGroup(name: title ?? "Criterion report", sources: positionalSources())]
        }
        let decoded = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifest))
        guard decoded.schemaVersion == 1, !decoded.groups.isEmpty else {
            throw BenchmarkPlotError("unsupported or empty report manifest")
        }
        return try decoded.groups.map { group in
            let sources = try group.inputs.map { path in
                guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BenchmarkPlotError("blank manifest input")
                }
                return try BenchmarkReportSource.read(
                    from: URL(fileURLWithPath: path, relativeTo: manifest.deletingLastPathComponent()).absoluteURL
                )
            }
            return try BenchmarkReportGroup(name: group.name, sources: sources)
        }
    }
}

private func rendererURL(_ explicit: String?) -> URL? {
    if let explicit {
        return URL(fileURLWithPath: explicit)
    }
    for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(
        separator: ":",
        omittingEmptySubsequences: false
    ) {
        let path = URL(fileURLWithPath: String(directory)).appendingPathComponent("vl-convert")
        if FileManager.default.isExecutableFile(atPath: path.path) {
            return path
        }
    }
    return nil
}

private func generateReport(_ options: ReportCommand) throws {
    let output = URL(fileURLWithPath: options.output)
    try BenchmarkFilePublication.preflight(to: output, overwrite: options.overwrite)
    let html: Data
    if options.compare {
        let sources = try options.positionalSources()
        let renderer = sources.allSatisfy(\.needsRenderer)
            ? try rendererURL(options.renderer).map { try VLConvertRenderer(executable: $0) }
            : nil
        html = try BenchmarkReport.html(
            baseline: sources[0],
            candidate: sources[1],
            title: options.title,
            renderer: renderer
        )
    } else {
        let groups = try options.groups()
        let needsRenderer = groups.contains { $0.sources.contains { $0.needsRenderer } }
        let renderer = needsRenderer
            ? try rendererURL(options.renderer).map { try VLConvertRenderer(executable: $0) }
            : nil
        html = try BenchmarkReport.html(groups: groups, title: options.title ?? "Criterion report", renderer: renderer)
    }
    try BenchmarkFilePublication.write(html, to: output, overwrite: options.overwrite)
    print("Report: " + output.path)
}

ReportCommand.main()
