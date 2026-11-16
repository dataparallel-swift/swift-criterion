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
/// Unstamped values remain explicitly unavailable. Environment values are opt-in.
public struct BenchmarkCommandMetadata: Sendable {
    public let toolchain: BenchmarkEvidence
    public let buildConfiguration: BenchmarkEvidence
    public let sources: [BenchmarkSource]
    public let environment: [String: String]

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
    public let text: String
    public let document: BenchmarkDocument?
    /// Requested destination, preflighted before collection but not yet written.
    public let outputURL: URL?

    init(text: String, document: BenchmarkDocument?, outputURL: URL? = nil) {
        self.text = text
        self.document = document
        self.outputURL = outputURL
    }

    /// Publishes a completed timing document at the requested destination.
    /// Returns nil when no output was requested. Failure leaves this result
    /// available to the caller for retry or recovery at another path.
    /// Throws BenchmarkPublicationError; existing destinations are never replaced.
    @discardableResult
    public func publish() throws -> URL? {
        guard let outputURL, let document else { return nil }
        try document.write(to: outputURL)
        return outputURL
    }
}

/// Standalone command policy. The core library never reads arguments or exits.
public enum BenchmarkCommand {
    /// Parses explicit option arguments (excluding argv[0]). Repeated --filter
    /// values match literal substrings with OR semantics. Listing/filtering does
    /// not run setup. Full runs return text and a validated document; --output
    /// is preflighted before setup. Call the returned result's publish() to write
    /// it, or retain its document if publication fails. --smoke performs
    /// fixed-count execution, skips unsupported cases, and forbids output/budget
    /// options. Empty selections, invalid options and execution failures throw.
    /// Optional output receives completed result blocks; errorOutput receives
    /// running status and a warning when Criterion was compiled with DEBUG.
    /// Both callbacks inherit caller isolation and run outside timing. Omit them
    /// for silent execution. The returned text always contains the full report.
    /// Runs inherit caller isolation; no task or blocking bridge is introduced.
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

    /// Thin executable entry point. Streams completed result blocks once to stdout
    /// and running status/warnings to stderr. Reads argv and exits
    /// nonzero on any argument, execution or publication failure. Library/test
    /// callers that need error handling should use `run`, then publish separately.
    /// Publication failure saves complete JSON in the system temporary directory,
    /// or prints it to stderr if recovery fails. Recovery still exits nonzero.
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

    /// Array convenience; suite registration is optional.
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

    /// Thin executable convenience for ordinary benchmark arrays.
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
