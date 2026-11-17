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

/// Failure to prepare or publish a result file at the requested destination.
public struct BenchmarkPublicationError: Error, CustomStringConvertible {
    /// The requested file destination.
    public let destination: URL
    /// The filesystem or encoding error that prevented publication.
    public let underlying: any Error

    package init(destination: URL, underlying: any Error) {
        self.destination = destination
        self.underlying = underlying
    }

    /// A readable diagnostic including the destination and original error.
    public var description: String {
        "cannot publish benchmark results to \(destination.path): \(underlying)"
    }
}

public extension BenchmarkDocument {
    /// Checks whether a new destination can be published before collection.
    ///
    /// Creates, links and removes a probe in the parent directory. It does not reserve
    /// the destination; later publication can still fail if filesystem conditions change.
    ///
    /// - Parameter url: A new destination in an existing parent directory.
    /// - Throws: ``BenchmarkPublicationError`` with the destination and original error.
    static func preflightWrite(to url: URL) throws {
        try BenchmarkFilePublication.preflight(to: url)
    }
}

package enum BenchmarkFilePublication {
    package static func preflight(to url: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: url.path) ||
                (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
            {
                throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
            }
            let probe = url.deletingLastPathComponent().appendingPathComponent(".criterion-\(UUID().uuidString).probe")
            defer { try? FileManager.default.removeItem(at: probe) }
            try write(Data(), to: probe)
            try FileManager.default.removeItem(at: probe)
        } catch {
            throw BenchmarkPublicationError(destination: url, underlying: error)
        }
    }
}

extension BenchmarkDocument {
    static func publish(_ data: Data, to url: URL) throws {
        try BenchmarkFilePublication.write(data, to: url)
    }
}

package extension BenchmarkFilePublication {
    static func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".criterion-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.linkItem(at: temporary, to: url)
    }
}
