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

import CCriterionSupport
import Criterion
import Foundation

enum DiagnosticCommand {
    static let workerFlag = "--criterion-diagnostic-worker"

    static func run(
        _ suite: BenchmarkSuite,
        options: BenchmarkArguments,
        commandLine: [String],
        metadata: BenchmarkCommandMetadata,
        isolation _: isolated (any Actor)?
    ) async throws {
        let manifest = MemoryBenchmarkDescriptor.manifest(suite)
        let selected = try MemoryCommand.selection(manifest, options: options)
        if BenchmarkRunner.isDebugBuild {
            CommandOutput.standardError(
                "warning: Criterion was compiled with DEBUG enabled; diagnostics may differ from release builds."
            )
        }
        let provenance = try metadata.provenance(.init(), commandLine: commandLine)
        let destination = options.output.map { URL(fileURLWithPath: $0) }
        if let destination {
            try BenchmarkFilePublication.preflight(to: destination, overwrite: options.overwrite)
        }
        let executable = try WorkerProcess.Executable(url: WorkerProcess.currentExecutable())
        let collection = Task {
            try await collect(
                executable,
                manifest: manifest,
                selected: selected,
                options: options,
                commandLine: commandLine
            )
        }
        let records = try await WorkerProcess.waitForCommand(collection)
        let document = try BenchmarkDiagnosticDocument(
            provenance: provenance,
            configuration: options.memoryConfiguration,
            records: records
        )
        for record in records {
            CommandOutput.standardOutput(render(record))
        }
        if let destination {
            let data = try document.json()
            do {
                try BenchmarkFilePublication.write(data, to: destination, overwrite: options.overwrite)
                CommandOutput.standardOutput("JSON: \(destination.path)")
            } catch {
                recover(data)
                throw BenchmarkPublicationError(destination: destination, underlying: error)
            }
        }
    }

    private static func collect(
        _ executable: WorkerProcess.Executable,
        manifest: [MemoryBenchmarkDescriptor],
        selected: [MemoryBenchmarkDescriptor],
        options: BenchmarkArguments,
        commandLine: [String]
    ) async throws -> [BenchmarkDiagnosticRecord] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-diagnostics-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        var records: [BenchmarkDiagnosticRecord] = []
        for descriptor in selected {
            try Task.checkCancellation()
            guard descriptor.execution != nil else {
                records.append(.init(descriptor: descriptor, workerProvenance: nil, observation: nil))
                continue
            }
            do {
                let response = try await MemoryCommand.launch(
                    BenchmarkDiagnosticObservation.self,
                    executable: executable,
                    flag: workerFlag,
                    pass: "diagnostics",
                    descriptor: descriptor,
                    manifest: manifest,
                    configuration: options.memoryConfiguration,
                    directory: directory,
                    commandLine: commandLine,
                    timeout: options.timeout
                )
                records.append(.init(
                    descriptor: descriptor,
                    workerProvenance: response.provenance,
                    observation: response.evidence
                ))
            } catch WorkerProcess.Error.interrupted {
                throw CancellationError()
            } catch {
                throw BenchmarkCommandError("\(descriptor.name) [occurrence \(descriptor.occurrence)]: \(error)")
            }
        }
        try executable.validate()
        return records
    }

    static func worker(
        _ makeSuite: () throws -> BenchmarkSuite,
        arguments: [String],
        metadata: BenchmarkCommandMetadata,
        isolation: isolated (any Actor)?
    ) async throws {
        try memoryRequire(arguments.count == 2, "invalid internal diagnostic worker invocation")
        WorkerProcess.resetSignals()
        let path = URL(fileURLWithPath: arguments[1])
        let request = try JSONDecoder().decode(MemoryWorkerRequest.self, from: Data(contentsOf: path))
        do {
            let (descriptor, benchmark) = try request.select(in: makeSuite())
            let identity = BenchmarkRunIdentity()
            let pid = Int(ProcessInfo.processInfo.processIdentifier)
            let observation = try await benchmark.withFixedOperationsAsync(request.configuration, isolation: isolation) { batch in
                var before = criterion_resource_counters()
                var after = criterion_resource_counters()
                let beforeStatus = criterion_process_resources(&before)
                let clock = ContinuousClock()
                let start = clock.now
                try await batch()
                let elapsed = start.duration(to: clock.now).components
                let afterStatus = criterion_process_resources(&after)
                let nanoseconds = UInt64(elapsed.seconds) * 1_000_000_000 + UInt64(elapsed.attoseconds / 1_000_000_000)
                let counters = beforeStatus == 0 && afterStatus == 0 ? delta(before, after) : nil
                let error = beforeStatus != 0 ? beforeStatus : afterStatus
                let reason = if counters != nil {
                    nil as String?
                } else if error == -1 {
                    "process resource counters are outside the supported range"
                } else if error != 0 {
                    "getrusage failed (errno \(error))"
                } else {
                    "process resource counters moved backwards"
                }
                return BenchmarkDiagnosticObservation(
                    processIdentifier: pid,
                    elapsedNanoseconds: nanoseconds,
                    resources: counters,
                    unavailableReason: reason
                )
            }
            try request.respond(
                observation,
                for: descriptor,
                provenance: metadata.provenance(identity, commandLine: request.commandLine)
            )
        } catch {
            WorkerProcess.recordFailure(error, resultURL: request.resultURL)
            throw error
        }
    }

    private static func delta(
        _ before: criterion_resource_counters,
        _ after: criterion_resource_counters
    ) -> BenchmarkResourceCounters? {
        guard after.user_microseconds >= before.user_microseconds,
              after.system_microseconds >= before.system_microseconds,
              after.minor_faults >= before.minor_faults,
              after.context_switches >= before.context_switches
        else { return nil }
        return BenchmarkResourceCounters(
            userMicroseconds: after.user_microseconds - before.user_microseconds,
            systemMicroseconds: after.system_microseconds - before.system_microseconds,
            minorFaults: after.minor_faults - before.minor_faults,
            contextSwitches: after.context_switches - before.context_switches
        )
    }

    private static func render(_ record: BenchmarkDiagnosticRecord) -> String {
        let label = "\(record.descriptor.name) [occurrence \(record.descriptor.occurrence)]"
        guard let observation = record.observation else {
            return "\(label): unsupported (\(record.descriptor.unsupportedReason!))"
        }
        guard let counters = observation.resources else {
            return "\(label): resource counters unavailable (\(observation.unavailableReason!))"
        }
        let elapsed = observation.elapsedNanoseconds.value
        return "\(label): \(elapsed) ns batch; CPU \(counters.userMicroseconds.value) µs user, "
            + "\(counters.systemMicroseconds.value) µs system; \(counters.minorFaults.value) minor faults; "
            + "\(counters.contextSwitches.value) context switches"
    }

    private static func recover(_ data: Data) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-diagnostics-recovery-\(UUID().uuidString).json"
        )
        do {
            try BenchmarkFilePublication.write(data, to: url)
            CommandOutput.standardError("Diagnostics JSON recovered to: \(url.path)")
        } catch {
            CommandOutput.standardError("error: recovery file could not be saved: \(error)")
            CommandOutput.standardError(
                "----- BEGIN CRITERION DIAGNOSTICS JSON -----\n"
                    + String(decoding: data, as: UTF8.self)
                    + "\n----- END CRITERION DIAGNOSTICS JSON -----"
            )
        }
    }
}
