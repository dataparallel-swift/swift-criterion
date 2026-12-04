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
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "criterion-diagnostics-\(UUID().uuidString)", isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            defer { try? FileManager.default.removeItem(at: directory) }

            var documents: [BenchmarkDiagnosticDocument] = []
            var workers = BenchmarkDiagnosticDocument.WorkerValidation(parent: provenance.identity)
            for profile in options.diagnostics.map(\.evidence) {
                let (records, failure) = try await collect(
                    executable,
                    manifest: manifest,
                    selected: selected,
                    profile: profile,
                    options: options,
                    commandLine: commandLine,
                    directory: directory,
                    workers: &workers
                )
                let stopMessage = failure.map {
                    let descriptor = $0.descriptor
                    return "diagnostics (\(profile.rawValue)): \(descriptor.name) "
                        + "[occurrence \(descriptor.occurrence)]: \($0.message)"
                }
                do {
                    try documents.append(BenchmarkDiagnosticDocument(
                        provenance: provenance,
                        configuration: options.memoryConfiguration,
                        profile: profile,
                        records: records,
                        failure: failure
                    ))
                } catch {
                    let assemblyError = "could not assemble \(profile.rawValue) diagnostic evidence: \(error)"
                    let description = stopMessage.map { "\($0); \(assemblyError)" } ?? assemblyError
                    throw CollectionFailed(documents: documents, description: description)
                }
                if let stopMessage {
                    throw CollectionFailed(documents: documents, description: stopMessage)
                }
            }
            return documents
        }
        let documents = try await WorkerProcess.waitForCommand(collection) { error in
            guard let failure = error as? CollectionFailed else { return }
            // Publish while the parent still handles repeated interruption signals.
            guard failure.documents.last?.failure != nil else {
                recoverProfiles(failure.documents)
                return
            }
            do {
                try publish(failure.documents, to: destination, overwrite: options.overwrite)
            } catch {
                CommandOutput.standardError("error: \(error)")
            }
        }
        try publish(documents, to: destination, overwrite: options.overwrite)
    }

    private struct CollectionFailed: Error, CustomStringConvertible {
        let documents: [BenchmarkDiagnosticDocument]
        let description: String
    }

    private static func publish(
        _ documents: [BenchmarkDiagnosticDocument],
        to destination: URL?,
        overwrite: Bool
    ) throws {
        guard let first = documents.first else { throw BenchmarkCommandError("no diagnostic profiles selected") }
        for document in documents {
            if documents.count > 1 {
                CommandOutput.standardOutput("Diagnostics (\(document.profile.rawValue))")
            }
            for record in document.records {
                CommandOutput.standardOutput(render(record))
            }
        }
        let data: Data
        let incomplete = documents.last?.failure != nil
        do {
            let bundle = documents.count > 1 ? try BenchmarkDiagnosticBundle(profiles: documents) : nil
            guard destination != nil || incomplete else { return }
            data = try bundle?.json() ?? first.json()
        } catch {
            recoverProfiles(documents)
            throw error
        }
        guard let destination else {
            recover(data)
            return
        }
        do {
            try BenchmarkFilePublication.write(data, to: destination, overwrite: overwrite)
            CommandOutput.standardOutput("\(incomplete ? "Incomplete JSON" : "JSON"): \(destination.path)")
        } catch {
            recover(data)
            throw BenchmarkPublicationError(destination: destination, underlying: error)
        }
    }

    private static func collect(
        _ executable: WorkerProcess.Executable,
        manifest: [MemoryBenchmarkDescriptor],
        selected: [MemoryBenchmarkDescriptor],
        profile: BenchmarkDiagnosticProfile,
        options: BenchmarkArguments,
        commandLine: [String],
        directory: URL,
        workers: inout BenchmarkDiagnosticDocument.WorkerValidation
    ) async throws -> (records: [BenchmarkDiagnosticRecord], failure: BenchmarkDiagnosticDocument.Failure?) {
        var records: [BenchmarkDiagnosticRecord] = []
        var failure: BenchmarkDiagnosticDocument.Failure?
        for descriptor in selected {
            do {
                try Task.checkCancellation()
                guard descriptor.execution != nil else {
                    records.append(.init(descriptor: descriptor, workerProvenance: nil, observation: nil))
                    continue
                }
                let response = try await MemoryCommand.launch(
                    BenchmarkDiagnosticObservation.self,
                    executable: executable,
                    flag: workerFlag,
                    pass: profile.rawValue,
                    diagnosticProfile: profile,
                    descriptor: descriptor,
                    manifest: manifest,
                    configuration: options.memoryConfiguration,
                    directory: directory,
                    commandLine: commandLine,
                    timeout: options.timeout
                )
                let record = BenchmarkDiagnosticRecord(
                    descriptor: descriptor,
                    workerProvenance: response.provenance,
                    observation: response.evidence
                )
                try workers.accept(record, profile: profile)
                records.append(record)
            } catch let error as WorkerProcess.ExecutableChanged {
                throw BenchmarkCommandError("\(descriptor.name) [occurrence \(descriptor.occurrence)]: \(error)")
            } catch {
                let message = if error is CancellationError {
                    "interrupted"
                } else {
                    String(describing: error)
                }
                failure = .init(
                    descriptor: descriptor,
                    message: message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "worker failed without a description (\(type(of: error)))" : message
                )
                break
            }
        }
        try executable.validate()
        return (records, failure)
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
            guard let profile = request.diagnosticProfile else {
                throw BenchmarkCommandError("missing worker diagnostic profile")
            }
            let (descriptor, benchmark) = try request.select(in: makeSuite())
            let identity = BenchmarkRunIdentity()
            let pid = Int(ProcessInfo.processInfo.processIdentifier)
            let observation = try await benchmark.withFixedOperationsAsync(
                request.configuration, isolation: isolation
            ) { batch in
                var before = criterion_resource_counters()
                var after = criterion_resource_counters()
                let events = profile.hardwareEvents
                let wantsHardware = events != nil
                defer { if wantsHardware { criterion_hardware_cancel() } }
                let prepared = wantsHardware && profile.rawValue.withCString { criterion_hardware_prepare($0) != 0 }
                let beforeStatus = criterion_process_resources(&before)
                let enabled = prepared && criterion_hardware_begin() != 0
                let clock = ContinuousClock()
                let start = clock.now
                try await batch()
                let elapsed = start.duration(to: clock.now).components
                let stopped = enabled && criterion_hardware_stop() != 0
                let afterStatus = criterion_process_resources(&after)
                let hardware = events.map { hardwareEvidence(stopped: stopped, events: $0) }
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
                    hardware: hardware,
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

    private static func hardwareEvidence(
        stopped: Bool,
        events: (BenchmarkHardwareEvent, BenchmarkHardwareEvent)
    ) -> BenchmarkHardwareEvidence {
        var counters = criterion_hardware_counters()
        guard stopped, criterion_hardware_read(&counters) != 0 else {
            return .init(counters: nil, unavailableReason: String(cString: criterion_hardware_error()))
        }
        return .init(
            counters: .init(
                pmu: String(cString: criterion_hardware_pmu()),
                cpuAffinity: String(cString: criterion_hardware_affinity()),
                readings: [events.0: reading(counters.first), events.1: reading(counters.second)]
            ),
            unavailableReason: nil
        )
    }

    private static func reading(_ value: criterion_hardware_reading) -> BenchmarkHardwareReading {
        .init(
            value: value.value,
            enabledNanoseconds: value.enabled_nanoseconds,
            runningNanoseconds: value.running_nanoseconds
        )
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
        var text = "\(label): \(observation.elapsedNanoseconds.value) ns batch"
        if let counters = observation.resources {
            text += "; CPU \(counters.userMicroseconds.value) µs user, \(counters.systemMicroseconds.value) µs system; "
                + "\(counters.minorFaults.value) minor faults; \(counters.contextSwitches.value) context switches"
        } else {
            text += "; resource counters unavailable (\(observation.unavailableReason!))"
        }
        if let hardware = observation.hardware {
            if let counts = hardware.counters {
                let events = counts.events.map { event, reading in "\(reading.value.value) \(event.label)" }
                text += "\n  \(counts.pmu) [CPUs \(counts.cpuAffinity)]: " + events.joined(separator: "; ")
                if counts.partiallyScheduled { text += " (raw counts, running time below enabled)" }
            } else {
                text += "\n  hardware counters unavailable (\(hardware.unavailableReason!))"
            }
        }
        return text
    }

    private static func recoverProfiles(_ documents: [BenchmarkDiagnosticDocument]) {
        for document in documents {
            do {
                try recover(document.json())
            } catch {
                CommandOutput.standardError(
                    "error: could not encode \(document.profile.rawValue) diagnostic evidence: \(error)"
                )
            }
        }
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
