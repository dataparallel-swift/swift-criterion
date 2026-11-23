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
import CriterionReporting
import Foundation
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

private let usage = """
Usage: criterion-plot INPUT.json OUTPUT_DIRECTORY [options]

Generate single-run timing diagnostics into any writable directory, including .
and /tmp. The input may be a timing result or a timing/memory bundle. A missing
directory is created if its parent exists. Each export uses a fresh UUID for
its specs, source evidence, manifest and rendered artifacts.

  --kind KIND        Repeat for kde, ecdf, fit, residuals, residuals-fitted, order;
                     defaults to all. Distributions are batch averages, not latency.
  --filter TEXT      Repeat for literal name substrings (OR).
  --occurrence N     Select a one-based document occurrence (before filtering).
  --format FORMAT    svg (default), html (bundled per plot), or spec (no renderer).
  --renderer PATH    vl-convert 1.9.0 executable; defaults to searching PATH.
  -h, --help         Show this help.

Unavailable plots appear in the manifest with a reason, never an invented curve.
Repeated names remain separate. No benchmarks run and no cross-run ratios are made.
"""

private struct Options {
    var input: URL
    var output: URL
    var kinds: [BenchmarkPlotKind] = []
    var filters: [String] = []
    var occurrence: Int?
    var format = "svg"
    var renderer: String?

    init(_ arguments: [String]) throws {
        guard arguments.count >= 2 else {
            throw BenchmarkPlotError(usage)
        }
        input = URL(fileURLWithPath: arguments[0])
        output = URL(fileURLWithPath: arguments[1])

        var index = 2
        var singles: Set<String> = []
        while index < arguments.count {
            let flag = arguments[index]
            guard index + 1 < arguments.count else {
                throw BenchmarkPlotError("missing value for \(flag)")
            }
            let value = arguments[index + 1]
            if !["--kind", "--filter"].contains(flag), !singles.insert(flag).inserted {
                throw BenchmarkPlotError("duplicate option \(flag)")
            }
            switch flag {
            case "--kind":
                guard let kind = BenchmarkPlotKind(rawValue: value), !kinds.contains(kind) else {
                    throw BenchmarkPlotError("invalid or duplicate plot kind: \(value)")
                }
                kinds.append(kind)
            case "--filter":
                guard !value.isEmpty else {
                    throw BenchmarkPlotError("filter must not be empty")
                }
                filters.append(value)
            case "--occurrence":
                guard let n = Int(value), n > 0 else {
                    throw BenchmarkPlotError("occurrence must be a positive integer")
                }
                occurrence = n
            case "--format":
                guard ["svg", "html", "spec"].contains(value) else {
                    throw BenchmarkPlotError("format must be svg, html or spec")
                }
                format = value
            case "--renderer": renderer = value
            default: throw BenchmarkPlotError("unknown option: \(flag)")
            }
            index += 2
        }

        if kinds.isEmpty {
            kinds = BenchmarkPlotKind.allCases
        }
    }
}

private func rendererURL(_ explicit: String?) throws -> URL {
    if let explicit {
        return URL(fileURLWithPath: explicit)
    }
    for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(
        separator: ":",
        omittingEmptySubsequences: false
    ) {
        let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("vl-convert")
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
    }
    throw BenchmarkPlotError(
        "vl-convert not found; run scripts/install-vl-convert.sh and supply --renderer PATH, or use --format spec"
    )
}

private func prepareDirectory(_ directory: URL, filenames: [String], probe: String) throws {
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
        guard isDirectory.boolValue else { throw BenchmarkPlotError("output is not a directory: " + directory.path) }
    } else if mkdir(directory.path, 0o755) != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    for name in filenames {
        let path = directory.appendingPathComponent(name).path
        var info = stat()
        if lstat(path, &info) == 0 {
            throw BenchmarkPlotError("output already exists: " + path)
        }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // Check the actual write operation rather than relying on permission-bit
    // inspection. Exclusive final writes still protect against later conflicts.
    let temporary = directory.appendingPathComponent(probe)
    try Data().write(to: temporary, options: .withoutOverwriting)
    try FileManager.default.removeItem(at: temporary)
}

private func run(_ arguments: [String]) throws {
    if arguments.contains("--help") || arguments.contains("-h") {
        print(usage)
        return
    }

    let options = try Options(arguments)
    let source = try BenchmarkReportSource.read(from: options.input)
    guard let document = source.timing else {
        throw BenchmarkPlotError("\(options.input.path): plotting requires timing evidence")
    }
    let exportID = UUID().uuidString.lowercased()
    let prefix = "criterion-" + exportID
    let sourceName = prefix + "-source.json"
    let manifestName = prefix + "-manifest.json"
    let plots = try BenchmarkPlots.make(document: document, kinds: options.kinds, source: sourceName).filter { plot in
        (options.occurrence == nil || plot.occurrence == options.occurrence)
            && (options.filters.isEmpty || options.filters.contains { plot.name.contains($0) })
    }
    guard !plots.isEmpty else { throw BenchmarkPlotError("no matching benchmark occurrences") }
    let needsRenderer = options.format != "spec" && plots.contains { $0.specification != nil }
    let renderer = needsRenderer ? try VLConvertRenderer(executable: rendererURL(options.renderer)) : nil
    func stem(_ plot: BenchmarkPlot) -> String {
        "\(prefix)-\(plot.occurrence)-\(plot.kind.rawValue)"
    }

    var planned = [sourceName, manifestName]
    for plot in plots where plot.specification != nil {
        planned.append(stem(plot) + ".vl.json")
        if needsRenderer {
            planned.append(stem(plot) + "." + options.format)
        }
    }
    try prepareDirectory(options.output, filenames: planned, probe: prefix + "-write-probe")

    // Publish specifications and evidence before invoking the converter. A renderer
    // failure leaves a recoverable export, with its manifest still marked prepared.
    try document.json().write(to: options.output.appendingPathComponent(sourceName), options: .withoutOverwriting)
    var entries: [[String: Any]] = []
    for plot in plots {
        var entry: [String: Any] = [
            "benchmarkID": plot.benchmarkID.uuidString,
            "occurrence": plot.occurrence,
            "name": plot.name,
            "kind": plot.kind.rawValue,
        ]
        if let spec = plot.specification {
            let filename = stem(plot) + ".vl.json"
            try spec.write(to: options.output.appendingPathComponent(filename), options: .withoutOverwriting)
            entry["status"] = "prepared"
            entry["specification"] = filename
        } else {
            entry["status"] = "unavailable"
            entry["reason"] = plot.unavailableReason
        }
        entries.append(entry)
    }

    var manifestCreated = false
    func writeManifest() throws {
        let manifest: [String: Any] = [
            "schemaVersion": 1,
            "exportID": exportID,
            "source": sourceName,
            "format": options.format,
            "renderer": renderer == nil ? "not invoked" : "vl-convert " + VLConvertRenderer.version,
            "vegaLiteVersion": VLConvertRenderer.vegaLiteVersion,
            "plots": entries,
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(
                to: options.output.appendingPathComponent(manifestName),
                options: manifestCreated ? .atomic : .withoutOverwriting
            )
        manifestCreated = true
    }
    try writeManifest()
    for (index, plot) in plots.enumerated() {
        if let spec = plot.specification,
           let renderer,
           let format = VLConvertRenderer.Format(rawValue: options.format)
        {
            let filename = stem(plot) + "." + options.format
            let bytes = try renderer.render(specification: spec, format: format)
            try bytes.write(to: options.output.appendingPathComponent(filename), options: .withoutOverwriting)
            entries[index]["status"] = "rendered"
            entries[index]["artifact"] = filename
            try writeManifest()
        }
        print("\(plot.occurrence) \(plot.name) [\(plot.kind.rawValue)]: \(plot.unavailableReason ?? options.format)")
    }
    print("Manifest: " + options.output.appendingPathComponent(manifestName).path)
}

do {
    try run(Array(CommandLine.arguments.dropFirst()))
} catch {
    FileHandle.standardError.write(Data("criterion-plot: \(error)\n".utf8))
    exit(1)
}
