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

import CCriterionSupport
import Criterion
import Foundation
#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// Build evidence recorded by benchmark commands, independent of fixture setup.
///
/// Compiler and build configuration default to information from Criterion's
/// build. The executable can stamp its compiler build and source revisions.
/// Environment values are opt-in.
public struct BenchmarkCommandMetadata: Sendable {
    /// The compiler identification or an explicit unavailable reason.
    public let toolchain: BenchmarkEvidence
    /// The build settings or an explicit unavailable reason.
    public let buildConfiguration: BenchmarkEvidence
    /// Source revisions supplied by the executable.
    public let sources: [BenchmarkSource]
    /// Environment settings intentionally recorded by the caller.
    public let environment: [String: String]

    private let toolchainSource: BenchmarkToolchainSource?

    /// Creates metadata to stamp into command result documents.
    ///
    /// The command records host OS, architecture, processor count and model separately.
    /// The default toolchain value comes from the compiler that built Criterion.
    /// Supply a known build identifier to use saved regression gates. The build
    /// configuration defaults to `debug` or `release` based on Criterion's build.
    /// A missing `criterion` source entry is added with an unavailable revision.
    ///
    /// - Parameters:
    ///   - toolchain: Explicit compiler build identifier or unavailable reason.
    ///     Nil records the compiler's own version information.
    ///   - buildConfiguration: Build settings or an explicit unavailable reason.
    ///   - sources: Source revisions to record; identifiers must be unique.
    ///   - environment: Only settings intentionally recorded by the caller.
    public init(
        toolchain: BenchmarkEvidence? = nil,
        buildConfiguration: BenchmarkEvidence = .known(BenchmarkCommandMetadata.inferredBuildConfiguration),
        sources: [BenchmarkSource] = [],
        environment: [String: String] = [:]
    ) {
        if let toolchain {
            self.toolchain = toolchain
            toolchainSource = if case .known = toolchain {
                .buildStamp
            } else {
                nil
            }
        } else {
            self.toolchain = Self.compiledToolchain.evidence
            toolchainSource = Self.compiledToolchain.source
        }
        self.buildConfiguration = buildConfiguration
        self.sources = sources
        self.environment = environment
    }

    func provenance(
        _ identity: BenchmarkRunIdentity,
        commandLine: [String]
    ) throws -> BenchmarkProvenance {
        var sources = sources
        if !sources.contains(where: { $0.identifier == "criterion" }) {
            try sources.append(
                .init(identifier: "criterion", revision: .unavailable(reason: "not stamped by executable"), dirty: nil)
            )
        }
        return try .init(
            identity: identity,
            operatingSystem: Self.operatingSystem,
            architecture: Self.architecture,
            logicalProcessorCount: ProcessInfo.processInfo.processorCount,
            processorModel: Self.processorModel,
            toolchain: toolchain,
            toolchainSource: toolchainSource,
            buildConfiguration: buildConfiguration,
            sources: sources,
            commandLine: commandLine,
            environment: environment
        )
    }

    static let compiledToolchain: (evidence: BenchmarkEvidence, source: BenchmarkToolchainSource?) = {
        let release: String?
        // Swift 6 mode on Swift 6 uses the compiler's release as its effective language version.
        #if compiler(>=6) && compiler(<7) && swift(>=6) && swift(<7)
            let version = Int(CRITERION_SWIFT_LANGUAGE_VERSION)
            release = version > 0 ? "Swift \(version / 10000).\(version / 100 % 100).\(version % 100)" : nil
        #else
            release = nil
        #endif
        let build = UInt64(CRITERION_SWIFT_COMPILER_BUILD)
        if build > 0 {
            // The importer's build macro packs five base-1000 version components.
            let buildNumber = [1_000_000_000_000, 1_000_000_000, 1_000_000, 1000, 1].map { (place: UInt64) in
                String(build / place % 1000)
            }.joined(separator: ".")
            return (.known("\(release ?? "Swift") (compiler build \(buildNumber))"), .compilerBuild)
        }
        if let release { return (.known(release), .compilerRelease) }
        return (.unavailable(reason: "compiler did not provide its version"), nil)
    }()

    /// SwiftPM defines DEBUG for debug builds of every module in the graph.
    @usableFromInline
    static let inferredBuildConfiguration: String = BenchmarkRunner.isDebugBuild
        ? "debug (inferred)"
        : "release (inferred)"

    /// OS name and version, with the macOS build or the Linux kernel release.
    private static var operatingSystem: String {
        let info = ProcessInfo.processInfo
        #if os(macOS)
            let version = info.operatingSystemVersion
            let build = info.operatingSystemVersionString.components(separatedBy: "(Build ").dropFirst().first?
                .trimmingCharacters(in: CharacterSet(charactersIn: ")"))
            return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
                + (build.map { " (\($0))" } ?? "")
        #elseif os(Linux)
            var system = utsname()
            guard uname(&system) == 0 else { return info.operatingSystemVersionString }
            let release = withUnsafeBytes(of: &system.release) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            return "\(info.operatingSystemVersionString) (Linux \(release))"
        #else
            return info.operatingSystemVersionString
        #endif
    }

    private static var architecture: String {
        #if arch(arm64)
            "arm64"
        #elseif arch(x86_64)
            "x86_64"
        #elseif arch(arm)
            "arm"
        #elseif arch(i386)
            "i386"
        #else
            "unknown (not stamped)"
        #endif
    }

    private static var processorModel: BenchmarkEvidence {
        #if os(macOS)
            let key = "machdep.cpu.brand_string"
            var size = 0
            if sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 {
                var bytes = [UInt8](repeating: 0, count: size)
                if sysctlbyname(key, &bytes, &size, nil, 0) == 0 {
                    let model = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !model.isEmpty { return .known(model) }
                }
            }
        #elseif os(Linux)
            if let info = try? String(contentsOfFile: "/proc/cpuinfo", encoding: .utf8) {
                let processors = info.components(separatedBy: "\n\n").map { stanza in
                    stanza.split(separator: "\n").reduce(into: [String: String]()) { fields, line in
                        let pair = line.split(separator: ":", maxSplits: 1).map {
                            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        if pair.count == 2, !pair[1].isEmpty {
                            fields[pair[0]] = pair[1]
                        }
                    }
                }
                let models = Set(processors.compactMap { $0["model name"] })
                if !models.isEmpty { return .known(models.sorted().joined(separator: " / ")) }

                // Arm Linux can expose CPU IDs in place of a marketing name.
                let parts = processors.compactMap { fields -> String? in
                    guard let implementer = fields["CPU implementer"], let part = fields["CPU part"] else { return nil }
                    return "\(implementer):\(part)"
                }
                if !parts.isEmpty { return .known("ARM " + Set(parts).sorted().joined(separator: " / ")) }
            }
        #endif
        return .unavailable(reason: "processor model not exposed by the operating system")
    }
}
