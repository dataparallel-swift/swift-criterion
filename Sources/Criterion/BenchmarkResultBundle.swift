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

/// Timing and memory evidence saved together in one result bundle.
public struct BenchmarkResultBundle: Equatable, Sendable {
    package static let documentKind = "criterion-bundle"

    private let payload: Payload

    /// The standalone timing document, including its own provenance.
    public var timing: BenchmarkDocument {
        payload.timing
    }

    /// The memory document, which may contain a validated incomplete collection.
    public var memory: MemoryDocument {
        payload.memory
    }

    /// Reads and validates a timing and memory bundle from a file URL.
    ///
    /// - Throws: A file-reading error, `DecodingError` for malformed JSON or envelope fields,
    ///   or ``BenchmarkDocumentError`` for an unsupported bundle or invalid embedded evidence.
    public static func read(from url: URL) throws -> Self {
        try decode(Data(contentsOf: url))
    }

    /// Checks the bundle kind and schema version and validates both embedded documents.
    ///
    /// - Throws: `DecodingError` for malformed JSON or envelope fields, or
    ///   ``BenchmarkDocumentError`` for an unsupported bundle or invalid embedded evidence.
    public static func decode(_ data: Data) throws -> Self {
        try Self(payload: JSONDecoder().decode(Payload.self, from: data))
    }

    package init(timing: BenchmarkDocument, memory: MemoryDocument) {
        payload = Payload(timing: timing, memory: memory)
    }

    private init(payload: Payload) {
        self.payload = payload
    }

    package func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }

    private struct Payload: Codable, Equatable, Sendable {
        let kind = BenchmarkResultBundle.documentKind
        let schemaVersion = 1
        let timing: BenchmarkDocument
        let memory: MemoryDocument

        init(timing: BenchmarkDocument, memory: MemoryDocument) {
            self.timing = timing
            self.memory = memory
        }

        private enum CodingKeys: CodingKey { case kind, schemaVersion, timing, memory }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let detectedKind = try container.decodeIfPresent(String.self, forKey: .kind)
            try requireDocument(detectedKind == kind, "expected a result bundle")
            let version = try container.decode(Int.self, forKey: .schemaVersion)
            try requireDocument(version == schemaVersion, "unsupported result bundle schema version: \(version)")
            let standaloneTiming: BenchmarkDocument?
            do {
                let header = try container.decode(BenchmarkResultFile.Header.self, forKey: .timing)
                standaloneTiming = if header.kind == nil {
                    try container.decode(BenchmarkDocument.self, forKey: .timing)
                } else {
                    nil
                }
            } catch {
                throw BenchmarkDocumentError.invalid("invalid timing document in result bundle: \(error)")
            }
            guard let standaloneTiming else {
                throw BenchmarkDocumentError.invalid(
                    "invalid timing document in result bundle: expected a standalone timing document"
                )
            }
            timing = standaloneTiming
            do {
                memory = try container.decode(MemoryDocument.self, forKey: .memory)
            } catch {
                throw BenchmarkDocumentError.invalid("invalid memory document in result bundle: \(error)")
            }
        }
    }
}
