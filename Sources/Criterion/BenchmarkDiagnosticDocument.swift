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
    case cache
    case branches

    package var hardwareEvents: (BenchmarkHardwareEvent, BenchmarkHardwareEvent)? {
        switch self {
        case .resources: nil
        case .hardware: (.cycles, .instructions)
        case .cache: (.l1DataAccesses, .l1DataRefills)
        case .branches: (.retiredBranches, .retiredBranchMispredictions)
        }
    }
}

package enum BenchmarkHardwareEvent: String, CaseIterable, CodingKey, Sendable {
    case cycles
    case instructions
    case l1DataAccesses = "l1d_cache"
    case l1DataRefills = "l1d_cache_refill"
    case retiredBranches = "br_retired"
    case retiredBranchMispredictions = "br_mis_pred_retired"

    package var label: String {
        switch self {
        case .cycles: "cycles"
        case .instructions: "retired instructions"
        case .l1DataAccesses: "L1 data cache accesses"
        case .l1DataRefills: "L1 data cache refills"
        case .retiredBranches: "retired branches"
        case .retiredBranchMispredictions: "retired branch mispredictions"
        }
    }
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

    fileprivate var partiallyScheduled: Bool {
        runningNanoseconds != enabledNanoseconds
    }
}

package struct BenchmarkHardwareCounters: Codable, Sendable {
    package static let eventSource = "linux.perf_event_open.user-space-group-v1"

    package let source: String
    package let pmu: String
    package let cpuAffinity: String
    private let readings: [BenchmarkHardwareEvent: BenchmarkHardwareReading]

    package init(pmu: String, cpuAffinity: String, readings: [BenchmarkHardwareEvent: BenchmarkHardwareReading]) {
        source = Self.eventSource
        self.pmu = pmu
        self.cpuAffinity = cpuAffinity
        self.readings = readings
    }

    private enum CodingKeys: CodingKey { case source, pmu, cpuAffinity }

    package init(from decoder: any Decoder) throws {
        let metadata = try decoder.container(keyedBy: CodingKeys.self)
        source = try metadata.decode(String.self, forKey: .source)
        pmu = try metadata.decode(String.self, forKey: .pmu)
        cpuAffinity = try metadata.decode(String.self, forKey: .cpuAffinity)
        let events = try decoder.container(keyedBy: BenchmarkHardwareEvent.self)
        readings = try Dictionary(uniqueKeysWithValues: events.allKeys.map { event in
            try (event, events.decode(BenchmarkHardwareReading.self, forKey: event))
        })
    }

    package func encode(to encoder: any Encoder) throws {
        var metadata = encoder.container(keyedBy: CodingKeys.self)
        try metadata.encode(source, forKey: .source)
        try metadata.encode(pmu, forKey: .pmu)
        try metadata.encode(cpuAffinity, forKey: .cpuAffinity)
        var events = encoder.container(keyedBy: BenchmarkHardwareEvent.self)
        for (event, reading) in readings {
            try events.encode(reading, forKey: event)
        }
    }

    package var events: [(BenchmarkHardwareEvent, BenchmarkHardwareReading)] {
        BenchmarkHardwareEvent.allCases.compactMap { event in
            readings[event].map { (event, $0) }
        }
    }

    package var partiallyScheduled: Bool {
        readings.values.contains(where: \.partiallyScheduled)
    }

    fileprivate func validate(profile: BenchmarkDiagnosticProfile) throws {
        try requireDocument(source == Self.eventSource, "unknown hardware event source")
        try requireText(pmu, "hardware PMU")
        try requireText(cpuAffinity, "hardware CPU affinity")
        guard let (first, second) = profile.hardwareEvents,
              readings.count == 2,
              let firstReading = readings[first],
              let secondReading = readings[second]
        else { throw BenchmarkDocumentError.invalid("hardware counters do not match the requested profile") }
        try firstReading.validate()
        try secondReading.validate()
    }
}

package struct BenchmarkHardwareEvidence: Codable, Sendable {
    package let counters: BenchmarkHardwareCounters?
    package let unavailableReason: String?

    package init(counters: BenchmarkHardwareCounters?, unavailableReason: String?) {
        self.counters = counters
        self.unavailableReason = unavailableReason
    }

    fileprivate func validate(profile: BenchmarkDiagnosticProfile) throws {
        try requireDocument(
            (counters == nil) != (unavailableReason == nil),
            "hardware evidence must have counters or an unavailability reason"
        )
        if let unavailableReason { try requireText(unavailableReason, "hardware unavailability reason") }
        try counters?.validate(profile: profile)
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
    package let failure: Failure?

    package struct Failure: Codable, Sendable {
        package let descriptor: MemoryBenchmarkDescriptor
        package let message: String

        package init(descriptor: MemoryBenchmarkDescriptor, message: String) {
            self.descriptor = descriptor
            self.message = message
        }
    }

    /// Tracks accepted worker identities across one diagnostic collection.
    package struct WorkerValidation {
        private var processes: Set<UUID>
        private var runs: Set<UUID>

        package init(parent: BenchmarkRunIdentity) {
            processes = [parent.processID]
            runs = [parent.runID]
        }

        fileprivate mutating func insert(_ identity: BenchmarkRunIdentity) -> Bool {
            guard !processes.contains(identity.processID), !runs.contains(identity.runID) else { return false }
            processes.insert(identity.processID)
            runs.insert(identity.runID)
            return true
        }

        package mutating func accept(_ record: BenchmarkDiagnosticRecord, profile: BenchmarkDiagnosticProfile) throws {
            try record.descriptor.validate()
            if record.descriptor.execution == nil {
                try requireDocument(
                    record.observation == nil && record.workerProvenance == nil,
                    "unsupported diagnostic occurrence has worker evidence"
                )
                return
            }
            guard let observation = record.observation, let worker = record.workerProvenance else {
                throw BenchmarkDocumentError.invalid("missing diagnostic worker evidence")
            }
            try requireDocument(observation.processIdentifier > 0, "invalid diagnostic process identifier")
            try requireDocument(
                (observation.hardware != nil) == (profile.hardwareEvents != nil),
                "hardware diagnostic evidence does not match the requested profile"
            )
            try observation.hardware?.validate(profile: profile)
            if let reason = observation.unavailableReason {
                try requireText(reason, "diagnostic unavailability reason")
            }
            try requireDocument(
                (observation.resources == nil) != (observation.unavailableReason == nil),
                "diagnostic worker must have counters or an unavailability reason"
            )
            try requireDocument(insert(worker.identity), "repeated diagnostic worker identity")
        }
    }

    package init(
        provenance: BenchmarkProvenance,
        configuration: MemoryConfiguration,
        profile: BenchmarkDiagnosticProfile,
        records: [BenchmarkDiagnosticRecord],
        failure: Failure? = nil
    ) throws {
        kind = Self.documentKind
        schemaVersion = 1
        self.provenance = provenance
        self.configuration = configuration
        self.profile = profile
        self.records = records
        self.failure = failure
        source = Self.resourceSource
        try validate()
    }

    private enum CodingKeys: CodingKey {
        case kind, schemaVersion, provenance, configuration, records, source, profile, failure
    }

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
            records: values.decode([BenchmarkDiagnosticRecord].self, forKey: .records),
            failure: values.decodeIfPresent(Failure.self, forKey: .failure)
        )
    }

    private func validate() throws {
        try requireDocument(!records.isEmpty || failure != nil, "no diagnostic records")
        var lastOccurrence = 0
        var workers = WorkerValidation(parent: provenance.identity)
        for record in records {
            try requireDocument(record.descriptor.occurrence > lastOccurrence, "diagnostic occurrences are out of order")
            try workers.accept(record, profile: profile)
            lastOccurrence = record.descriptor.occurrence
        }
        if let failure {
            try failure.descriptor.validate()
            try requireText(failure.message, "diagnostic failure message")
            try requireDocument(
                failure.descriptor.occurrence > lastOccurrence, "diagnostic failure precedes completed records"
            )
        }
    }

    package func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

/// Diagnostic passes collected by one invocation, in the order requested.
package struct BenchmarkDiagnosticBundle: Codable, Sendable {
    package static let documentKind = "criterion-diagnostic-bundle"

    private let kind = Self.documentKind
    private let schemaVersion = 1
    package let profiles: [BenchmarkDiagnosticDocument]

    package init(profiles: [BenchmarkDiagnosticDocument]) throws {
        guard profiles.count > 1, let first = profiles.first else {
            throw BenchmarkDocumentError.invalid("diagnostic bundle requires at least two profiles")
        }
        let descriptors = first.records.map(\.descriptor)
        var profileKinds: Set<BenchmarkDiagnosticProfile> = []
        var workers = BenchmarkDiagnosticDocument.WorkerValidation(parent: first.provenance.identity)
        for (index, document) in profiles.enumerated() {
            try requireDocument(profileKinds.insert(document.profile).inserted, "duplicate diagnostic bundle profile")
            try requireDocument(
                document.provenance == first.provenance && document.configuration == first.configuration,
                "diagnostic bundle profiles do not share the same invocation and configuration"
            )
            let recorded = document.records.map(\.descriptor)
            if let failure = document.failure {
                try requireDocument(
                    index == profiles.count - 1,
                    "only the last diagnostic bundle profile can be incomplete"
                )
                try requireDocument(
                    recorded.count < descriptors.count && recorded.elementsEqual(descriptors.prefix(recorded.count)),
                    "incomplete diagnostic profile records must be a proper prefix of the selection"
                )
                try requireDocument(
                    failure.descriptor == descriptors[recorded.count],
                    "diagnostic failure does not identify the next selected occurrence"
                )
            } else {
                try requireDocument(
                    recorded == descriptors,
                    "diagnostic bundle profiles do not share the same selection"
                )
            }
            for identity in document.records.compactMap({ $0.workerProvenance?.identity }) {
                try requireDocument(
                    workers.insert(identity),
                    "reused worker identity across diagnostic profiles"
                )
            }
        }
        self.profiles = profiles
    }

    private enum CodingKeys: CodingKey { case kind, schemaVersion, profiles }

    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try requireDocument(values.decode(String.self, forKey: .kind) == Self.documentKind, "expected a diagnostic bundle")
        let schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == 1 else { throw BenchmarkDocumentError.unsupportedVersion(schemaVersion) }
        try self.init(profiles: values.decode([BenchmarkDiagnosticDocument].self, forKey: .profiles))
    }

    package func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
