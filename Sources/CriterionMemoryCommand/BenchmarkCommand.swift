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
import CriterionAllocation
import CriterionCommandSupport
import Foundation
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Completed command output, including explicitly incomplete evidence after a
/// worker failure. Help/list have no document. Publication is separate execution.
package struct BenchmarkCommandResult: Sendable {
    /// Completed human-readable rows; help/list return their complete text.
    let text: String
    /// Complete or explicitly incomplete evidence, nil for help/list.
    let document: MemoryDocument?
    /// Preflighted publication destination, not written by run.
    let outputURL: URL?
    /// Whether publication permits atomic replacement of an existing regular file.
    let overwrite: Bool

    /// False if a worker failed; completed earlier measurements remain recoverable.
    var succeeded: Bool {
        document?.status != .incomplete
    }

    /// Publishes JSON using the selected replacement policy. Failure retains evidence.
    func publish() throws -> URL? {
        guard let document, let outputURL else { return nil }
        try document.write(to: outputURL, overwrite: overwrite)
        return outputURL
    }
}

/// Runs one allocation worker and one RSS worker per selected occurrence.
package enum MemoryCommand {
    static let interposerName = "libCriterionMemoryInterposer.so"

    package static func collect(
        _ suite: BenchmarkSuite,
        options: MemoryArguments,
        executableURL: URL,
        commandLine: [String],
        metadata: BenchmarkCommandMetadata,
        output: ((String) -> Void)?,
        errorOutput: ((String) -> Void)?,
        isolation _: isolated (any Actor)?
    ) async throws -> BenchmarkCommandResult {
        let manifest = MemoryBenchmarkDescriptor.manifest(suite)
        let selected = manifest.filter(options.matches)
        guard !selected.isEmpty else { throw EmptySelection(MemoryArguments.self) }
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
        var allocator: WorkerProcess.Executable?
        #if os(Linux)
            if selected.contains(where: { $0.execution != nil }) {
                let library = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
                    .appendingPathComponent(interposerName)
                let file = try? library.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
                guard file?.isRegularFile == true else {
                    throw BenchmarkCommandError(
                        "missing allocator library at \(library.path). "
                            + "Build it with swift build -c release --product CriterionMemoryInterposer"
                    )
                }
                allocator = try WorkerProcess.Executable(url: library, label: "allocator library")
            }
        #endif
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
                if let execution = descriptor.execution {
                    errorOutput?("Running \(descriptor.name) [occurrence \(descriptor.occurrence)]…")
                    let allocation = try await launch(
                        MemoryCollector.Allocation.self,
                        executable: executable,
                        flag: workerFlag,
                        pass: "allocation",
                        allocator: allocator,
                        descriptor: descriptor,
                        manifest: manifest,
                        configuration: options.memoryConfiguration,
                        directory: directory,
                        commandLine: commandLine,
                        timeout: options.timeout
                    )
                    let rss = try await launch(
                        ResidentWorkerEvidence.self,
                        executable: executable,
                        flag: MemoryWorkerRequest.residentFlag,
                        pass: "RSS",
                        descriptor: descriptor,
                        manifest: manifest,
                        configuration: options.memoryConfiguration,
                        directory: directory,
                        commandLine: commandLine,
                        timeout: options.timeout
                    )
                    try allocator?.validate()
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
                            configuration: options.memoryConfiguration
                        ),
                        provenance: allocation.provenance,
                        residentWorker: .init(
                            processIdentifier: rss.evidence.processIdentifier,
                            provenance: rss.provenance,
                            processPeakResidentBytes: rss.evidence.memory.bytes,
                            residentSource: rss.evidence.memory.source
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

    package static func finish(_ result: BenchmarkCommandResult) {
        if result.document == nil {
            CommandOutput.standardOutput(result.text)
        }
        let published = publish(result)
        if !result.succeeded || !published {
            exit(1)
        }
    }

    package static func fail(_ error: BenchmarkCommandError) -> Never {
        if let diagnostic = error.diagnostic {
            CommandOutput.standardError(diagnostic.text)
            exit(diagnostic.status)
        }
        CommandOutput.standardError("error: \(error)")
        exit(1)
    }

    static func render(_ record: MemoryBenchmarkRecord) -> String {
        let role = record.descriptor.role == .independent ? "" : " [\(record.descriptor.role.rawValue)]"
        let label = "\(record.descriptor.name) [occurrence \(record.descriptor.occurrence)]\(role)"
        guard let result = record.result, let resident = record.residentWorker else {
            return "\(label): unsupported (\(record.descriptor.unsupportedReason!))"
        }
        var text = "\(label): \(result.allocationEvents) allocation events; "
            + "\(result.requestedBytes) requested bytes; "
            + "\(result.configuration.operations) operations"
        text += "\n  \(result.eventsPerOperation) events/op; "
            + "\(result.requestedBytesPerOperation) requested bytes/op; "
            + "process peak RSS \(resident.processPeakResidentBytes) bytes (separate worker)"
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
}
