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
import CriterionCommandSupport
import Foundation

/// Command-line syntax, selection or configuration errors. Measurement failures
/// retain the library's benchmark/phase context instead.
package struct BenchmarkCommandError: Error, CustomStringConvertible, Sendable {
    /// A readable diagnostic describing the argument error.
    package var description: String {
        diagnostic.message
    }

    package let diagnostic: CommandArgumentDiagnostic

    init(_ diagnostic: CommandArgumentDiagnostic) {
        self.diagnostic = diagnostic
    }
}

/// Completed command output. List/help/smoke commands have no timing document.
package struct BenchmarkCommandResult: Sendable {
    /// The complete human-readable output, including all completed timing rows.
    package let text: String
    /// The timing document, or nil for help, listing and smoke commands.
    package let document: BenchmarkDocument?
    /// Requested destination, preflighted before collection but not yet written.
    package let outputURL: URL?

    /// Whether publication permits atomic replacement of an existing regular file.
    package let overwrite: Bool

    init(text: String, document: BenchmarkDocument?, outputURL: URL? = nil, overwrite: Bool = false) {
        self.text = text
        self.document = document
        self.outputURL = outputURL
        self.overwrite = overwrite
    }

    /// Publishes a completed timing document at the requested destination.
    ///
    /// Failure leaves the complete result available for retry or recovery elsewhere.
    /// Replacement follows the `--force` policy selected for this run.
    ///
    /// - Returns: The destination URL, or nil if no document output was requested.
    /// - Throws: A Criterion `BenchmarkPublicationError` retaining the destination
    ///   and original encoding or filesystem error.
    @discardableResult
    package func publish() throws -> URL? {
        guard let outputURL, let document else { return nil }
        try document.write(to: outputURL, overwrite: overwrite)
        return outputURL
    }
}

/// Timing collection for the unified command, which runs each measurement in a
/// fresh worker unless `--in-process` is selected.
package enum TimingCommand {
    /// Parses explicit arguments and collects in the caller's process. Help and
    /// listing return text only. A timing document is returned unpublished.
    package static func run(
        _ suite: BenchmarkSuite,
        arguments: [String],
        metadata: BenchmarkCommandMetadata = .init(),
        output: ((String) -> Void)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> BenchmarkCommandResult {
        let options: BenchmarkArguments
        do {
            options = try BenchmarkArguments.parse(["--only-timing"] + arguments)
        } catch {
            let diagnostic = CommandArgumentDiagnostic(error, for: BenchmarkArguments.self)
            guard diagnostic.status == 0 else { throw BenchmarkCommandError(diagnostic) }
            return .init(text: diagnostic.text, document: nil)
        }

        return try await collect(
            suite,
            options: options,
            commandLine: ["timing"] + arguments,
            metadata: metadata,
            output: output,
            errorOutput: errorOutput,
            executable: nil,
            isolation: isolation
        )
    }

    package static func collect(
        _ suite: BenchmarkSuite,
        options: BenchmarkArguments,
        commandLine: [String],
        metadata: BenchmarkCommandMetadata,
        output: ((String) -> Void)?,
        errorOutput: ((String) -> Void)?,
        executable: WorkerProcess.Executable?,
        isolation: isolated (any Actor)?
    ) async throws -> BenchmarkCommandResult {
        let units = suite.collectionUnits
        let manifest = units.map(TimingUnitDescriptor.init)
        let selection = manifest.indices.filter { index in
            manifest[index].members.contains { options.matches($0.name) }
        }
        guard !selection.isEmpty else { throw EmptySelection() }
        // Validate metadata before expensive work, without running discovery commands.
        let provenance = try metadata.provenance(.init(), commandLine: commandLine)
        let selected = selection.flatMap { manifest[$0].members }

        if options.list {
            return .init(text: selected.enumerated().map { index, entry in
                let label = selected.filter { $0.name == entry.name }.count > 1
                    ? "\(entry.name) [occurrence \(index + 1)]"
                    : entry.name
                if let reason = entry.unsupportedReason {
                    return "\(label) [unsupported: \(reason)]"
                }
                return "\(label) [\(entry.execution!.rawValue)]"
            }.joined(separator: "\n"), document: nil)
        }
        if options.smoke {
            let iterations = options.smokeIterations ?? 1
            if let warning = debugWarning(isDebugBuild: BenchmarkRunner.isDebugBuild) {
                errorOutput?(warning)
            }
            try await BenchmarkRunner.smokeAsync(
                BenchmarkSuite(units: selection.map { units[$0] }),
                iterations: iterations,
                isolation: isolation
            )
            let supported = selected.filter { $0.unsupportedReason == nil }.count
            return .init(
                text: "Smoke passed: \(supported) cases, \(selected.count - supported) unsupported; "
                    + "\(iterations) operations per case.",
                document: nil
            )
        }

        let outputURL = options.output.map { URL(fileURLWithPath: $0) }
        if let outputURL {
            try BenchmarkDocument.preflightWrite(to: outputURL, overwrite: options.overwrite)
        }
        if let warning = debugWarning(isDebugBuild: BenchmarkRunner.isDebugBuild) {
            errorOutput?(warning)
        }

        let names = selected.map(\.name)
        let nameWidth = names.enumerated().map { label($1, at: $0, names: names).count }.max() ?? 0
        var completed = 0
        func progress(_ event: BenchmarkProgressEvent) {
            switch event {
            case let .started(name):
                errorOutput?("Running \(name)…")
            case let .completed(benchmarks, comparison, estimates):
                if let output {
                    let labels = Dictionary(uniqueKeysWithValues: benchmarks.enumerated().map {
                        ($1.id, label($1.name, at: completed + $0, names: names))
                    })
                    let text = render(
                        benchmarks: benchmarks,
                        comparisons: comparison.map { [$0] } ?? [],
                        estimates: estimates,
                        view: options.view,
                        nameWidth: nameWidth,
                        label: { labels[$0]! }
                    )
                    output(text)
                }
                completed += benchmarks.count
            }
        }

        let document: BenchmarkDocument
        if let executable, !options.inProcess {
            let configuration = options.benchmarkConfiguration
            let comparisonSeed = options.roundSeed
            let command = Task {
                try await collectInWorkers(
                    executable: executable,
                    manifest: manifest,
                    selection: selection,
                    configuration: configuration,
                    comparisonSeed: comparisonSeed,
                    provenance: provenance,
                    progress: progress,
                    isolation: isolation
                )
            }
            document = try await WorkerProcess.waitForCommand(command)
        } else {
            let result = try await BenchmarkRunner.runAsync(
                BenchmarkSuite(units: selection.map { units[$0] }),
                configuration: options.benchmarkConfiguration,
                comparisonSeed: options.roundSeed,
                isolation: isolation,
                progress: progress
            )
            document = try result.document(provenance: metadata.provenance(result.identity, commandLine: commandLine))
        }
        return .init(
            text: render(document, view: options.view),
            document: document,
            outputURL: outputURL,
            overwrite: options.overwrite
        )
    }

    package static func finish(_ result: BenchmarkCommandResult) {
        if result.document == nil {
            CommandOutput.standardOutput(result.text)
        }
        if !publish(result, output: CommandOutput.standardOutput, errorOutput: CommandOutput.standardError) {
            exit(1)
        }
    }

    static func debugWarning(isDebugBuild: Bool) -> String? {
        isDebugBuild ? "warning: Criterion was compiled with DEBUG enabled; benchmark timings may be affected." : nil
    }
}
