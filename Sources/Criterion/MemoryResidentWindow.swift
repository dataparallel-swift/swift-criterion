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

/// Resident high-water evidence from the start of fixture preparation through
/// the last operation, read while the fixture is still live.
public struct MemoryResidentWindow: Sendable, Equatable, Codable {
    /// Source and lifecycle boundary used for the measurement.
    public enum Method: String, Sendable, Codable {
        /// Linux VmHWM reset before fixture preparation and read before teardown.
        case linuxVmHWM = "linux-vmhwm-setup-through-operations-v1"
    }

    /// The kernel's high-water mark immediately after reset.
    public let baselineBytes: UInt64
    /// The kernel's high-water mark at the end of the window.
    public let peakBytes: UInt64
    /// Source and lifecycle boundary used for both readings.
    public let method: Method

    /// Peak resident increase above the entry baseline.
    public var peakAdditionalBytes: UInt64 {
        peakBytes - baselineBytes
    }

    package init(baselineBytes: UInt64, peakBytes: UInt64, method: Method) throws {
        try memoryRequire(baselineBytes > 0 && peakBytes >= baselineBytes, "invalid RSS window baseline or peak")
        self.baselineBytes = baselineBytes
        self.peakBytes = peakBytes
        self.method = method
    }

    private struct Wire: Codable {
        let baselineBytes: String
        let peakBytes: String
        let method: Method
    }

    public init(from decoder: any Decoder) throws {
        let wire = try Wire(from: decoder)
        try self.init(
            baselineBytes: unsigned(wire.baselineBytes),
            peakBytes: unsigned(wire.peakBytes),
            method: wire.method
        )
    }

    public func encode(to encoder: any Encoder) throws {
        try Wire(
            baselineBytes: String(baselineBytes),
            peakBytes: String(peakBytes),
            method: method
        ).encode(to: encoder)
    }
}

/// A measured RSS window or the reason only whole-process RSS is available.
public enum MemoryResidentWindowEvidence: Sendable, Equatable, Codable {
    /// A valid window measurement.
    case available(MemoryResidentWindow)
    /// A platform limitation or failed window observation.
    case unavailable(reason: String)

    private enum Keys: CodingKey { case status, value, reason }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: Keys.self)
        switch try fields.decode(String.self, forKey: .status) {
        case "available":
            try memoryRequire(!fields.contains(.reason), "available RSS window contains an unavailable reason")
            self = try .available(fields.decode(MemoryResidentWindow.self, forKey: .value))
        case "unavailable":
            try memoryRequire(!fields.contains(.value), "unavailable RSS window contains a value")
            let reason = try fields.decode(String.self, forKey: .reason)
            try Self.validateReason(reason)
            self = .unavailable(reason: reason)
        default:
            throw MemoryBenchmarkError("unknown RSS window availability")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: Keys.self)
        switch self {
        case let .available(value):
            try fields.encode("available", forKey: .status)
            try fields.encode(value, forKey: .value)
        case let .unavailable(reason):
            try Self.validateReason(reason)
            try fields.encode("unavailable", forKey: .status)
            try fields.encode(reason, forKey: .reason)
        }
    }

    func validate(processPeak: UInt64, source: String) throws {
        if case let .available(value) = self {
            try memoryRequire(value.peakBytes <= processPeak, "RSS window peak exceeds process peak")
            switch value.method {
            case .linuxVmHWM:
                try memoryRequire(source == linuxResidentSource, "RSS window method does not match the RSS source")
            }
        }
    }

    private static func validateReason(_ reason: String) throws {
        try memoryRequire(
            !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            "blank unavailable RSS window reason"
        )
    }
}
