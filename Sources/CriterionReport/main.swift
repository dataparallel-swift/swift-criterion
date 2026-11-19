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
import CriterionCommandSupport
import CriterionReporting
import Foundation
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

private let usage = """
Usage: criterion-report INPUT.json [INPUT.json ...] --output REPORT.html [options]
       criterion-report --manifest GROUPS.json --output REPORT.html [options]

Compose validated timing and memory evidence into one offline HTML report.
Positional inputs form one group. A manifest defines multiple named groups;
its input paths resolve relative to the manifest, never the working directory.

  -o, --output PATH  Output HTML file; parent directory must exist.
  -f, --force        Atomically replace an existing regular output file.
  --title TEXT       Report title (default: Criterion report).
  --manifest PATH    Schema-1 JSON: {"schemaVersion":1,"groups":[
                       {"name":"Program","inputs":["timing.json","memory.json"]}]}
  --renderer PATH    vl-convert 1.9.0; otherwise search PATH. Needed for charts.
  -h, --help         Show this help.

Timing and memory stay separate. Repeated inputs/names remain separate;
no cross-document association, pooling or speedup analysis is performed.
Sources and editable plot specifications are embedded for download.
"""

private struct Manifest: Decodable {
    let schemaVersion: Int
    let groups: [Group]

    struct Group: Decodable {
        let name: String
        let inputs: [String]
    }
}

private struct Options {
    var inputs: [String] = []
    var output: URL
    var title = "Criterion report"
    var manifest: URL?
    var renderer: String?
    var overwrite = false

    init(_ arguments: [String]) throws {
        var destination: URL?
        var singles: Set<String> = []
        var index = 0
        while index < arguments.count {
            let argument = CommandOption.canonical(arguments[index])
            if argument.hasPrefix("--") {
                guard ["--output", "--title", "--manifest", "--renderer", "--force"].contains(argument) else {
                    throw BenchmarkPlotError("unknown option: \(argument)")
                }
                guard singles.insert(argument).inserted else {
                    throw BenchmarkPlotError("duplicate option: \(argument)")
                }
                if argument == "--force" {
                    overwrite = true
                    index += 1
                    continue
                }
                guard index + 1 < arguments.count, !CommandOption.isOption(arguments[index + 1]) else {
                    throw BenchmarkPlotError("missing value for \(argument)")
                }
                let value = arguments[index + 1]
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw BenchmarkPlotError("blank value for \(argument)")
                }
                switch argument {
                case "--output": destination = URL(fileURLWithPath: value)
                case "--title": title = value
                case "--manifest": manifest = URL(fileURLWithPath: value)
                default: renderer = value
                }
                index += 2
            } else {
                guard !argument.hasPrefix("-") else { throw BenchmarkPlotError("unknown option: \(argument)") }
                inputs.append(argument)
                index += 1
            }
        }

        guard let destination, (manifest == nil && !inputs.isEmpty) || (manifest != nil && inputs.isEmpty) else {
            throw BenchmarkPlotError("provide input files OR --manifest, and --output\n" + usage)
        }
        output = destination
    }

    func groups() throws -> [BenchmarkReportGroup] {
        func read(_ path: URL) throws -> BenchmarkReportSource {
            do {
                return try BenchmarkReportSource(name: path.lastPathComponent, data: Data(contentsOf: path))
            } catch {
                throw BenchmarkPlotError("\(path.path): \(error)")
            }
        }

        guard let manifest else {
            return try [BenchmarkReportGroup(name: title, sources: inputs.map { try read(URL(fileURLWithPath: $0)) })]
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
                return try read(
                    URL(fileURLWithPath: path, relativeTo: manifest.deletingLastPathComponent()).absoluteURL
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

private func run(_ arguments: [String]) throws {
    if arguments.contains("--help") || arguments.contains("-h") {
        print(usage)
        return
    }

    let options = try Options(arguments)
    try BenchmarkFilePublication.preflight(to: options.output, overwrite: options.overwrite)
    let groups = try options.groups()
    let needsRenderer = groups.contains { $0.sources.contains { $0.needsRenderer } }
    let renderer = needsRenderer ? try rendererURL(options.renderer).map { try VLConvertRenderer(executable: $0) } : nil
    let html = try BenchmarkReport.html(groups: groups, title: options.title, renderer: renderer)
    try BenchmarkFilePublication.write(html, to: options.output, overwrite: options.overwrite)
    print("Report: " + options.output.path)
}

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("criterion-report: \(error)\n".utf8))
    exit(1)
}
