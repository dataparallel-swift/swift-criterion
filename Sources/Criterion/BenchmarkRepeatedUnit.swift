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

/// Repeated collections of one independent case or declared comparison.
public struct BenchmarkRepeatedUnit: Codable, Sendable, Equatable {
    /// Occurrence IDs by collection pass. Within each pass, member IDs are in
    /// declaration order, starting with the baseline for a comparison.
    public let repetitions: [[UUID]]

    package init(repetitions: [[UUID]]) {
        self.repetitions = repetitions
    }
}

extension BenchmarkDocument {
    package var passByOccurrence: [UUID: Int] {
        guard let repeatedUnits else { return [:] }
        return Dictionary(uniqueKeysWithValues: repeatedUnits.flatMap { unit in
            unit.repetitions.enumerated().flatMap { index, members in members.map { ($0, index + 1) } }
        })
    }

    func validateRepetitions(_ units: [BenchmarkRepeatedUnit]) throws {
        try requireDocument(processPolicy == .freshWorkers, "repeated timing units require fresh workers")
        try requireDocument(
            workerRepetitions > 1 && units.allSatisfy { $0.repetitions.count == workerRepetitions },
            "repeated timing units must have the same number of passes"
        )
        try requireDocument(
            units.flatMap { $0.repetitions.flatMap { $0 } } == benchmarks.map(\.id),
            "repeated timing units must cover every occurrence in declaration and pass order"
        )

        let records = Dictionary(uniqueKeysWithValues: benchmarks.map { ($0.id, $0) })
        let comparisonsByBaseline = Dictionary(uniqueKeysWithValues: comparisons.map { ($0.baselineID, $0) })
        var comparisonIDs = Set<UUID>()
        var positions: [UUID: (pass: Int, firstMember: UUID)] = [:]
        for unit in units {
            let first = unit.repetitions[0]
            try requireDocument(!first.isEmpty, "empty repeated timing unit")
            let firstComparison = comparisonsByBaseline[first[0]]
            for (pass, members) in unit.repetitions.enumerated() {
                try requireDocument(members.count == first.count, "repeated timing unit member count changed")
                let comparison = comparisonsByBaseline[members[0]]
                if let comparison, let firstComparison {
                    try requireDocument(
                        comparison.contenderIDs.elementsEqual(members.dropFirst())
                            && comparison.name == firstComparison.name
                            && comparison.description == firstComparison.description
                            && comparison.ordering == firstComparison.ordering,
                        "repeated timing comparison changed"
                    )
                    comparisonIDs.insert(comparison.id)
                } else {
                    try requireDocument(
                        firstComparison == nil && comparison == nil && members.count == 1,
                        "repeated timing comparison membership changed"
                    )
                }
                for (id, original) in zip(members, first) {
                    let a = records[id]!
                    let b = records[original]!
                    try requireDocument(
                        a.name == b.name && a.description == b.description
                            && a.comparisonKey == b.comparisonKey && a.workload == b.workload
                            && a.result?.execution == b.result?.execution
                            && a.result?.configuration == b.result?.configuration
                            && a.unsupportedReason == b.unsupportedReason,
                        "repeated timing member metadata changed"
                    )
                    positions[id] = (pass, members[0])
                }
            }
        }
        try requireDocument(comparisonIDs.count == comparisons.count, "comparison outside its repeated timing unit")

        var pass = 0
        var active: UUID?
        var visited = Set<UUID>()
        for batch in executionOrder {
            let position = positions[batch.benchmarkID]!
            try requireDocument(position.pass >= pass, "timing passes out of order")
            pass = position.pass
            if active != position.firstMember {
                active = position.firstMember
                try requireDocument(visited.insert(position.firstMember).inserted, "noncontiguous repeated timing unit")
            }
        }
    }
}
