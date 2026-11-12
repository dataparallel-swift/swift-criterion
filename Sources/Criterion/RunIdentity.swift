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

/// Identity for one collection invocation in a logical process instance. Every
/// result from a suite shares this value; independent direct calls get new runs.
public struct BenchmarkRunIdentity: Sendable, Codable, Hashable {
    public let runID: UUID
    public let processID: UUID
    /// Wall-clock provenance in Unix seconds, independent of monotonic timing.
    public let startedAtUnixSeconds: Double

    private enum CodingKeys: CodingKey {
        case runID
        case processID
        case startedAtUnixSeconds
    }

    public init() {
        self.runID = UUID()
        self.processID = processToken
        self.startedAtUnixSeconds = Date().timeIntervalSince1970
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        runID = try values.decode(UUID.self, forKey: .runID)
        processID = try values.decode(UUID.self, forKey: .processID)
        startedAtUnixSeconds = try values.decode(Double.self, forKey: .startedAtUnixSeconds)
        guard startedAtUnixSeconds.isFinite else {
            throw BenchmarkDocumentError.invalid("nonfinite run timestamp")
        }
    }
}

private let processToken = UUID()

/// Invalid, incompatible or unsupported persisted evidence.
public enum BenchmarkDocumentError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
    case invalid(String)
    case incompatibleComparison(String)
}

func requireDocument(_ condition: Bool, _ message: String) throws {
    guard condition else { throw BenchmarkDocumentError.invalid(message) }
}

func requireText(_ text: String, _ field: String) throws {
    try requireDocument(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "empty \(field)")
}
