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
import Foundation

/// Build evidence stamped by the consumer, independent of fixture setup.
///
/// Unstamped values remain explicitly unavailable. Environment values are opt-in.
public struct BenchmarkCommandMetadata: Sendable {
    /// The compiler identification or an explicit unavailable reason.
    public let toolchain: BenchmarkEvidence
    /// The build settings or an explicit unavailable reason.
    public let buildConfiguration: BenchmarkEvidence
    /// Source revisions supplied by the executable.
    public let sources: [BenchmarkSource]
    /// Environment settings intentionally recorded by the caller.
    public let environment: [String: String]

    /// Creates metadata to stamp into command result documents.
    ///
    /// The command records host OS, architecture and processor count separately.
    /// Unstamped build evidence remains explicitly unavailable. A missing `criterion`
    /// source entry is added with an unavailable revision.
    ///
    /// - Parameters:
    ///   - toolchain: Compiler identification or an explicit unavailable reason.
    ///   - buildConfiguration: Build settings or an explicit unavailable reason.
    ///   - sources: Source revisions to record; identifiers must be unique.
    ///   - environment: Only settings intentionally recorded by the caller.
    public init(
        toolchain: BenchmarkEvidence = .unavailable(reason: "not stamped by executable"),
        buildConfiguration: BenchmarkEvidence = .unavailable(reason: "not stamped by executable"),
        sources: [BenchmarkSource] = [],
        environment: [String: String] = [:]
    ) {
        self.toolchain = toolchain
        self.buildConfiguration = buildConfiguration
        self.sources = sources
        self.environment = environment
    }

    func provenance(
        _ identity: BenchmarkRunIdentity,
        commandLine: [String]
    ) throws -> BenchmarkProvenance {
        var sources = sources
        if !sources.contains(where: { $0.identifier == "criterion" }) {
            try sources.append(.init(identifier: "criterion", revision: .unavailable(reason: "not stamped by executable"), dirty: nil))
        }
        return try .init(
            identity: identity,
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: Self.architecture,
            logicalProcessorCount: ProcessInfo.processInfo.processorCount,
            toolchain: toolchain,
            buildConfiguration: buildConfiguration,
            sources: sources,
            commandLine: commandLine,
            environment: environment
        )
    }

    private static var architecture: String {
        #if arch(arm64)
            "arm64"
        #elseif arch(x86_64)
            "x86_64"
        #elseif arch(arm)
            "arm"
        #elseif arch(i386)
            "i386"
        #else
            "unknown (not stamped)"
        #endif
    }
}

/// Completed command output. List/help/smoke commands have no timing document.
public struct BenchmarkCommandResult: Sendable {
    /// The complete human-readable output, including all completed timing rows.
    public let text: String
    /// The timing document, or nil for help, listing and smoke commands.
    public let document: BenchmarkDocument?
    /// Requested destination, preflighted before collection but not yet written.
    public let outputURL: URL?

    init(text: String, document: BenchmarkDocument?, outputURL: URL? = nil) {
        self.text = text
        self.document = document
        self.outputURL = outputURL
    }

    /// Publishes a completed timing document at the requested destination.
    ///
    /// Failure leaves the complete result available for retry or recovery elsewhere.
    /// Existing destinations are never replaced.
    ///
    /// - Returns: The destination URL, or nil if no document output was requested.
    /// - Throws: A Criterion `BenchmarkPublicationError` retaining the destination
    ///   and original encoding or filesystem error.
    @discardableResult
    public func publish() throws -> URL? {
        guard let outputURL, let document else { return nil }
        try document.write(to: outputURL)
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
    /// Execution and callbacks inherit caller isolation. Both callbacks run outside
    /// timing and may affect later measurements. Omit them for silent execution;
    /// the returned text always contains the full report.
    ///
    /// - Parameters:
    ///   - suite: Independent benchmarks and explicit comparisons to select from.
    ///   - arguments: Options excluding the executable name (`argv[0]`).
    ///   - executableName: The name recorded in command provenance.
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
        executableName: String = "benchmarks",
        metadata: BenchmarkCommandMetadata = .init(),
        output: ((String) -> Void)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> BenchmarkCommandResult {
        let options = try BenchmarkArguments(arguments)
        if options.action == .help {
            return .init(text: usage, document: nil)
        }
        let selected = suite.definitions.filter { options.matches($0.name) }
        guard !selected.isEmpty else { throw BenchmarkCommandError("no benchmark cases selected") }
        // Validate metadata before expensive work, without running discovery commands.
        _ = try metadata.provenance(.init(), commandLine: [executableName] + arguments)
        if options.action == .list {
            return .init(text: selected.enumerated().map { index, entry in
                let label = selected.filter { $0.name == entry.name }.count > 1 ? "\(entry.name) [occurrence \(index + 1)]" : entry.name
                if let reason = entry.unsupportedReason {
                    return "\(label) [unsupported: \(reason)]"
                }
                return "\(label) [\(entry.execution!.rawValue)]"
            }.joined(separator: "\n"), document: nil)
        }
        if options.action == .smoke {
            if let warning = debugWarning(isDebugBuild: BenchmarkRunner.isDebugBuild) {
                errorOutput?(warning)
            }
            try await BenchmarkRunner.smokeAsync(suite, iterations: options.smokeIterations, isolation: isolation, matching: options.matches)
            let supported = selected.filter { $0.unsupportedReason == nil }.count
            return .init(text: "Smoke passed: \(supported) cases, \(selected.count - supported) unsupported; \(options.smokeIterations) operations per case.", document: nil)
        }
        let outputURL = options.output.map { URL(fileURLWithPath: $0) }
        if let outputURL {
            try BenchmarkDocument.preflightWrite(to: outputURL)
        }
        if let warning = debugWarning(isDebugBuild: BenchmarkRunner.isDebugBuild) {
            errorOutput?(warning)
        }
        let names = selected.map(\.name)
        var completed = 0
        let result = try await BenchmarkRunner.runAsync(
            suite,
            configuration: options.configuration,
            comparisonSeed: options.comparisonSeed,
            isolation: isolation,
            progress: { event in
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
                            estimates: estimates, label: { labels[$0]! }
                        )
                        output(text)
                    }
                    completed += benchmarks.count
                }
            },
            matching: options.matches
        )
        let document = try result.document(provenance: metadata.provenance(result.identity, commandLine: [executableName] + arguments))
        return .init(text: render(document), document: document, outputURL: outputURL)
    }

    /// Runs the executable interface using process arguments and terminal output.
    ///
    /// Streams completed results once to stdout and running status/warnings to stderr.
    /// Argument, execution and publication failures exit nonzero. Publication failure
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
            let result = try await run(
                suite,
                arguments: Array(CommandLine.arguments.dropFirst()),
                executableName: CommandLine.arguments[0],
                metadata: metadata,
                output: writeOutput,
                errorOutput: writeError,
                isolation: isolation
            )
            if result.document == nil {
                writeOutput(result.text)
            }
            if !publish(result, output: writeOutput, errorOutput: writeError) {
                exit(1)
            }
        } catch {
            writeError("error: \(error)")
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
    ///   - executableName: The name recorded in command provenance.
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
        executableName: String = "benchmarks",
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
        do { try await main(BenchmarkSuite(benchmarks: benchmarks), metadata: metadata, isolation: isolation) }
        catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }

    static func debugWarning(isDebugBuild: Bool) -> String? {
        isDebugBuild ? "warning: Criterion was compiled with DEBUG enabled; benchmark timings may be affected." : nil
    }

    static func writeOutput(_ text: String) {
        // Write immediately even when stdout is redirected to a file or pipe.
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    /// The supported command options and their usage.
    public static let usage = """
    Usage: benchmarks [options]
      --help, -h                Show help
      --list                    List selected names without setup
      --filter TEXT             Select literal name substrings (repeat for OR)
      --smoke                   Execute without timing or statistical analysis
      --smoke-iterations N      Operations per smoke case (default 1)
      --samples N               Statistical batches per case (default 40, minimum 5)
      --target-ms MS            Calibration threshold for largest batch (default 100)
      --warmup N                Unmeasured warmup operations (default 1)
      --resamples N             Bootstrap draws (default 2000)
      --bootstrap-attempts N    Maximum slope-bootstrap attempts
      --seed N                  Multiplier schedule seed (decimal or 0x hexadecimal UInt64)
      --bootstrap-seed N        Bootstrap seed (decimal or 0x hexadecimal UInt64)
      --round-seed N            Member-order seed (decimal or 0x hex UInt64)
      --max-iterations N        Hard operation count per batch
      --max-calibration-batches N  Calibration batch budget
      --output PATH             Publish JSON on success; preflight, never overwrite

    Calibration can overshoot the threshold or stop below it at a configured limit.
    Sample durations and total run time are not bounded by --target-ms.

    Completed results stream once to stdout; running status and DEBUG warnings use stderr.
    Comparison results arrive together after the group completes.

    Publication failure exits nonzero. Complete JSON is saved to a recovery file
    in the system temporary directory, or printed to stderr if recovery fails.
    """
}
