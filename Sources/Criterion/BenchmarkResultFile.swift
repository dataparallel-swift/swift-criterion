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

/// Validated timing and memory evidence from a standalone document or a bundle.
public enum BenchmarkResultFile: Equatable, Sendable {
    /// Standalone timing evidence.
    case timing(BenchmarkDocument)
    /// Standalone memory evidence, which may be incomplete.
    case memory(MemoryDocument)
    /// Complete timing evidence bundled with complete or incomplete memory evidence.
    case bundle(BenchmarkResultBundle)

    /// Reads the file and validates the evidence according to its document kind.
    ///
    /// - Throws: A file-reading error, or one of the errors from ``decode(_:)``.
    public static func read(from url: URL) throws -> Self {
        try decode(Data(contentsOf: url))
    }

    /// Detects the document kind and validates its JSON.
    ///
    /// An untagged document is read as a standalone timing result. To inspect
    /// process diagnostics or recovered timing results, use `criterion report`.
    ///
    /// - Throws: `DecodingError` for malformed JSON or fields,
    ///   ``BenchmarkDocumentError`` for unsupported kinds or invalid timing,
    ///   bundle or provenance evidence, or ``MemoryBenchmarkError`` for invalid
    ///   standalone memory evidence.
    public static func decode(_ data: Data) throws -> Self {
        try decode(data, header: JSONDecoder().decode(Header.self, from: data))
    }

    package struct Header: Decodable {
        package let kind: String?
    }

    package static func decode(_ data: Data, header: Header) throws -> Self {
        switch header.kind {
        case nil:
            try .timing(BenchmarkDocument.decode(data))
        case MemoryDocument.documentKind:
            try .memory(MemoryDocument.decode(data))
        case BenchmarkResultBundle.documentKind:
            try .bundle(BenchmarkResultBundle.decode(data))
        case let kind? where kind == BenchmarkTimingRecovery.documentKind
            || kind == BenchmarkDiagnosticDocument.documentKind
            || kind == BenchmarkDiagnosticBundle.documentKind:
            throw BenchmarkDocumentError.invalid(
                "unsupported document kind \(String(reflecting: kind)). Inspect this file with 'criterion report'."
            )
        case let kind?:
            throw BenchmarkDocumentError.invalid("unknown result document kind: \(String(reflecting: kind))")
        }
    }
}
