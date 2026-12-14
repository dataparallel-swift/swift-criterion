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
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Runs one allocation worker and one RSS worker per selected occurrence.
enum MemoryCommand {
    /// Memory evidence, including an explicitly incomplete document after a worker failure.
    struct Result: Sendable {
        let document: MemoryDocument
        /// Preflighted publication destination, not written by run.
        let outputURL: URL?
        /// Whether publication permits atomic replacement of an existing regular file.
        let overwrite: Bool

        /// False if a worker failed; completed earlier measurements remain recoverable.
        var succeeded: Bool {
            document.status == .complete
        }

        /// Publishes JSON using the selected replacement policy. Failure retains evidence.
        func publish() throws -> URL? {
            guard let outputURL else { return nil }
            try document.write(to: outputURL, overwrite: overwrite && succeeded)
            return outputURL
        }
    }

    static let interposerName = "libCriterionMemoryInterposer.so"

    struct Plan {
        let manifest: [MemoryBenchmarkDescriptor]
        let selected: [MemoryBenchmarkDescriptor]
        let executable: WorkerProcess.Executable
        let workspace: Workspace?

        func cleanUp() {
            if let workspace {
                try? FileManager.default.removeItem(at: workspace.directory)
            }
        }
    }

    struct Workspace {
        let directory: URL
        let allocator: WorkerProcess.Executable?
    }

    static func selection(
        _ manifest: [MemoryBenchmarkDescriptor],
        options: BenchmarkArguments
    ) throws -> [MemoryBenchmarkDescriptor] {
        let matches = manifest.filter {
            options.matches($0.name) && (options.occurrence == nil || options.occurrence == $0.occurrence)
        }
        guard !matches.isEmpty else { throw EmptySelection() }
        guard options.mode == .both else { return matches }
        let groups = Set(matches.compactMap(\.comparisonIndex))
        return manifest.filter { options.matches($0.name) || $0.comparisonIndex.map(groups.contains) == true }
    }

    static func list(_ suite: BenchmarkSuite, options: BenchmarkArguments) throws -> String {
        try selection(MemoryBenchmarkDescriptor.manifest(suite), options: options).map { descriptor in
            "\(descriptor.name) [occurrence \(descriptor.occurrence)] "
                + "[\(descriptor.unsupportedReason.map { "unsupported: \($0)" } ?? descriptor.execution!.rawValue)]"
        }.joined(separator: "\n")
    }

    static func prepare(
        _ suite: BenchmarkSuite,
        options: BenchmarkArguments,
        executable: WorkerProcess.Executable
    ) throws -> Plan {
        let manifest = MemoryBenchmarkDescriptor.manifest(suite)
        let selected = try selection(manifest, options: options)
        let workspace = selected.contains(where: { $0.execution != nil })
            ? try prepareWorkspace(for: executable, mode: options.mode)
            : nil
        return Plan(manifest: manifest, selected: selected, executable: executable, workspace: workspace)
    }

    private static func prepareWorkspace(
        for executable: WorkerProcess.Executable,
        mode: BenchmarkArguments.Mode
    ) throws -> Workspace {
        let temporaryDirectory = FileManager.default.temporaryDirectory
        #if os(Linux)
            let timingHint = mode == .both ? " Or rerun with --only-timing to skip memory." : ""
            #if CRITERION_EMBEDDED_ALLOCATOR
                let payload = EmbeddedAllocator.base64
            #else
                let payload: String? = nil
            #endif
            guard let payload else {
                throw BenchmarkCommandError(
                    "no embedded allocator for this build. Build natively on ARM64 or x86-64 glibc Linux."
                        + timingHint
                )
            }
            guard let library = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else {
                throw BenchmarkCommandError("could not decode the embedded allocator")
            }

            var failures: [String] = []
            var candidates = [temporaryDirectory]
            // The Linux loader separates preload paths on spaces and colons and expands dollar tokens.
            if !isPreloadPath(temporaryDirectory) {
                failures.append("\(temporaryDirectory.path): contains a space, colon, or dollar sign")
                candidates = [URL(fileURLWithPath: "/tmp", isDirectory: true)]
            }
            let executableDirectory = executable.url.resolvingSymlinksInPath().deletingLastPathComponent()
            if executableDirectory.path != candidates[0].path {
                candidates.append(executableDirectory)
            }
            for candidate in candidates {
                guard isPreloadPath(candidate) else {
                    failures.append("\(candidate.path): contains a space, colon, or dollar sign")
                    continue
                }
                do {
                    return try stageAllocator(library, in: candidate)
                } catch let error as BenchmarkCommandError {
                    failures.append("\(candidate.path): \(error)")
                } catch {
                    failures.append("\(candidate.path): \(error.localizedDescription)")
                }
            }
            throw BenchmarkCommandError(
                "could not stage the embedded allocator (\(failures.joined(separator: "; "))). "
                    + "Set TMPDIR to a writable directory on a filesystem that permits executable mappings. "
                    + "Temporary paths containing a space, colon, or dollar sign fall back to /tmp."
                    + timingHint
            )
        #else
            return try Workspace(directory: createRunDirectory(in: temporaryDirectory), allocator: nil)
        #endif
    }

    private static func createRunDirectory(in parent: URL) throws -> URL {
        let directory = parent.appendingPathComponent("criterion-memory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    #if os(Linux)
        private static func isPreloadPath(_ directory: URL) -> Bool {
            !directory.path.contains(where: { " :$".contains($0) })
        }

        private static func stageAllocator(_ library: Data, in parent: URL) throws -> Workspace {
            let directory = try createRunDirectory(in: parent)
            do {
                let location = directory.appendingPathComponent(interposerName)
                try library.write(to: location, options: .withoutOverwriting)
                let file = try FileHandle(forReadingFrom: location)
                defer { try? file.close() }
                // Probe the staged file without loading allocator symbols into the parent.
                let mapping = mmap(nil, 1, PROT_READ | PROT_EXEC, MAP_PRIVATE, file.fileDescriptor, 0)
                guard mapping != MAP_FAILED else {
                    let reason = String(cString: strerror(errno))
                    throw BenchmarkCommandError("cannot map allocator as executable: \(reason)")
                }
                munmap(mapping, 1)
                let allocator = try WorkerProcess.Executable(url: location, label: "allocator library")
                return Workspace(directory: directory, allocator: allocator)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
    #endif

    static func collect(
        _ plan: Plan,
        options: BenchmarkArguments,
        commandLine: [String],
        metadata: BenchmarkCommandMetadata,
        output: ((String) -> Void)?,
        errorOutput: ((String) -> Void)?,
        isolation _: isolated (any Actor)?
    ) async throws -> Result {
        let provenance = try metadata.provenance(.init(), commandLine: commandLine)
        let outputURL = options.output.map { URL(fileURLWithPath: $0) }
        if let outputURL {
            try MemoryDocument.preflightWrite(to: outputURL, overwrite: options.overwrite)
        }
        if BenchmarkRunner.isDebugBuild {
            errorOutput?(
                "warning: Criterion was compiled with DEBUG enabled; memory behavior may differ from release builds."
            )
        }

        let executable = plan.executable
        let manifest = plan.manifest
        let selected = plan.selected
        try executable.validate()
        var records: [MemoryBenchmarkRecord] = []
        var failure: MemoryRunFailure?
        var processes: Set<UUID> = [provenance.identity.processID]
        var runs: Set<UUID> = [provenance.identity.runID]
        for descriptor in selected {
            do {
                let record: MemoryBenchmarkRecord
                if let execution = descriptor.execution {
                    guard let workspace = plan.workspace else {
                        throw BenchmarkCommandError("memory worker workspace was not prepared")
                    }
                    errorOutput?("Running \(descriptor.name) [occurrence \(descriptor.occurrence)]…")
                    let allocation = try await launch(
                        MemoryCollector.Allocation.self,
                        executable: executable,
                        flag: workerFlag,
                        pass: "allocation",
                        allocator: workspace.allocator,
                        descriptor: descriptor,
                        manifest: manifest,
                        configuration: options.memoryConfiguration,
                        directory: workspace.directory,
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
                        directory: workspace.directory,
                        commandLine: commandLine,
                        timeout: options.timeout
                    )
                    try workspace.allocator?.validate()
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
                            residentSource: rss.evidence.memory.source,
                            window: rss.evidence.memory.window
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
            document: document,
            outputURL: outputURL,
            overwrite: options.overwrite
        )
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
        switch resident.window {
        case let .available(window):
            text += "\n  RSS window: baseline \(window.baselineBytes) bytes; "
                + "peak increase \(window.peakAdditionalBytes) bytes"
        case let .unavailable(reason):
            text += "\n  RSS window: unavailable (\(reason))"
        case nil:
            break
        }
        switch result.heap {
        case let .available(heap):
            text += "\n  tracked heap: baseline \(heap.baselineBytes), "
                + "peak additional \(heap.peakAdditionalBytes), "
                + "exit delta \(heap.exitDeltaBytes) bytes"
        case let .unavailable(reason): text += "\n  tracked heap: unavailable (\(reason))"
        }
        return text
    }

    static func publish(_ result: Result) -> Bool {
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

        try ResultRecovery.write(result.document.json(), label: "Memory JSON", adjacentTo: result.outputURL)
        return false
    }
}
