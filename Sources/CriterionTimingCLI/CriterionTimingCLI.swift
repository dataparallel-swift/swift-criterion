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

/// Build evidence stamped by the executable, shared by timing and memory commands.
public typealias BenchmarkCommandMetadata = CriterionCommandSupport.BenchmarkCommandMetadata

/// Completed command output. List/help/smoke commands have no timing document.
public struct BenchmarkCommandResult: Sendable {
    /// The complete human-readable output, including all completed timing rows.
    public let text: String
    /// The timing document, or nil for help, listing and smoke commands.
    public let document: BenchmarkDocument?
    /// Requested destination, preflighted before collection but not yet written.
    public let outputURL: URL?

    /// Whether publication permits atomic replacement of an existing regular file.
    public let overwrite: Bool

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
    public func publish() throws -> URL? {
        guard let outputURL, let document else { return nil }
        try document.write(to: outputURL, overwrite: overwrite)
        return outputURL
    }
}

/// Runs a standalone benchmark command or provides its executable entry point.
///
/// Use `run` for explicit arguments and recoverable errors. Use `main` for process
/// arguments, terminal output, publication recovery and exit status.
public enum BenchmarkCommand {
    /// Executes a command with explicit arguments and returns its complete output.
    ///
    /// Listing and filtering do not run setup. Full timing runs return a validated
    /// document; `--output` is preflighted before setup but not written. Call the
    /// returned result's `publish()` separately. See ``usage`` for option semantics.
    ///
    /// Comparisons are selected as whole groups. Collection runs in-process, and
    /// execution and callbacks inherit caller isolation. Both callbacks run outside
    /// timing and may affect later measurements. Omit them for silent execution;
    /// the returned text always contains the full report.
    ///
    /// - Parameters:
    ///   - suite: Independent benchmarks and explicit comparisons to select from.
    ///   - arguments: Options excluding the executable name (`argv[0]`).
    ///   - executableName: The invocation name for generated help and command provenance.
    ///   - metadata: Caller-stamped build, source and selected environment evidence.
    ///   - output: Optional completed result blocks, delivered outside timing.
    ///   - errorOutput: Optional running status and DEBUG-build warnings.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    /// - Returns: Complete text and, for timing runs, the document and output URL.
    /// - Throws: ``BenchmarkCommandError`` for invalid arguments or empty selections,
    ///   or a Criterion validation, execution, cleanup or publication-preflight error.
    ///   Execution failure returns no partial command result.
    public static func run(
        _ suite: BenchmarkSuite,
        arguments: [String],
        executableName: String = "timing-benchmarks",
        metadata: BenchmarkCommandMetadata = .init(),
        output: ((String) -> Void)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> BenchmarkCommandResult {
        try await runCommand(
            suite,
            arguments: arguments,
            executableName: executableName,
            metadata: metadata,
            output: output,
            errorOutput: errorOutput,
            standalone: false,
            isolation: isolation
        )
    }

    private static func runCommand(
        _ suite: BenchmarkSuite,
        arguments: [String],
        executableName: String,
        metadata: BenchmarkCommandMetadata,
        output: ((String) -> Void)?,
        errorOutput: ((String) -> Void)?,
        standalone: Bool,
        isolation: isolated (any Actor)?
    ) async throws -> BenchmarkCommandResult {
        let input: CommandInput<BenchmarkArguments>
        do {
            input = try CommandInput(arguments, executablePath: executableName)
        } catch {
            throw BenchmarkCommandError(error)
        }
        let options: BenchmarkArguments
        switch input {
        case let .information(text): return .init(text: text, document: nil)
        case let .options(parsed): options = parsed
        }

        let units = suite.collectionUnits
        let manifest = units.map(TimingUnitDescriptor.init)
        let selection = manifest.indices.filter { index in
            manifest[index].members.contains { options.matches($0.name) }
        }
        guard !selection.isEmpty else {
            let diagnostic = EmbeddedCommandName.withExecutable(executableName) {
                CommandArgumentDiagnostic(ValidationError("no benchmark cases selected"), for: BenchmarkArguments.self)
            }
            throw BenchmarkCommandError(diagnostic)
        }
        // Validate metadata before expensive work, without running discovery commands.
        let commandLine = [executableName] + arguments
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
        if standalone, !options.inProcess {
            let executable = try WorkerProcess.Executable(url: WorkerProcess.currentExecutable())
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

    /// Runs the executable interface using process arguments and terminal output.
    ///
    /// Runs each independent measurement or matched comparison in a fresh worker
    /// by default. Comparisons with unsupported members measure each supported
    /// occurrence independently. The executable reconstructs the same definitions
    /// in every worker. `--in-process` collects in the caller's process.
    /// Streams completed results once to stdout and running status/warnings to stderr.
    /// Usage errors exit 64. Execution and publication failures exit 1. Publication failure
    /// attempts complete JSON recovery in temporary storage, then on stderr if needed.
    /// Use `run` when the caller needs to handle errors. See <doc:UsingCommand>.
    ///
    /// - Parameters:
    ///   - suite: Independent benchmarks and explicit comparisons to select from.
    ///   - metadata: Caller-stamped build, source and selected environment evidence.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    public static func main(
        _ suite: BenchmarkSuite,
        metadata: BenchmarkCommandMetadata = .init(),
        isolation: isolated (any Actor)? = #isolation
    ) async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == workerFlag {
                try await worker(suite, arguments: arguments, isolation: isolation)
                exit(0)
            }
            if arguments.first == MemoryWorkerRequest.residentFlag {
                try await runResidentWorker(suite, arguments: arguments, metadata: metadata, isolation: isolation)
                exit(0)
            }
            let result = try await runCommand(
                suite,
                arguments: arguments,
                executableName: CommandLine.arguments[0],
                metadata: metadata,
                output: CommandOutput.standardOutput,
                errorOutput: CommandOutput.standardError,
                standalone: true,
                isolation: isolation
            )
            if result.document == nil {
                CommandOutput.standardOutput(result.text)
            }
            if !publish(result, output: CommandOutput.standardOutput, errorOutput: CommandOutput.standardError) {
                exit(1)
            }
        } catch is CancellationError {
            CommandOutput.standardError("error: interrupted")
            exit(1)
        } catch let error as BenchmarkCommandError {
            CommandOutput.standardError(error.diagnostic.text)
            exit(error.diagnostic.status)
        } catch {
            CommandOutput.standardError("error: \(error)")
            exit(1)
        }
    }

    /// Executes a command using an array of independent benchmark definitions.
    ///
    /// Creates a suite and uses the suite overload's selection, output and failure
    /// contracts. It remains silent unless output callbacks are supplied.
    ///
    /// - Parameters:
    ///   - benchmarks: Independent definitions to select from.
    ///   - arguments: Options excluding the executable name (`argv[0]`).
    ///   - executableName: The invocation name for generated help and command provenance.
    ///   - metadata: Caller-stamped build, source and selected environment evidence.
    ///   - output: Optional completed result blocks, delivered outside timing.
    ///   - errorOutput: Optional running status and DEBUG-build warnings.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    /// - Returns: Complete text and, for timing runs, the document and output URL.
    /// - Throws: A command or Criterion error, including invalid suite definitions.
    ///   See the suite overload for failure categories.
    public static func run(
        _ benchmarks: [Benchmark],
        arguments: [String],
        executableName: String = "timing-benchmarks",
        metadata: BenchmarkCommandMetadata = .init(),
        output: ((String) -> Void)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> BenchmarkCommandResult {
        try await run(
            BenchmarkSuite(benchmarks: benchmarks),
            arguments: arguments,
            executableName: executableName,
            metadata: metadata,
            output: output,
            errorOutput: errorOutput,
            isolation: isolation
        )
    }

    /// Runs the executable interface for independent benchmark definitions.
    ///
    /// Uses the suite overload's output, publication recovery and exit-status behavior.
    ///
    /// - Parameters:
    ///   - benchmarks: Independent definitions to select from.
    ///   - metadata: Caller-stamped build, source and selected environment evidence.
    ///   - isolation: The actor isolation for collection, defaulting to the caller's isolation.
    public static func main(
        _ benchmarks: [Benchmark],
        metadata: BenchmarkCommandMetadata = .init(),
        isolation: isolated (any Actor)? = #isolation
    ) async {
        do {
            try await main(BenchmarkSuite(benchmarks: benchmarks), metadata: metadata, isolation: isolation)
        } catch {
            CommandOutput.standardError("error: \(error)")
            exit(1)
        }
    }

    static func debugWarning(isDebugBuild: Bool) -> String? {
        isDebugBuild ? "warning: Criterion was compiled with DEBUG enabled; benchmark timings may be affected." : nil
    }

    /// The supported command options and their usage, generated for the default
    /// `timing-benchmarks` name at 80 columns.
    public static let usage = BenchmarkArguments.helpMessage(columns: 80)
}
