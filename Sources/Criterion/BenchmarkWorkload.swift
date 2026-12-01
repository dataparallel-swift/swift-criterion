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

/// Caller-declared work performed by one complete benchmark operation.
///
/// Saved-run comparisons require matching counts and settings when a workload
/// is declared. Derive counts and settings from the same configuration as setup.
public struct BenchmarkWorkload: Codable, Equatable, Sendable {
    /// Elements processed by one operation, if declared.
    public let elementsPerOperation: Int?
    /// Logical bytes processed by one operation, if declared.
    ///
    /// The caller defines what logical bytes count. This is independent of
    /// allocated bytes and physical memory traffic.
    public let logicalBytesPerOperation: Int?
    /// Caller-defined compatibility settings saved as a JSON object.
    public let settings: [String: String]

    /// Describes the workload without preparing its input.
    ///
    /// Declared counts must be in `1...(2^53 - 1)`. The suite validates them
    /// before running setup. Changing a setting, including adding or removing
    /// it, makes saved workloads incompatible.
    public init(
        elementsPerOperation: Int? = nil,
        logicalBytesPerOperation: Int? = nil,
        settings: [String: String] = [:]
    ) {
        self.elementsPerOperation = elementsPerOperation
        self.logicalBytesPerOperation = logicalBytesPerOperation
        self.settings = settings
    }
}

func comparisonMetadataIssue(key: String?, workload: BenchmarkWorkload?) -> String? {
    if let key, !hasBenchmarkText(key) {
        return "comparison key must not be blank"
    }
    if let count = workload?.elementsPerOperation, !(1 ... maximumExactIterations).contains(count) {
        return "elements per operation must be in 1...(2^53 - 1)"
    }
    if let count = workload?.logicalBytesPerOperation, !(1 ... maximumExactIterations).contains(count) {
        return "logical bytes per operation must be in 1...(2^53 - 1)"
    }
    return nil
}
