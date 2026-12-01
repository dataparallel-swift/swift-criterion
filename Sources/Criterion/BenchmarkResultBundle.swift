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

/// The schema-1 wrapper shared by collection and the saved evidence tools.
package struct BenchmarkResultBundle: Codable {
    package static let documentKind = "criterion-bundle"

    private let kind = BenchmarkResultBundle.documentKind
    private let schemaVersion = 1
    package let timing: BenchmarkDocument
    package let memory: MemoryDocument

    package init(timing: BenchmarkDocument, memory: MemoryDocument) {
        self.timing = timing
        self.memory = memory
    }

    private struct Header: Decodable { let kind: String? }

    private struct InvalidBundle: Error, CustomStringConvertible {
        let description: String
    }

    private enum CodingKeys: CodingKey { case kind, schemaVersion, timing, memory }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard try container.decode(String.self, forKey: .kind) == kind else {
            throw InvalidBundle(description: "expected a result bundle")
        }
        let version = try container.decode(Int.self, forKey: .schemaVersion)
        guard version == schemaVersion else {
            throw InvalidBundle(description: "unsupported result bundle schema version: \(version)")
        }
        do {
            guard try container.decode(Header.self, forKey: .timing).kind == nil else {
                throw InvalidBundle(description: "expected a standalone timing document")
            }
            timing = try container.decode(BenchmarkDocument.self, forKey: .timing)
        } catch {
            throw InvalidBundle(description: "invalid timing document in result bundle: \(error)")
        }
        do {
            memory = try container.decode(MemoryDocument.self, forKey: .memory)
        } catch {
            throw InvalidBundle(description: "invalid memory document in result bundle: \(error)")
        }
    }

    package func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}
