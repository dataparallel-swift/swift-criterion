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
import CriterionMemory
import Dispatch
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

/// Sequential fresh-process memory collection using the current executable as
/// its worker. Definitions must be deterministic across launches. Each process
/// constructs definitions, but only the selected worker constructs fixture input.
public enum BenchmarkCommand {
    /// Runs explicit arguments. The executable must handle internal worker mode
    /// by invoking this module's `main` with the same suite factory and metadata.
    /// Help/list never launch workers. Filters select literal substrings (OR).
    ///
    /// Configuration/selection/preflight errors throw before workers. Worker
    /// failure stops scheduling and returns an incomplete document. Cancellation
    /// terminates the worker and follows the same recovery contract. Optional
    /// callbacks execute in the parent, outside all worker measurements.
    public static func run(
        _ suite: BenchmarkSuite,
        arguments: [String],
        executableURL: URL,
        metadata: BenchmarkCommandMetadata = .init(),
        output: ((String) -> Void)? = nil,
        errorOutput: ((String) -> Void)? = nil,
        isolation _: isolated (any Actor)? = #isolation
    ) async throws -> BenchmarkCommandResult {
        let options = try Arguments(arguments)
        if options.help {
            return .init(text: usage, document: nil, outputURL: nil, overwrite: false)
        }

        let manifest = MemoryBenchmarkDescriptor.manifest(suite)
        let selected = manifest.filter(options.matches)
        guard !selected.isEmpty else { throw BenchmarkCommandError("no benchmark cases selected") }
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

        if let url = options.output {
            try MemoryDocument.preflightWrite(to: url, overwrite: options.overwrite)
        }
        if BenchmarkRunner.isDebugBuild {
            errorOutput?(
                "warning: Criterion was compiled with DEBUG enabled; memory behavior may differ from release builds."
            )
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
        for descriptor in selected {
            errorOutput?("Running \(descriptor.name) [occurrence \(descriptor.occurrence)]…")
            do {
                let request = WorkerRequest(
                    protocolVersion: 1,
                    manifest: manifest,
                    occurrence: descriptor.occurrence,
                    configuration: options.configuration,
                    resultURL: directory.appendingPathComponent("\(descriptor.occurrence).result.json"),
                    commandLine: commandLine
                )
                let record = try await launch(
                    executable: executableURL,
                    request: request,
                    requestURL: directory.appendingPathComponent("\(descriptor.occurrence).request.json"),
                    timeout: options.timeout
                )
                if let result = record.result {
                    guard result.identity.processID != provenance.identity.processID,
                          !records.contains(where: { $0.result?.identity.processID == result.identity.processID })
                    else {
                        throw BenchmarkCommandError("worker did not provide a fresh process identity")
                    }
                }
                records.append(record)
                output?(render(record))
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
            configuration: options.configuration,
            selected: selected,
            records: records,
            failure: failure,
            provenance: provenance
        )
        return .init(
            text: records.map(render).joined(separator: "\n"),
            document: document,
            outputURL: options.output,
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
    /// streams completed rows and publishes/recover results. Worker or publication
    /// failure exits nonzero. Internal worker flags are not a public protocol.
    public static func main(
        _ suite: BenchmarkSuite,
        metadata: BenchmarkCommandMetadata = .init(),
        isolation: isolated (any Actor)? = #isolation
    ) async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == workerFlag {
                guard arguments.count == 2 else { throw BenchmarkCommandError("invalid internal worker invocation") }
                signal(SIGINT, SIG_DFL)
                signal(SIGTERM, SIG_DFL)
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
                    executableURL: executableURL(CommandLine.arguments[0]),
                    metadata: metadata,
                    output: writeOutput,
                    errorOutput: writeError,
                    isolation: isolation
                )
            }

            // Translate terminal/process interruption into ordinary task cancellation
            // so the running child is reaped and completed evidence is recovered.
            let oldInterrupt = signal(SIGINT, SIG_IGN)
            let oldTerminate = signal(SIGTERM, SIG_IGN)
            let interrupts = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let terminations = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            interrupts.setEventHandler { command.cancel() }
            terminations.setEventHandler { command.cancel() }
            interrupts.resume()
            terminations.resume()
            defer {
                interrupts.cancel()
                terminations.cancel()
                signal(SIGINT, oldInterrupt)
                signal(SIGTERM, oldTerminate)
            }

            let result = try await command.value
            if result.document == nil {
                writeOutput(result.text)
            }
            let published = publish(result)
            if !result.succeeded || !published {
                exit(1)
            }
        } catch {
            writeError("error: \(error)")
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
            writeError("error: \(error)")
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
            + "process peak RSS \(result.processPeakResidentBytes) bytes"
        switch result.heap {
        case let .available(heap):
            text += "\n  tracked heap: baseline \(heap.baselineBytes), "
                + "peak additional \(heap.peakAdditionalBytes), "
                + "exit delta \(heap.exitDeltaBytes) bytes"
        case let .unavailable(reason): text += "\n  tracked heap: unavailable (\(reason))"
        }
        return text
    }

    static func writeOutput(_ text: String) {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
    }

    static func writeError(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    static func publish(_ result: BenchmarkCommandResult) -> Bool {
        do {
            if let destination = try result.publish() {
                writeOutput("JSON: \(destination.path)")
                return true
            }
            if result.succeeded {
                return true
            }
        } catch {
            writeError("error: \(error)")
        }

        guard let document = result.document else { return false }
        let recovery = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-memory-recovery-\(UUID().uuidString).json"
        )
        do {
            try document.write(to: recovery)
            writeError("Memory JSON recovered to: \(recovery.path)")
        } catch {
            writeError("error: recovery file could not be saved: \(error)")
            do {
                try writeError(
                    "----- BEGIN CRITERION MEMORY JSON -----\n"
                        + "\(String(decoding: document.json(), as: UTF8.self))\n"
                        + "----- END CRITERION MEMORY JSON -----"
                )
            } catch {
                writeError("error: memory JSON could not be encoded: \(error)")
            }
        }
        return false
    }

    /// Supported public arguments. One fresh worker executes each selected occurrence.
    public static let usage = """
    Usage: memory-benchmarks [options]
      -h, --help          Show help
      --list              List selected occurrences without setup
      --filter TEXT       Select literal name substrings (repeat for OR)
      --occurrence N      Select a one-based suite occurrence, independent of filters
      --operations N      Complete operations per worker (default 1)
      --warmup N          Operations before collection (default 1; 0 disables)
      --timeout SECONDS   Terminate a worker that runs longer (default: no limit)
      -f, --force         Atomically replace complete JSON (requires --output)
      -o, --output PATH   Publish memory JSON; preflight, new destination by default

    Workers run sequentially, each in a fresh process. Failure, including a worker
    exceeding --timeout, stops scheduling, exits nonzero and preserves completed
    evidence as an incomplete document.
    Allocation totals include output destruction and all observed process threads.
    Process peak RSS includes startup/setup/warmup/instrumentation; it is not an
    operation-only peak. Tracked usable heap is unavailable on macOS.
    """
}
