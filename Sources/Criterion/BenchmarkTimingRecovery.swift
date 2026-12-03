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

/// A one-based location in the original suite and the selected pass sequence.
package struct TimingUnitVisit: Codable, Equatable, Sendable {
    package let unit: Int
    package let pass: Int
}

/// Draw one shuffled pass at a time, keeping worker order independent of batch
/// order. Reading a recovery file only needs to replay its completed prefix.
package struct TimingWorkerSchedule {
    private let selection: [Int]
    private let repetitions: Int
    private var random: BenchmarkRandom
    private var pass = 0
    private var remaining: ArraySlice<Int> = []

    package init(selection: [Int], repetitions: Int, scheduleSeed: UInt64) {
        self.selection = selection
        self.repetitions = repetitions
        random = BenchmarkRandom(seed: scheduleSeed ^ 0xD4EA_82C7_F59B_3E01)
    }

    package mutating func next() -> TimingUnitVisit? {
        if remaining.isEmpty {
            guard pass < repetitions, !selection.isEmpty else { return nil }
            pass += 1
            var units = selection
            if repetitions > 1 {
                random.shuffle(&units)
            }
            remaining = units[...]
        }
        return .init(unit: remaining.removeFirst(), pass: pass)
    }
}

/// An incomplete collection and its validated prefix. A distinct envelope prevents
/// ordinary timing readers from treating the evidence as a successful run.
package struct BenchmarkTimingRecovery: Codable, Sendable {
    package static let documentKind = "criterion-timing-recovery"

    package struct Selection: Codable, Sendable {
        package let unit: Int
        package let descriptor: TimingUnitDescriptor

        package init(unit: Int, descriptor: TimingUnitDescriptor) {
            self.unit = unit
            self.descriptor = descriptor
        }
    }

    package struct Completion: Codable, Sendable {
        package let visit: TimingUnitVisit
        package let members: [UUID]

        package init(visit: TimingUnitVisit, members: [UUID]) {
            self.visit = visit
            self.members = members
        }
    }

    package struct Failure: Codable, Sendable {
        package let visit: TimingUnitVisit
        package let message: String

        package init(visit: TimingUnitVisit, message: String) {
            self.visit = visit
            self.message = message
        }
    }

    package struct Interruption: Codable, Sendable {
        /// The next visit without a complete result, if the schedule had any left.
        package let nextVisit: TimingUnitVisit?

        package init(nextVisit: TimingUnitVisit?) {
            self.nextVisit = nextVisit
        }
    }

    private let kind = BenchmarkTimingRecovery.documentKind
    private let schemaVersion = 1
    package let selected: [Selection]
    package let workerRepetitions: Int
    package let configuration: BenchmarkConfiguration
    package let comparisonOrderingOverride: BenchmarkComparisonOrdering?
    package let completed: [Completion]
    package let failure: Failure?
    package let interruption: Interruption?
    package let evidence: BenchmarkDocument

    package init(
        selected: [Selection],
        workerRepetitions: Int,
        configuration: BenchmarkConfiguration,
        comparisonOrderingOverride: BenchmarkComparisonOrdering?,
        completed: [Completion],
        failure: Failure? = nil,
        interruption: Interruption? = nil,
        evidence: BenchmarkDocument
    ) throws {
        self.selected = selected
        self.workerRepetitions = workerRepetitions
        self.configuration = configuration
        self.comparisonOrderingOverride = comparisonOrderingOverride
        self.completed = completed
        self.failure = failure
        self.interruption = interruption
        self.evidence = evidence
        try validate()
    }

    private enum CodingKeys: CodingKey {
        case kind, schemaVersion, selected, workerRepetitions, configuration
        case comparisonOrderingOverride, completed, failure, interruption, evidence
    }

    package init(from decoder: any Decoder) throws {
        let p = try decoder.container(keyedBy: CodingKeys.self)
        try requireDocument(
            p.decode(String.self, forKey: .kind) == Self.documentKind
                && p.decode(Int.self, forKey: .schemaVersion) == 1,
            "unsupported timing recovery kind or schema"
        )
        try self.init(
            selected: p.decode([Selection].self, forKey: .selected),
            workerRepetitions: p.decode(Int.self, forKey: .workerRepetitions),
            configuration: p.decode(BenchmarkConfiguration.self, forKey: .configuration),
            comparisonOrderingOverride: p.decodeIfPresent(BenchmarkComparisonOrdering.self, forKey: .comparisonOrderingOverride),
            completed: p.decode([Completion].self, forKey: .completed),
            failure: p.decodeIfPresent(Failure.self, forKey: .failure),
            interruption: p.decodeIfPresent(Interruption.self, forKey: .interruption),
            evidence: p.decode(BenchmarkDocument.self, forKey: .evidence)
        )
    }

    package var passByOccurrence: [UUID: Int] {
        guard workerRepetitions > 1 else { return [:] }
        return Dictionary(uniqueKeysWithValues: completed.flatMap { entry in
            entry.members.map { ($0, entry.visit.pass) }
        })
    }

    private func validate() throws {
        let safeCounts = 1 ... 9_007_199_254_740_991
        try requireDocument(
            !selected.isEmpty && safeCounts.contains(workerRepetitions) && !completed.isEmpty
                && evidence.processPolicy == .freshWorkers && evidence.repeatedUnits == nil,
            "invalid timing recovery selection or evidence"
        )
        try requireDocument(
            completed.flatMap(\.members) == evidence.benchmarks.map(\.id),
            "completed timing units must cover every recovered occurrence in launch order"
        )
        var lastUnit = 0
        for entry in selected {
            let unit = entry.descriptor
            try requireDocument(safeCounts.contains(entry.unit) && entry.unit > lastUnit, "invalid selected timing unit number")
            try requireText(unit.name, "selected timing unit name")
            try requireDocument(
                unit.comparison == nil ? unit.members.count == 1 : unit.members.count > 1,
                "invalid selected timing unit membership"
            )
            for member in unit.members {
                try requireText(member.name, "selected timing member name")
                if let issue = comparisonMetadataIssue(key: member.comparisonKey, workload: member.workload) {
                    throw BenchmarkDocumentError.invalid(issue)
                }
                try requireDocument(
                    (member.execution == nil) != (member.unsupportedReason == nil),
                    "selected timing member requires an execution mode or unsupported reason"
                )
                if let reason = member.unsupportedReason {
                    try requireText(reason, "unsupported reason")
                }
            }
            lastUnit = entry.unit
        }

        let descriptors = Dictionary(uniqueKeysWithValues: selected.map { ($0.unit, $0.descriptor) })
        let comparisons = Dictionary(uniqueKeysWithValues: evidence.comparisons.map { ($0.baselineID, $0) })
        var schedule = TimingWorkerSchedule(
            selection: selected.map(\.unit), repetitions: workerRepetitions, scheduleSeed: configuration.scheduleSeed
        )
        var occurrences = evidence.benchmarks[...]
        var timeline = evidence.executionOrder[...]
        var comparisonCount = 0
        for entry in completed {
            try requireDocument(schedule.next() == entry.visit, "completed timing units are out of schedule order")
            let descriptor = descriptors[entry.visit.unit]!
            let records = occurrences.prefix(entry.members.count)
            try requireDocument(
                !entry.members.isEmpty && records.count == descriptor.members.count
                    && zip(descriptor.members, records).allSatisfy { expected, record in
                        expected.matches(record) && (record.result.map { $0.configuration == configuration } ?? true)
                    },
                "recovered timing records disagree with their planned unit"
            )
            occurrences = occurrences.dropFirst(records.count)

            let ids = Set(entry.members)
            let batchCount = records.reduce(0) { $0 + ($1.result?.samples.count ?? 0) }
            try requireDocument(
                timeline.count >= batchCount && timeline.prefix(batchCount).allSatisfy { ids.contains($0.benchmarkID) },
                "recovered batches are out of collection unit order"
            )
            timeline = timeline.dropFirst(batchCount)
            let comparison = comparisons[entry.members[0]]
            if let expected = descriptor.comparison {
                try requireDocument(
                    comparison?.name == descriptor.name && comparison?.description == expected.description
                        && comparison?.ordering == (comparisonOrderingOverride ?? expected.ordering)
                        && comparison?.contenderIDs == Array(entry.members.dropFirst()),
                    "recovered comparison disagrees with its planned unit"
                )
                comparisonCount += 1
            } else {
                try requireDocument(comparison == nil, "independent timing unit contains a comparison")
            }
        }
        try requireDocument(comparisonCount == comparisons.count, "comparison outside its recovered timing unit")
        try requireDocument((failure == nil) != (interruption == nil), "timing recovery requires one stop reason")
        let next = schedule.next()
        if let failure {
            try requireDocument(next == failure.visit, "timing failure is not the next scheduled unit")
            try requireText(failure.message, "timing failure message")
        } else if let interruption {
            try requireDocument(next == interruption.nextVisit, "timing interruption disagrees with the remaining schedule")
        }
    }
}
