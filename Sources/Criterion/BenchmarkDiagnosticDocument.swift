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

import Foundation

package enum BenchmarkDiagnosticProfile: String, Codable, Sendable {
    case resources
    case hardware
}

package struct BenchmarkHardwareReading: Codable, Sendable {
    package let value: DecimalUInt64
    package let enabledNanoseconds: DecimalUInt64
    package let runningNanoseconds: DecimalUInt64

    package init(value: UInt64, enabledNanoseconds: UInt64, runningNanoseconds: UInt64) {
        self.value = DecimalUInt64(value)
        self.enabledNanoseconds = DecimalUInt64(enabledNanoseconds)
        self.runningNanoseconds = DecimalUInt64(runningNanoseconds)
    }

    fileprivate func validate() throws {
        try requireDocument(
            runningNanoseconds.value > 0 && runningNanoseconds.value <= enabledNanoseconds.value,
            "invalid hardware event scheduling time"
        )
    }

    fileprivate var multiplexed: Bool {
        runningNanoseconds != enabledNanoseconds
    }
}

package struct BenchmarkHardwareCounters: Codable, Sendable {
    package static let eventSource = "linux.perf_event_open.user-space-group-v1"

    package let source: String
    package let pmu: String
    package let cpuAffinity: String
    package let cycles: BenchmarkHardwareReading
    package let instructions: BenchmarkHardwareReading

    package init(
        pmu: String,
        cpuAffinity: String,
        cycles: BenchmarkHardwareReading,
        instructions: BenchmarkHardwareReading
    ) {
        source = Self.eventSource
        self.pmu = pmu
        self.cpuAffinity = cpuAffinity
        self.cycles = cycles
        self.instructions = instructions
    }

    package var multiplexed: Bool {
        cycles.multiplexed || instructions.multiplexed
    }

    fileprivate func validate() throws {
        try requireDocument(source == Self.eventSource, "unknown hardware event source")
        try requireText(pmu, "hardware PMU")
        try requireText(cpuAffinity, "hardware CPU affinity")
        try cycles.validate()
        try instructions.validate()
    }
}

package struct BenchmarkHardwareEvidence: Codable, Sendable {
    package let counters: BenchmarkHardwareCounters?
    package let unavailableReason: String?

    package init(counters: BenchmarkHardwareCounters?, unavailableReason: String?) {
        self.counters = counters
        self.unavailableReason = unavailableReason
    }

    fileprivate func validate() throws {
        try requireDocument(
            (counters == nil) != (unavailableReason == nil),
            "hardware evidence must have counters or an unavailability reason"
        )
        if let unavailableReason { try requireText(unavailableReason, "hardware unavailability reason") }
        try counters?.validate()
    }
}

package struct BenchmarkResourceCounters: Codable, Equatable, Sendable {
    package let userMicroseconds: DecimalUInt64
    package let systemMicroseconds: DecimalUInt64
    package let minorFaults: DecimalUInt64
    package let contextSwitches: DecimalUInt64

    package init(userMicroseconds: UInt64, systemMicroseconds: UInt64, minorFaults: UInt64, contextSwitches: UInt64) {
        self.userMicroseconds = DecimalUInt64(userMicroseconds)
        self.systemMicroseconds = DecimalUInt64(systemMicroseconds)
        self.minorFaults = DecimalUInt64(minorFaults)
        self.contextSwitches = DecimalUInt64(contextSwitches)
    }
}

package struct BenchmarkDiagnosticObservation: Codable, Sendable {
    package let processIdentifier: Int
    package let elapsedNanoseconds: DecimalUInt64
    package let resources: BenchmarkResourceCounters?
    package let hardware: BenchmarkHardwareEvidence?
    package let unavailableReason: String?

    package init(
        processIdentifier: Int,
        elapsedNanoseconds: UInt64,
        resources: BenchmarkResourceCounters?,
        hardware: BenchmarkHardwareEvidence?,
        unavailableReason: String?
    ) {
        self.processIdentifier = processIdentifier
        self.elapsedNanoseconds = DecimalUInt64(elapsedNanoseconds)
        self.resources = resources
        self.hardware = hardware
        self.unavailableReason = unavailableReason
    }
}

package struct BenchmarkDiagnosticRecord: Codable, Sendable {
    package let descriptor: MemoryBenchmarkDescriptor
    package let workerProvenance: BenchmarkProvenance?
    package let observation: BenchmarkDiagnosticObservation?

    package init(
        descriptor: MemoryBenchmarkDescriptor,
        workerProvenance: BenchmarkProvenance?,
        observation: BenchmarkDiagnosticObservation?
    ) {
        self.descriptor = descriptor
        self.workerProvenance = workerProvenance
        self.observation = observation
    }
}

package struct BenchmarkDiagnosticDocument: Codable, Sendable {
    package static let documentKind = "criterion-diagnostics"
    package static let resourceSource = "getrusage.RUSAGE_SELF-v1"
    private let kind: String
    private let schemaVersion: Int
    package let provenance: BenchmarkProvenance
    package let configuration: MemoryConfiguration
    package let records: [BenchmarkDiagnosticRecord]
    package let source: String
    package let profile: BenchmarkDiagnosticProfile

    package init(
        provenance: BenchmarkProvenance,
        configuration: MemoryConfiguration,
        profile: BenchmarkDiagnosticProfile,
        records: [BenchmarkDiagnosticRecord]
    ) throws {
        kind = Self.documentKind
        schemaVersion = 1
        self.provenance = provenance
        self.configuration = configuration
        self.profile = profile
        self.records = records
        source = Self.resourceSource
        try validate()
    }

    private enum CodingKeys: CodingKey { case kind, schemaVersion, provenance, configuration, records, source, profile }

    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try requireDocument(values.decode(String.self, forKey: .kind) == Self.documentKind, "expected diagnostics")
        let schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == 1 else { throw BenchmarkDocumentError.unsupportedVersion(schemaVersion) }
        try requireDocument(values.decode(String.self, forKey: .source) == Self.resourceSource, "unknown diagnostic source")
        try self.init(
            provenance: values.decode(BenchmarkProvenance.self, forKey: .provenance),
            configuration: values.decode(MemoryConfiguration.self, forKey: .configuration),
            profile: values.decodeIfPresent(BenchmarkDiagnosticProfile.self, forKey: .profile) ?? .resources,
            records: values.decode([BenchmarkDiagnosticRecord].self, forKey: .records)
        )
    }

    private func validate() throws {
        try requireDocument(!records.isEmpty, "no diagnostic records")
        var lastOccurrence = 0
        var processes: Set<UUID> = [provenance.identity.processID]
        var runs: Set<UUID> = [provenance.identity.runID]
        for record in records {
            try record.descriptor.validate()
            try requireDocument(record.descriptor.occurrence > lastOccurrence, "diagnostic occurrences are out of order")
            lastOccurrence = record.descriptor.occurrence
            if record.descriptor.execution == nil {
                try requireDocument(
                    record.observation == nil && record.workerProvenance == nil,
                    "unsupported diagnostic occurrence has worker evidence"
                )
                continue
            }
            guard let observation = record.observation,
                  let worker = record.workerProvenance
            else { throw BenchmarkDocumentError.invalid("missing diagnostic worker evidence") }
            try requireDocument(
                observation.processIdentifier > 0
                    && processes.insert(worker.identity.processID).inserted
                    && runs.insert(worker.identity.runID).inserted,
                "invalid or repeated diagnostic worker identity"
            )
            try requireDocument(
                (observation.hardware != nil) == (profile == .hardware),
                "hardware diagnostic evidence does not match the requested profile"
            )
            try observation.hardware?.validate()
            if let reason = observation.unavailableReason {
                try requireText(reason, "diagnostic unavailability reason")
            }
            try requireDocument(
                (observation.resources == nil) != (observation.unavailableReason == nil),
                "diagnostic worker must have counters or an unavailability reason"
            )
        }
    }

    package func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
