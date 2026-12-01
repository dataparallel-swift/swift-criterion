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

/// An external-renderer or plotting-request failure with a terminal-readable message.
struct BenchmarkPlotError: Error, CustomStringConvertible, Sendable {
    /// A description of the failed request or conversion.
    let description: String

    /// Creates an error describing a failed plotting request.
    init(_ description: String) {
        self.description = description
    }
}

/// A pinned external converter; no renderer is linked into benchmark executables.
struct VLConvertRenderer: Sendable {
    /// Formats supported by the initial plotting adapter.
    enum Format: String, Sendable {
        /// A static vector image.
        case svg
        /// Standalone HTML with bundled JavaScript and chart tooltips.
        case html
    }

    /// The tested renderer release required by this adapter.
    static let version = "1.9.0"
    /// The selected embedded Vega-Lite compiler version.
    static let vegaLiteVersion = "6.1"
    /// Absolute location of the renderer executable.
    let executable: URL

    static func locate(_ explicit: String?) -> URL? {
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

    /// Verifies the executable's version before any conversions.
    ///
    /// - Parameter executable: The downloaded vl-convert executable; no download occurs.
    /// - Throws: A process-launch error or ``BenchmarkPlotError`` for a different version.
    init(executable: URL) throws {
        self.executable = executable.standardizedFileURL
        let process = Process()
        process.executableURL = self.executable
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe

        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "vl-convert \(Self.version)"
        else {
            throw BenchmarkPlotError("expected vl-convert \(Self.version) at \(executable.path)")
        }
    }

    /// Returns the pinned Vega, Vega-Lite and embedding runtime for offline HTML.
    ///
    /// Invokes the converter once with a fixed, inline specification. The adapter
    /// checks the pinned HTML wrapper before extracting its bundled script; it
    /// never extracts executable code from caller-provided evidence.
    /// - Throws: A conversion error or an unsupported HTML-wrapper diagnostic.
    func browserRuntime() throws -> String {
        let specification = Data(
            #"{"data":{"values":[{"x":1}]},"mark":"point","encoding":{"x":{"field":"x","type":"quantitative"}}}"#.utf8
        )
        let html = try String(decoding: render(specification: specification, format: .html), as: UTF8.self)

        let opening = "<script type=\"text/javascript\">"
        guard let start = html.range(of: opening),
              let end = html.range(of: "</script>", range: start.upperBound ..< html.endIndex)
        else { throw BenchmarkPlotError("unsupported vl-convert bundled HTML wrapper") }
        let runtime = String(html[start.upperBound ..< end.lowerBound])
        guard runtime.contains("window.vegaEmbed="),
              runtime.contains("window.vegaLite="),
              !runtime.lowercased().contains("</script")
        else { throw BenchmarkPlotError("missing vl-convert browser runtime") }
        return runtime
    }

    /// Converts a self-contained Vega-Lite specification, leaving it unchanged.
    ///
    /// Uses the pinned compiler and an empty configuration instead of the user's
    /// global config. Converter diagnostics go to stderr; nonzero exit throws.
    /// Input data should be inline for offline rendering. HTML bundles JavaScript;
    /// SVG font appearance still depends on fonts available to the viewing program.
    /// Each call owns a temporary directory and removes it on success or failure.
    ///
    /// - Parameters:
    ///   - specification: UTF-8 Vega-Lite JSON, normally from ``BenchmarkPlots``.
    ///   - format: SVG or bundled HTML.
    /// - Returns: The rendered artifact bytes.
    /// - Throws: A file/process error or ``BenchmarkPlotError`` for unsuccessful conversion.
    func render(specification: Data, format: Format = .svg) throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-plot-" + UUID().uuidString
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let input = directory.appendingPathComponent("plot.vl.json")
        let output = directory.appendingPathComponent("plot." + format.rawValue)
        let config = directory.appendingPathComponent("config.json")
        try specification.write(to: input)
        try Data("{}".utf8).write(to: config)

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "vl2" + format.rawValue,
            "--input",
            input.path,
            "--output",
            output.path,
            "--vl-version",
            Self.vegaLiteVersion,
            "--config",
            config.path,
        ]
        process.arguments! += format == .html ? ["--bundle"] : ["--show-warnings"]
        process.standardOutput = FileHandle.standardError
        process.standardError = FileHandle.standardError

        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw BenchmarkPlotError(
                "vl-convert failed (status \(process.terminationStatus)); editable specification is retained by the caller"
            )
        }
        return try Data(contentsOf: output)
    }
}
