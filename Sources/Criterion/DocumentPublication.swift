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
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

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
    /// Checks whether a destination can be published before collection.
    ///
    /// Publishes and removes a probe in the parent directory. It does not reserve
    /// the destination; later publication can still fail if filesystem conditions change.
    ///
    /// - Parameters:
    ///   - url: A destination in an existing parent directory.
    ///   - overwrite: Permit atomic replacement of a regular file. Symlinks and
    ///     other file types are rejected. The default requires a new destination.
    /// - Throws: ``BenchmarkPublicationError`` with the destination and original error.
    static func preflightWrite(to url: URL, overwrite: Bool = false) throws {
        try BenchmarkFilePublication.preflight(to: url, overwrite: overwrite)
    }
}

package enum BenchmarkFilePublication {
    private static func checkDestination(_ url: URL, overwrite: Bool) throws {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        guard overwrite, attributes[.type] as? FileAttributeType == .typeRegular else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: url.path])
        }
    }

    package static func preflight(to url: URL, overwrite: Bool = false) throws {
        do {
            try checkDestination(url, overwrite: overwrite)
            let probe = url.deletingLastPathComponent().appendingPathComponent(".criterion-\(UUID().uuidString).probe")
            defer { try? FileManager.default.removeItem(at: probe) }
            try write(Data(), to: probe, overwrite: overwrite)
            try FileManager.default.removeItem(at: probe)
        } catch {
            throw BenchmarkPublicationError(destination: url, underlying: error)
        }
    }
}

extension BenchmarkDocument {
    static func publish(_ data: Data, to url: URL, overwrite: Bool = false) throws {
        try BenchmarkFilePublication.write(data, to: url, overwrite: overwrite)
    }
}

package extension BenchmarkFilePublication {
    static func write(_ data: Data, to url: URL, overwrite: Bool = false) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".criterion-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)

        if overwrite {
            try checkDestination(url, overwrite: true)
            // Rename replaces the directory entry, never the target of a symlink
            // introduced after the check. Both paths share a filesystem.
            guard rename(temporary.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try FileManager.default.linkItem(at: temporary, to: url)
        }
    }
}
