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

/// Identity for one collection invocation in a logical process instance.
/// Measurements in that invocation share this value. Each direct call or worker
/// collection gets a new run identity.
public struct BenchmarkRunIdentity: Sendable, Codable, Hashable {
    /// A unique identifier for this collection invocation.
    public let runID: UUID
    /// A token for this loaded library instance, shared across its runs.
    public let processID: UUID
    /// Wall-clock provenance in Unix seconds, independent of monotonic timing.
    public let startedAtUnixSeconds: Double

    private enum CodingKeys: CodingKey {
        case runID
        case processID
        case startedAtUnixSeconds
    }

    /// Creates a fresh run ID and timestamp using this library instance's process token.
    public init() {
        self.runID = UUID()
        self.processID = processToken
        self.startedAtUnixSeconds = Date().timeIntervalSince1970
    }

    /// Decodes the stored representation and checks its required fields.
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
public enum BenchmarkDocumentError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The document uses a schema version this reader does not support.
    case unsupportedVersion(Int)
    /// Persisted evidence is invalid, inconsistent or uses an unsupported method.
    case invalid(String)

    /// A readable description of the evidence validation failure.
    public var description: String {
        switch self {
        case let .unsupportedVersion(version): "unsupported benchmark document schema version: \(version)"
        case let .invalid(message): "invalid benchmark evidence: \(message)"
        }
    }
}

func requireDocument(_ condition: Bool, _ message: String) throws {
    guard condition else { throw BenchmarkDocumentError.invalid(message) }
}

func requireText(_ text: String, _ field: String) throws {
    try requireDocument(hasBenchmarkText(text), "empty \(field)")
}

/// Shared text rule for runtime labels and persisted text; the boundary chooses
/// the error category. Labels retain their original whitespace when nonblank.
@usableFromInline
func hasBenchmarkText(_ text: String) -> Bool {
    !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

@usableFromInline
func validateBenchmarkName(_ name: String, field: String = "benchmark name") throws {
    guard hasBenchmarkText(name) else { throw BenchmarkError.invalidName(field: field, value: name) }
}

func validateBenchmarkDefinition(_ benchmark: Benchmark) throws {
    try validateBenchmarkName(benchmark.name)
    if let issue = comparisonMetadataIssue(key: benchmark.comparisonKey, workload: benchmark.workload) {
        throw BenchmarkError.invalidDefinition("\(String(reflecting: benchmark.name)): \(issue)")
    }
    if let reason = benchmark.unsupportedReason, !hasBenchmarkText(reason) {
        throw BenchmarkError.invalidDefinition(
            "unsupported reason for \(String(reflecting: benchmark.name)) must not be blank; got \(String(reflecting: reason))"
        )
    }
}

/// Translate runtime policy failures only at the evidence boundary. JSON syntax,
/// missing keys and type mismatches keep their original DecodingError context.
func documentEvidence<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as BenchmarkError {
        throw BenchmarkDocumentError.invalid(error.description)
    }
}
