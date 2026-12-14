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

/// A version-checked external converter; no renderer is linked into benchmark executables.
struct VLConvertRenderer: Sendable {
    /// Formats supported by the initial plotting adapter.
    enum Format: String, Sendable {
        /// A static vector image.
        case svg
        /// Standalone HTML with bundled JavaScript and chart tooltips.
        case html
    }

    /// The selected embedded Vega-Lite compiler version.
    static let vegaLiteVersion = "6.1"
    private static let scriptOpening = #"<script type="text/javascript">"#
    private static let installationHint = "Install vl-convert 1.9.0 (scripts/install-vl-convert.sh in a Criterion checkout) "
        + "and put it first on PATH or pass --renderer PATH."

    /// Absolute location of the renderer executable.
    let executable: URL
    /// The validated renderer version recorded in the generated artifacts.
    let version: String

    /// Checks the explicit path or the first executable on PATH.
    static func load(_ explicit: String?) throws -> Self {
        if let explicit {
            return try Self(executable: URL(fileURLWithPath: explicit))
        }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(
            separator: ":",
            omittingEmptySubsequences: false
        ) {
            let path = URL(fileURLWithPath: String(directory)).appendingPathComponent("vl-convert")
            if FileManager.default.isExecutableFile(atPath: path.path) {
                return try Self(executable: path)
            }
        }
        throw BenchmarkPlotError("vl-convert 1.9.x not found on PATH.\n\(installationHint)")
    }

    /// Verifies the executable's version before any conversions.
    ///
    /// - Parameter executable: The downloaded vl-convert executable; no download occurs.
    /// - Throws: A temporary-file error or ``BenchmarkPlotError`` for a failed version check.
    init(executable: URL) throws {
        self.executable = executable.standardizedFileURL
        let process = Process()
        process.executableURL = self.executable
        process.arguments = ["--version"]
        let pipe = Pipe()
        process.standardOutput = pipe
        // A separate file lets the child write stderr while we drain stdout.
        let errorLog = FileManager.default.temporaryDirectory.appendingPathComponent("criterion-version-\(UUID())")
        try Data().write(to: errorLog, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: errorLog) }
        let errors = try FileHandle(forUpdating: errorLog)
        defer { try? errors.close() }
        process.standardError = errors

        let expected = "expected stable vl-convert 1.9.x at \(self.executable.path)"
        do {
            try process.run()
        } catch {
            throw BenchmarkPlotError(
                "\(expected), but could not run --version. \(error.localizedDescription)\n" + Self.installationHint
            )
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let reported = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let exitedNormally = process.terminationReason == .exit
        if exitedNormally, process.terminationStatus == 0,
           let match = reported.wholeMatch(of: #/vl-convert (1\.9\.(?:0|[1-9][0-9]*))/#)
        {
            version = String(match.1)
            return
        }

        let detail = reported.isEmpty ? "no output" : String(reflecting: String(reported.prefix(200)))
        let failure = if !exitedNormally {
            "was terminated by signal \(process.terminationStatus) (\(detail))"
        } else if process.terminationStatus != 0 {
            "exited with status \(process.terminationStatus) (\(detail))"
        } else {
            "returned \(detail)"
        }
        try? errors.seek(toOffset: 0)
        let stderr = String(decoding: (try? errors.read(upToCount: 800)) ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let errorDetail = stderr.isEmpty ? "" : "\nRenderer stderr: \(String(reflecting: String(stderr.prefix(200))))"
        throw BenchmarkPlotError("\(expected), but --version \(failure).\(errorDetail)\n\(Self.installationHint)")
    }

    /// Returns the bundled Vega, Vega-Lite and embedding runtime for offline HTML.
    ///
    /// Invokes the converter once with a fixed, inline specification. The adapter
    /// checks the HTML wrapper before extracting its bundled script; it
    /// never extracts executable code from caller-provided evidence.
    /// - Throws: A conversion error or an unsupported HTML-wrapper diagnostic.
    func browserRuntime() throws -> String {
        let specification = Data(
            #"{"data":{"values":[{"x":1}]},"mark":"point","encoding":{"x":{"field":"x","type":"quantitative"}}}"#.utf8
        )
        let html = try String(decoding: render(specification: specification, format: .html), as: UTF8.self)

        guard let start = html.range(of: Self.scriptOpening),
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
        let data = try Data(contentsOf: output)
        guard format == .html else { return data }

        // Keep the license notices with the script when a report extracts it.
        var html = String(decoding: data, as: UTF8.self)
        guard let script = html.range(of: Self.scriptOpening) else {
            throw BenchmarkPlotError("unsupported vl-convert bundled HTML wrapper")
        }
        html.insert(contentsOf: "\n/*!\n\(chartRuntimeNotices)\n*/\n", at: script.upperBound)
        return Data(html.utf8)
    }
}
