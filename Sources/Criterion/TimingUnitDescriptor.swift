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

/// The deterministic description of a collection unit that parent and worker compare.
package struct TimingUnitDescriptor: Codable, Equatable, Sendable {
    package struct Member: Codable, Equatable, Sendable {
        package let name: String
        package let description: String?
        package let comparisonKey: String?
        package let workload: BenchmarkWorkload?
        package let execution: BenchmarkExecution?
        package let unsupportedReason: String?

        package func matches(_ record: BenchmarkRecord) -> Bool {
            name == record.name && description == record.description
                && comparisonKey == record.comparisonKey && workload == record.workload
                && execution == record.result?.execution && unsupportedReason == record.unsupportedReason
        }
    }

    package struct Comparison: Codable, Equatable, Sendable {
        package let description: String?
        package let ordering: BenchmarkComparisonOrdering
    }

    package let name: String
    package let members: [Member]
    package let comparison: Comparison?

    package init(_ unit: BenchmarkCollectionUnit) {
        name = unit.name
        members = unit.definitions.map {
            Member(
                name: $0.name,
                description: $0.description,
                comparisonKey: $0.comparisonKey,
                workload: $0.workload,
                execution: $0.execution,
                unsupportedReason: $0.unsupportedReason
            )
        }
        if case let .comparison(comparison) = unit {
            self.comparison = .init(
                description: comparison.description, ordering: .shuffledRoundsV1(seed: comparison.orderSeed)
            )
        } else {
            comparison = nil
        }
    }

    package var hasUnsupportedMember: Bool {
        members.contains { $0.unsupportedReason != nil }
    }
}
