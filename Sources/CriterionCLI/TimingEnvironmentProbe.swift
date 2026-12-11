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

import Criterion
import Foundation

#if os(Linux)
    import Glibc
#endif

enum TimingEnvironmentProbe {
    static func snapshot() -> TimingEnvironment.Snapshot {
        #if os(Linux)
            LinuxEnvironmentProbe.snapshot()
        #elseif os(macOS)
            let process = ProcessInfo.processInfo
            let thermalState: EnvironmentReading<TimingEnvironment.MacOS.ThermalState> = switch process.thermalState {
            case .nominal: .known(.nominal)
            case .fair: .known(.fair)
            case .serious: .known(.serious)
            case .critical: .known(.critical)
            @unknown default: .unavailable(reason: "unknown macOS thermal state")
            }
            return .init(macOS: .init(thermalState: thermalState, lowPowerMode: process.isLowPowerModeEnabled))
        #else
            .init(unavailableReason: "environment probes are unavailable on this platform")
        #endif
    }
}

#if os(Linux)
    enum LinuxEnvironmentProbe {
        private typealias Cgroup = TimingEnvironment.Cgroup

        static func snapshot() -> TimingEnvironment.Snapshot {
            // The kernel reports the calling thread's effective affinity here, even
            // when this task runs on an executor thread distinct from the main thread.
            let affinity = readKernelText("/proc/thread-self/status")?.split(separator: "\n")
                .first { $0.hasPrefix("Cpus_allowed_list:") }?
                .split(whereSeparator: \.isWhitespace).dropFirst().first.map(String.init)
            return .init(linux: .init(
                sampledThreadCPUList: affinity.map(EnvironmentReading.known)
                    ?? .unavailable(reason: "could not read Cpus_allowed_list for the sampling thread"),
                cgroup: cgroup()
            ))
        }

        private static func cgroup() -> EnvironmentReading<Cgroup> {
            guard let membershipFile = readKernelText("/proc/thread-self/cgroup"),
                  let membership = membershipFile.split(separator: "\n").first(where: { $0.hasPrefix("0::") }),
                  let mountInfo = readKernelText("/proc/self/mountinfo")
            else { return .unavailable(reason: "could not read cgroup v2 membership and mounts") }
            let path = String(membership.dropFirst(3))
            for mount in CgroupMount.locations(of: path, in: mountInfo) {
                if let evidence = cgroup(at: mount) { return .known(evidence) }
            }
            return .unavailable(reason: "the sampling thread’s cgroup v2 directory is outside the visible mounts")
        }

        private static func cgroup(at mount: CgroupMount) -> Cgroup? {
            var groups: [Cgroup.Group] = []
            // A namespace can expose a non-root cgroup as `/`. The kernel only
            // exposes cgroup.type on non-root cgroups.
            var ancestorsMayBeHidden = mount.root != "/" || readKernelText(child("cgroup.type", of: mount.point)) != nil
            var path = mount.leaf
            while true {
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                    ancestorsMayBeHidden = true
                    break
                }
                groups.append(.init(
                    id: .init(device: UInt64(info.st_dev), inode: UInt64(info.st_ino)),
                    cpuQuota: readKernelText(child("cpu.max", of: path))
                        .flatMap(quota).map(EnvironmentReading.known)
                        ?? .unavailable(reason: "cpu.max is unreadable or unavailable for this cgroup"),
                    throttling: readKernelText(child("cpu.stat", of: path))
                        .flatMap(throttling).map(EnvironmentReading.known)
                        ?? .unavailable(reason: "cpu.stat does not expose readable throttling counters")
                ))
                if path == mount.point { break }
                path = (path as NSString).deletingLastPathComponent
            }
            guard !groups.isEmpty else { return nil }
            let cpuList = readKernelText(child("cpuset.cpus.effective", of: mount.leaf))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(
                effectiveCPUList: cpuList.flatMap { $0.isEmpty ? nil : .known($0) }
                    ?? .unavailable(reason: "cpuset.cpus.effective is empty or unreadable"),
                groups: groups,
                ancestorsMayBeHidden: ancestorsMayBeHidden
            )
        }

        static func quota(_ text: String) -> TimingEnvironment.Cgroup.Quota? {
            let fields = text.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, let period = UInt64(fields[1]), period > 0 else { return nil }
            if fields[0] == "max" { return .init(quotaMicroseconds: nil, periodMicroseconds: period) }
            guard let limit = UInt64(fields[0]), limit > 0 else { return nil }
            return .init(quotaMicroseconds: limit, periodMicroseconds: period)
        }

        static func throttling(_ text: String) -> TimingEnvironment.Cgroup.Throttling? {
            var periods: UInt64?
            var microseconds: UInt64?
            for line in text.split(separator: "\n") {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count == 2 else { continue }
                switch fields[0] {
                case "nr_throttled": periods = UInt64(fields[1])
                case "throttled_usec": microseconds = UInt64(fields[1])
                default: break
                }
            }
            guard let periods, let microseconds else { return nil }
            return .init(periods: periods, microseconds: microseconds)
        }

        static func readKernelText(_ path: String) -> String? {
            // Procfs and cgroupfs may report a size unrelated to the bytes returned.
            do {
                let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                defer { try? file.close() }
                let bytes = try file.readToEnd() ?? Data()
                return String(validating: bytes, as: UTF8.self)
            } catch {
                return nil
            }
        }
    }

    struct CgroupMount: Equatable {
        let root: String
        let point: String
        let leaf: String

        static func locations(of membership: String, in mountInfo: String) -> [Self] {
            guard pathComponents(membership) != nil else { return [] }
            return mountInfo.split(separator: "\n").compactMap { line -> Self? in
                let fields = line.split(separator: " ")
                guard fields.count >= 10, let separator = fields[6...].firstIndex(of: "-"),
                      separator + 3 < fields.count,
                      fields[separator + 1] == "cgroup2",
                      let root = unescape(fields[3]), let point = unescape(fields[4]),
                      pathComponents(root) != nil, pathComponents(point) != nil
                else { return nil }

                // Mount roots and membership are reported relative to the reader's
                // cgroup namespace. Strip the root only on a component boundary.
                if membership == root { return .init(root: root, point: point, leaf: point) }
                let prefix = root == "/" ? "/" : root + "/"
                guard membership.hasPrefix(prefix) else { return nil }
                let relative = String(membership.dropFirst(prefix.count))
                return .init(root: root, point: point, leaf: child(relative, of: point))
            }.sorted { $0.root.count < $1.root.count }
        }

        private static func pathComponents(_ value: String) -> [Substring]? {
            guard value.hasPrefix("/") else { return nil }
            if value == "/" { return [] }
            let components = value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            return components
        }

        private static func unescape(_ text: Substring) -> String? {
            // mountinfo escapes whitespace and backslashes as octal byte values.
            var input = text.utf8.makeIterator()
            var bytes: [UInt8] = []
            while let byte = input.next() {
                if byte == 92 {
                    guard let a = input.next(), let b = input.next(), let c = input.next(),
                          (48 ... 51).contains(a), (48 ... 55).contains(b), (48 ... 55).contains(c)
                    else { return nil }
                    bytes.append((a - 48) * 64 + (b - 48) * 8 + (c - 48))
                } else {
                    bytes.append(byte)
                }
            }
            return String(bytes: bytes, encoding: .utf8)
        }
    }

    private func child(_ name: String, of directory: String) -> String {
        (directory == "/" ? "" : directory) + "/" + name
    }
#endif
