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
import CriterionMemory
import Foundation
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Build evidence stamped by the executable, shared with the timing command.
public typealias BenchmarkCommandMetadata = CriterionCommandSupport.BenchmarkCommandMetadata

/// Completed command output, including explicitly incomplete evidence after a
/// worker failure. Help/list have no document. Publication is separate execution.
public struct BenchmarkCommandResult: Sendable {
    /// Completed human-readable rows; help/list return their complete text.
    public let text: String
    /// Complete or explicitly incomplete evidence, nil for help/list.
    public let document: MemoryDocument?
    /// Preflighted publication destination, not written by run.
    public let outputURL: URL?
    /// Whether publication permits atomic replacement of an existing regular file.
    public let overwrite: Bool

    /// False if a worker failed; completed earlier measurements remain recoverable.
    public var succeeded: Bool {
        document?.status != .incomplete
    }

    /// Publishes JSON using the selected replacement policy. Failure retains evidence.
    @discardableResult public func publish() throws -> URL? {
        guard let document, let outputURL else { return nil }
        try document.write(to: outputURL, overwrite: overwrite)
        return outputURL
    }
}

/// Sequential allocation and RSS collection in separate fresh workers. The
/// memory executable measures allocations and a matching timing executable
/// measures RSS. Each worker reconstructs the suite and sets up one fixture.
public enum BenchmarkCommand {
    /// Runs explicit arguments. The executable must handle internal worker mode
    /// by invoking this module's `main` with the same suite factory and metadata.
    /// RSS uses a sibling named `TimingBenchmarks`, or the executable passed as
    /// `--rss-executable`. It must supply the same suite through CriterionTimingCLI.
    /// Help/list never launch workers. Filters select literal substrings (OR).
    ///
    /// Configuration/selection/preflight errors throw before workers. Worker
    /// failure stops scheduling and returns an incomplete document. Cancellation
    /// terminates the worker and follows the same recovery contract. A detected
    /// executable change throws ``BenchmarkCommandError`` without returning a
    /// document. Optional callbacks execute in the parent, outside all worker
    /// measurements.
    public static func run(
        _ suite: BenchmarkSuite,
        arguments: [String],
        executableURL: URL,
        metadata: BenchmarkCommandMetadata = .init(),
        output: ((String) -> Void)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isolation _: isolated (any Actor)? = #isolation
    ) async throws -> BenchmarkCommandResult {
        let input: CommandInput<Arguments>
        do {
            input = try CommandInput(arguments, executablePath: executableURL.path)
        } catch {
            throw BenchmarkCommandError(error)
        }
        let options: Arguments
        switch input {
        case let .information(text): return .init(text: text, document: nil, outputURL: nil, overwrite: false)
        case let .options(parsed): options = parsed
        }

        let manifest = MemoryBenchmarkDescriptor.manifest(suite)
        let selected = manifest.filter(options.matches)
        guard !selected.isEmpty else {
            let diagnostic = EmbeddedCommandName.withExecutable(executableURL.path) {
                CommandArgumentDiagnostic(ValidationError("no benchmark cases selected"), for: Arguments.self)
            }
            throw BenchmarkCommandError(diagnostic)
        }
        let commandLine = [executableURL.path] + arguments
        let provenance = try metadata.provenance(.init(), commandLine: commandLine)
        if options.list {
            return .init(
                text: selected.map {
                    "\($0.name) [occurrence \($0.occurrence)] "
                        + "[\($0.unsupportedReason.map { "unsupported: \($0)" } ?? $0.execution!.rawValue)]"
                }.joined(separator: "\n"),
                document: nil,
                outputURL: nil,
                overwrite: false
            )
        }

        let outputURL = options.output.map { URL(fileURLWithPath: $0) }
        if let outputURL {
            try MemoryDocument.preflightWrite(to: outputURL, overwrite: options.overwrite)
        }
        if BenchmarkRunner.isDebugBuild {
            errorOutput?(
                "warning: Criterion was compiled with DEBUG enabled; memory behavior may differ from release builds."
            )
        }

        let executable = try WorkerProcess.Executable(url: executableURL)
        let residentExecutable: WorkerProcess.Executable?
        if selected.contains(where: { $0.execution != nil }) {
            let executableDirectory = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
            let url = options.rssExecutable.map { URL(fileURLWithPath: $0) }
                ?? executableDirectory.appendingPathComponent("TimingBenchmarks")
            let file = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            guard file?.isRegularFile == true, FileManager.default.isExecutableFile(atPath: url.path) else {
                throw BenchmarkCommandError("cannot run RSS executable at \(url.path); build it or use --rss-executable")
            }
            residentExecutable = try WorkerProcess.Executable(url: url)
        } else {
            residentExecutable = nil
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-memory-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        var records: [MemoryBenchmarkRecord] = []
        var failure: MemoryRunFailure?
        var processes: Set<UUID> = [provenance.identity.processID]
        var runs: Set<UUID> = [provenance.identity.runID]
        for descriptor in selected {
            do {
                let record: MemoryBenchmarkRecord
                if let execution = descriptor.execution, let residentExecutable {
                    errorOutput?("Running \(descriptor.name) [occurrence \(descriptor.occurrence)]…")
                    try residentExecutable.validate()
                    let allocation = try await launch(
                        MemoryBenchmarkRunner.Allocation.self,
                        executable: executable,
                        flag: workerFlag,
                        pass: "allocation",
                        descriptor: descriptor,
                        manifest: manifest,
                        configuration: options.memoryConfiguration,
                        directory: directory,
                        timeout: options.timeout
                    )
                    let rss = try await launch(
                        ResidentWorkerEvidence.self,
                        executable: residentExecutable,
                        flag: MemoryWorkerRequest.residentFlag,
                        pass: "RSS",
                        descriptor: descriptor,
                        manifest: manifest,
                        configuration: options.memoryConfiguration,
                        directory: directory,
                        timeout: options.timeout
                    )
                    try executable.validate()
                    for identity in [allocation.provenance.identity, rss.provenance.identity] {
                        guard processes.insert(identity.processID).inserted, runs.insert(identity.runID).inserted else {
                            throw BenchmarkCommandError("worker did not provide a fresh process identity and run")
                        }
                    }
                    record = try .init(
                        descriptor: descriptor,
                        result: allocation.evidence.result(
                            name: descriptor.name,
                            description: descriptor.description,
                            execution: execution,
                            configuration: options.memoryConfiguration,
                            resident: rss.evidence.memory
                        ),
                        provenance: allocation.provenance,
                        residentWorker: .init(
                            processIdentifier: rss.evidence.processIdentifier,
                            provenance: rss.provenance
                        )
                    )
                } else {
                    record = try .init(descriptor: descriptor, result: nil, provenance: nil, residentWorker: nil)
                }
                records.append(record)
                output?(render(record))
            } catch let error as WorkerProcess.ExecutableChanged {
                throw BenchmarkCommandError("\(descriptor.name) [occurrence \(descriptor.occurrence)]: \(error)")
            } catch {
                // Completed records must survive even an error with an empty description.
                let description = String(describing: error)
                let message = description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "worker failed without a description (\(type(of: error)))"
                    : description
                failure = .init(occurrence: descriptor.occurrence, message: message)
                errorOutput?("error: \(descriptor.name) [occurrence \(descriptor.occurrence)]: \(error)")
                break
            }
        }

        let document = try MemoryDocument(
            configuration: options.memoryConfiguration,
            selected: selected,
            records: records,
            failure: failure,
            provenance: provenance
        )
        return .init(
            text: records.map(render).joined(separator: "\n"),
            document: document,
            outputURL: outputURL,
            overwrite: options.overwrite
        )
    }

    /// Runs independent definitions through the suite overload.
    public static func run(
        _ benchmarks: [Benchmark],
        arguments: [String],
        executableURL: URL,
        metadata: BenchmarkCommandMetadata = .init(),
        output: ((String) -> Void)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> BenchmarkCommandResult {
        try await run(
            BenchmarkSuite(benchmarks: benchmarks),
            arguments: arguments,
            executableURL: executableURL,
            metadata: metadata,
            output: output,
            errorOutput: errorOutput,
            isolation: isolation
        )
    }

    /// Executable entry point. Automatically dispatches parent/worker modes,
    /// streams completed rows and publishes or recovers results. Usage errors exit
    /// 64. Worker and publication failures exit 1. Worker flags are private.
    public static func main(
        _ suite: BenchmarkSuite,
        metadata: BenchmarkCommandMetadata = .init(),
        isolation: isolated (any Actor)? = #isolation
    ) async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == workerFlag {
                guard arguments.count == 2 else { throw BenchmarkCommandError("invalid internal worker invocation") }
                WorkerProcess.resetSignals()
                try await worker(
                    suite,
                    requestURL: URL(fileURLWithPath: arguments[1]),
                    metadata: metadata,
                    isolation: isolation
                )
                exit(0)
            }

            let command = Task {
                try await run(
                    suite,
                    arguments: arguments,
                    executableURL: WorkerProcess.currentExecutable(),
                    metadata: metadata,
                    output: CommandOutput.standardOutput,
                    errorOutput: CommandOutput.standardError,
                    isolation: isolation
                )
            }

            let result = try await WorkerProcess.waitForCommand(command)
            if result.document == nil {
                CommandOutput.standardOutput(result.text)
            }
            let published = publish(result)
            if !result.succeeded || !published {
                exit(1)
            }
        } catch {
            if let diagnostic = (error as? BenchmarkCommandError)?.diagnostic {
                CommandOutput.standardError(diagnostic.text)
                exit(diagnostic.status)
            }
            CommandOutput.standardError("error: \(error)")
            exit(1)
        }
    }

    /// Executable entry point for independent definitions.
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

    static func render(_ record: MemoryBenchmarkRecord) -> String {
        let role = record.descriptor.role == .independent ? "" : " [\(record.descriptor.role.rawValue)]"
        let label = "\(record.descriptor.name) [occurrence \(record.descriptor.occurrence)]\(role)"
        guard let result = record.result else {
            return "\(label): unsupported (\(record.descriptor.unsupportedReason!))"
        }
        var text = "\(label): \(result.allocationEvents) allocation events; "
            + "\(result.requestedBytes) requested bytes; "
            + "\(result.configuration.operations) operations"
        text += "\n  \(result.eventsPerOperation) events/op; "
            + "\(result.requestedBytesPerOperation) requested bytes/op; "
            + "process peak RSS \(result.processPeakResidentBytes) bytes (separate worker)"
        switch result.heap {
        case let .available(heap):
            text += "\n  tracked heap: baseline \(heap.baselineBytes), "
                + "peak additional \(heap.peakAdditionalBytes), "
                + "exit delta \(heap.exitDeltaBytes) bytes"
        case let .unavailable(reason): text += "\n  tracked heap: unavailable (\(reason))"
        }
        return text
    }

    static func publish(_ result: BenchmarkCommandResult) -> Bool {
        do {
            if let destination = try result.publish() {
                CommandOutput.standardOutput("JSON: \(destination.path)")
                return true
            }
            if result.succeeded {
                return true
            }
        } catch {
            CommandOutput.standardError("error: \(error)")
        }

        guard let document = result.document else { return false }
        let recovery = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-memory-recovery-\(UUID().uuidString).json"
        )
        do {
            try document.write(to: recovery)
            CommandOutput.standardError("Memory JSON recovered to: \(recovery.path)")
        } catch {
            CommandOutput.standardError("error: recovery file could not be saved: \(error)")
            do {
                try CommandOutput.standardError(
                    "----- BEGIN CRITERION MEMORY JSON -----\n"
                        + "\(String(decoding: document.json(), as: UTF8.self))\n"
                        + "----- END CRITERION MEMORY JSON -----"
                )
            } catch {
                CommandOutput.standardError("error: memory JSON could not be encoded: \(error)")
            }
        }
        return false
    }

    /// Supported public arguments, generated for the default `memory-benchmarks`
    /// name at 80 columns. One fresh worker executes each selected occurrence.
    public static let usage = Arguments.helpMessage(columns: 80)
}
