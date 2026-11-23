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
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

private struct PlotCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "criterion-plot",
        abstract: "Generate single-run timing diagnostics.",
        discussion: """
        The input can be a timing result or a timing/memory bundle. Use any writable
        output directory, including . and /tmp. A missing directory is created if
        its parent exists. Every export uses a fresh UUID for its specs, source
        evidence, manifest and rendered artifacts.

        Unavailable plots appear in the manifest with a reason. Repeated names
        remain separate. This command uses saved results from one run.
        """
    )

    enum Format: String, CaseIterable, ExpressibleByArgument {
        case svg
        case html
        case spec
    }

    @Argument(help: .init("Saved result JSON.", valueName: "input.json"), completion: .file(extensions: ["json"]))
    var input: String

    @Argument(help: "Directory for the exported artifacts.", completion: .directory)
    var outputDirectory: String

    @Option(
        name: .customLong("kind"),
        help: """
        Repeat for kde, ecdf, fit, residuals, residuals-fitted or order (default: all). \
        Distributions describe batch averages.
        """,
        completion: .list(BenchmarkPlotKind.allCases.map(\.rawValue)),
        transform: parseKind
    )
    var kinds: [BenchmarkPlotKind] = []

    @Option(name: .customLong("filter"), help: "Select literal name substrings (repeat for OR).")
    var filters: [String] = []

    @Option(help: "Select a one-based document occurrence, before filtering.")
    var occurrence: Int?

    @Option(help: "Artifact format. HTML bundles each plot. Spec exports use no renderer.")
    var format: Format = .svg

    @Option(help: "Path to vl-convert 1.9.0. By default, search PATH.")
    var renderer: String?

    func validate() throws {
        guard Set(kinds).count == kinds.count else { throw ValidationError("Plot kinds must be unique.") }
        guard !filters.contains("") else { throw ValidationError("--filter must not be empty.") }
        if let occurrence, occurrence < 1 {
            throw ValidationError("--occurrence must be a positive integer.")
        }
    }

    private static func parseKind(_ value: String) throws -> BenchmarkPlotKind {
        guard let kind = BenchmarkPlotKind(rawValue: value) else {
            throw ValidationError("Unknown plot kind '\(value)'.")
        }
        return kind
    }

    func run() throws {
        do {
            try generatePlots(self)
        } catch {
            FileHandle.standardError.write(Data("criterion-plot: \(error)\n".utf8))
            throw ExitCode.failure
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

private func generatePlots(_ options: PlotCommand) throws {
    let input = URL(fileURLWithPath: options.input)
    let output = URL(fileURLWithPath: options.outputDirectory)
    let source = try BenchmarkReportSource.read(from: input)
    guard let document = source.timing else {
        throw BenchmarkPlotError("\(input.path): plotting requires timing evidence")
    }
    let exportID = UUID().uuidString.lowercased()
    let prefix = "criterion-" + exportID
    let sourceName = prefix + "-source.json"
    let manifestName = prefix + "-manifest.json"
    let kinds = options.kinds.isEmpty ? BenchmarkPlotKind.allCases : options.kinds
    let plots = try BenchmarkPlots.make(document: document, kinds: kinds, source: sourceName).filter { plot in
        (options.occurrence == nil || plot.occurrence == options.occurrence)
            && (options.filters.isEmpty || options.filters.contains { plot.name.contains($0) })
    }
    guard !plots.isEmpty else { throw BenchmarkPlotError("no matching benchmark occurrences") }
    let needsRenderer = options.format != .spec && plots.contains { $0.specification != nil }
    let renderer = needsRenderer ? try VLConvertRenderer(executable: rendererURL(options.renderer)) : nil
    func stem(_ plot: BenchmarkPlot) -> String {
        "\(prefix)-\(plot.occurrence)-\(plot.kind.rawValue)"
    }

    var planned = [sourceName, manifestName]
    for plot in plots where plot.specification != nil {
        planned.append(stem(plot) + ".vl.json")
        if needsRenderer {
            planned.append(stem(plot) + "." + options.format.rawValue)
        }
    }
    try prepareDirectory(output, filenames: planned, probe: prefix + "-write-probe")

    // Publish specifications and evidence before invoking the converter. A renderer
    // failure leaves a recoverable export, with its manifest still marked prepared.
    try document.json().write(to: output.appendingPathComponent(sourceName), options: .withoutOverwriting)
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
            try spec.write(to: output.appendingPathComponent(filename), options: .withoutOverwriting)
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
            "format": options.format.rawValue,
            "renderer": renderer == nil ? "not invoked" : "vl-convert " + VLConvertRenderer.version,
            "vegaLiteVersion": VLConvertRenderer.vegaLiteVersion,
            "plots": entries,
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(
                to: output.appendingPathComponent(manifestName),
                options: manifestCreated ? .atomic : .withoutOverwriting
            )
        manifestCreated = true
    }
    try writeManifest()
    for (index, plot) in plots.enumerated() {
        if let spec = plot.specification,
           let renderer,
           let format = VLConvertRenderer.Format(rawValue: options.format.rawValue)
        {
            let filename = stem(plot) + "." + options.format.rawValue
            let bytes = try renderer.render(specification: spec, format: format)
            try bytes.write(to: output.appendingPathComponent(filename), options: .withoutOverwriting)
            entries[index]["status"] = "rendered"
            entries[index]["artifact"] = filename
            try writeManifest()
        }
        let status = plot.unavailableReason ?? options.format.rawValue
        print("\(plot.occurrence) \(plot.name) [\(plot.kind.rawValue)]: \(status)")
    }
    print("Manifest: " + output.appendingPathComponent(manifestName).path)
}

PlotCommand.main()
