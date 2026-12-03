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

/// A probe result. A missing section means the command did not run probes.
package enum EnvironmentReading<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case known(Value)
    case unavailable(reason: String)

    package var value: Value? {
        if case let .known(value) = self { return value }
        return nil
    }

    private enum CodingKeys: CodingKey { case status, value, reason }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(String.self, forKey: .status) {
        case "known": self = try .known(fields.decode(Value.self, forKey: .value))
        case "unavailable":
            let reason = try fields.decode(String.self, forKey: .reason)
            try requireText(reason, "environment probe reason")
            self = .unavailable(reason: reason)
        default: throw BenchmarkDocumentError.invalid("unknown environment probe status")
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .known(value):
            try fields.encode("known", forKey: .status)
            try fields.encode(value, forKey: .value)
        case let .unavailable(reason):
            try fields.encode("unavailable", forKey: .status)
            try fields.encode(reason, forKey: .reason)
        }
    }
}

/// Conditions observed just before and after a timing collection.
package struct TimingEnvironment: Codable, Equatable, Sendable {
    package let identity: BenchmarkRunIdentity
    package let before: Snapshot
    package let after: Snapshot

    package init(identity: BenchmarkRunIdentity, before: Snapshot, after: Snapshot) {
        self.identity = identity
        self.before = before
        self.after = after
    }

    package struct Snapshot: Codable, Equatable, Sendable {
        package let linux: Linux?
        package let macOS: MacOS?
        package let unavailableReason: String?

        package init(linux: Linux? = nil, macOS: MacOS? = nil, unavailableReason: String? = nil) {
            self.linux = linux
            self.macOS = macOS
            self.unavailableReason = unavailableReason
        }

        func validate() throws {
            switch (linux, macOS, unavailableReason) {
            case let (linux?, nil, nil):
                if let mask = linux.sampledThreadCPUList.value { try requireText(mask, "affinity CPU list") }
                try linux.cgroup.value?.validate()
            case (nil, .some, nil): break
            case let (nil, nil, reason?): try requireText(reason, "environment snapshot reason")
            default: throw BenchmarkDocumentError.invalid("environment snapshot must describe one platform")
            }
        }

        /// Settings that can be compared across snapshots without comparing
        /// cgroup directory identities or cumulative counters.
        package var comparableSettings: [String: String] {
            var settings: [String: String] = [:]
            if let linux {
                settings["Sampled thread CPU list"] = linux.sampledThreadCPUList.value
                if let cgroup = linux.cgroup.value {
                    settings["Cgroup effective CPU list"] = cgroup.effectiveCPUList.value
                    let quotas = cgroup.groups.compactMap(\.cpuQuota.value)
                    let limits = Set(quotas.compactMap { quota -> String? in
                        guard let limit = quota.quotaMicroseconds?.value else { return nil }
                        return "\(limit) µs per \(quota.periodMicroseconds.value) µs"
                    })
                    if !limits.isEmpty {
                        settings["Visible cgroup CPU quotas"] = limits.sorted().joined(separator: ", ")
                    } else if !quotas.isEmpty {
                        settings["Visible cgroup CPU quotas"] = "no finite quota observed"
                    }
                }
            }
            if let macOS {
                settings["Low Power Mode"] = macOS.lowPowerMode ? "on" : "off"
                settings["Thermal state"] = macOS.thermalState.value?.rawValue
            }
            return settings
        }
    }

    package struct Linux: Codable, Equatable, Sendable {
        package let sampledThreadCPUList: EnvironmentReading<String>
        package let cgroup: EnvironmentReading<Cgroup>

        package init(sampledThreadCPUList: EnvironmentReading<String>, cgroup: EnvironmentReading<Cgroup>) {
            self.sampledThreadCPUList = sampledThreadCPUList
            self.cgroup = cgroup
        }
    }

    package struct MacOS: Codable, Equatable, Sendable {
        package enum ThermalState: String, Codable, Sendable {
            case nominal, fair, serious, critical
        }

        package let thermalState: EnvironmentReading<ThermalState>
        package let lowPowerMode: Bool

        package init(thermalState: EnvironmentReading<ThermalState>, lowPowerMode: Bool) {
            self.thermalState = thermalState
            self.lowPowerMode = lowPowerMode
        }
    }

    package struct Cgroup: Codable, Equatable, Sendable {
        package let effectiveCPUList: EnvironmentReading<String>
        // Leaf first, followed by its visible ancestors. Directory identity
        // distinguishes a recreated group from its predecessor at the same path.
        package let groups: [Group]
        package let ancestorsMayBeHidden: Bool

        package init(effectiveCPUList: EnvironmentReading<String>, groups: [Group], ancestorsMayBeHidden: Bool) {
            self.effectiveCPUList = effectiveCPUList
            self.groups = groups
            self.ancestorsMayBeHidden = ancestorsMayBeHidden
        }

        func validate() throws {
            if let mask = effectiveCPUList.value { try requireText(mask, "cgroup CPU list") }
            try requireDocument(!groups.isEmpty, "cgroup evidence needs a leaf group")
            try requireDocument(Set(groups.map(\.id)).count == groups.count, "cgroup group IDs must be unique")
            for group in groups {
                if let quota = group.cpuQuota.value {
                    try requireDocument(
                        quota.periodMicroseconds.value > 0 && (quota.quotaMicroseconds?.value ?? 1) > 0,
                        "cgroup CPU quota and period must be positive"
                    )
                }
            }
        }

        package struct Group: Codable, Equatable, Sendable {
            package let id: ID
            package let cpuQuota: EnvironmentReading<Quota>
            package let throttling: EnvironmentReading<Throttling>

            package init(id: ID, cpuQuota: EnvironmentReading<Quota>, throttling: EnvironmentReading<Throttling>) {
                self.id = id
                self.cpuQuota = cpuQuota
                self.throttling = throttling
            }

            package struct ID: Codable, Hashable, Sendable {
                let device: DecimalUInt64
                let inode: DecimalUInt64

                package init(device: UInt64, inode: UInt64) {
                    self.device = DecimalUInt64(device)
                    self.inode = DecimalUInt64(inode)
                }
            }
        }

        package struct Quota: Codable, Hashable, Sendable {
            // A known quota with an absent limit is the kernel's `max` value.
            package let quotaMicroseconds: DecimalUInt64?
            package let periodMicroseconds: DecimalUInt64

            package init(quotaMicroseconds: UInt64?, periodMicroseconds: UInt64) {
                self.quotaMicroseconds = quotaMicroseconds.map(DecimalUInt64.init)
                self.periodMicroseconds = DecimalUInt64(periodMicroseconds)
            }
        }

        package struct Throttling: Codable, Equatable, Sendable {
            package let periods: DecimalUInt64
            package let microseconds: DecimalUInt64

            package init(periods: UInt64, microseconds: UInt64) {
                self.periods = DecimalUInt64(periods)
                self.microseconds = DecimalUInt64(microseconds)
            }
        }
    }

    func validate() throws {
        try before.validate()
        try after.validate()
        try requireDocument(
            (before.linux != nil) == (after.linux != nil) && (before.macOS != nil) == (after.macOS != nil),
            "environment snapshots must describe the same platform"
        )
    }

    package var warnings: [String] {
        var warnings: [String] = []
        if throttlingDeltas.contains(where: { $0.periods > 0 || $0.microseconds > 0 }) {
            warnings.append("Cgroup CPU throttling was observed during collection")
        }
        let temperatures = [before.macOS?.thermalState.value, after.macOS?.thermalState.value]
        if temperatures.contains(.serious) || temperatures.contains(.critical) {
            warnings.append("macOS reported serious or critical thermal pressure")
        }
        if let a = before.linux?.cgroup.value?.groups.first?.id,
           let b = after.linux?.cgroup.value?.groups.first?.id, a != b
        {
            warnings.append("The sampled cgroup changed during collection")
        }
        let start = before.comparableSettings
        let end = after.comparableSettings
        for key in start.keys.sorted() {
            if let value = end[key], value != start[key] {
                warnings.append("\(key) differed between snapshots")
            }
        }
        return warnings
    }

    /// Both counters must belong to the same groups and remain cumulative.
    package var throttlingDeltas: [(ancestorDepth: Int, periods: UInt64, microseconds: UInt64)] {
        guard let start = before.linux?.cgroup.value?.groups,
              let end = after.linux?.cgroup.value?.groups,
              start.first?.id == end.first?.id
        else { return [] }
        let endByID = Dictionary(uniqueKeysWithValues: end.map { ($0.id, $0.throttling) })
        return start.enumerated().compactMap { depth, group in
            guard let a = group.throttling.value, let b = endByID[group.id]?.value,
                  b.periods.value >= a.periods.value, b.microseconds.value >= a.microseconds.value
            else { return nil }
            return (depth, b.periods.value - a.periods.value, b.microseconds.value - a.microseconds.value)
        }
    }
}
