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

/// The only measurement/statistical protocol accepted by schema version 1.
/// Identifiers are persisted rather than inferred from field names.
public struct BenchmarkMethod: Codable, Sendable, Equatable {
    public let collection = "calibratedBatch"
    public let timeUnit = "nanoseconds"
    public let operationUnit = "declaredOperation"
    public let absoluteEstimator = "olsSlopeWithIntercept-v1"
    public let slopeInterval = "percentilePairsBootstrap95-v1"
    public let comparisonEstimator = "medianWithinRoundBaselineOverContender-v1"
    public let comparisonInterval = "percentileMedianBootstrap95-v1"
    public let randomGenerator = "splitMix64-rejection-v1"
    public let schedule = "balancedShuffledBlocks-v1"
    public let calibration = "boundedGeometric-v1"
    public let fixturePolicy = "setupOnce-inputReused-referenceSemanticsCallerOwned"
    public let warmupPolicy = "fixedCount-excluded"
    public let outputPolicy = "observeAndReleaseEveryOperation-included"
    public init() {}

    /// Let-property defaults would otherwise make synthesized decoding ignore
    /// supplied identifiers. Check every required key against this protocol.
    public init(from decoder: any Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: MethodKey.self)
        for (key, expected) in identifiers {
            try requireDocument(values.decode(String.self, forKey: MethodKey(key)) == expected, "unsupported method \(key)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: MethodKey.self)
        for (key, value) in identifiers {
            try values.encode(value, forKey: MethodKey(key))
        }
    }

    private var identifiers: [(String, String)] {
        [("collection", collection), ("timeUnit", timeUnit), ("operationUnit", operationUnit),
         ("absoluteEstimator", absoluteEstimator), ("slopeInterval", slopeInterval),
         ("comparisonEstimator", comparisonEstimator), ("comparisonInterval", comparisonInterval),
         ("randomGenerator", randomGenerator), ("schedule", schedule), ("calibration", calibration),
         ("fixturePolicy", fixturePolicy), ("warmupPolicy", warmupPolicy), ("outputPolicy", outputPolicy)]
    }
}

private struct MethodKey: CodingKey {
    let stringValue: String
    var intValue: Int? {
        nil
    }

    init(_ value: String) {
        stringValue = value
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue _: Int) {
        nil
    }
}

/// Missing provenance is explicit, with a reason; absence of a required field
/// is malformed evidence, not silently interpreted as unknown.
public enum BenchmarkEvidence: Sendable, Equatable, Codable {
    case known(String)
    case unavailable(reason: String)

    func validate() throws {
        switch self {
        case let .known(value): try requireText(value, "provenance value")
        case let .unavailable(reason): try requireText(reason, "provenance reason")
        }
    }

    private enum CodingKeys: CodingKey { case status, value, reason }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .status) {
        case "known": self = try .known(values.decode(String.self, forKey: .value))
        case "unavailable": self = try .unavailable(reason: values.decode(String.self, forKey: .reason))
        default: throw BenchmarkDocumentError.invalid("unknown provenance status")
        }
        try validate()
    }

    public func encode(to encoder: any Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .known(value): try values.encode("known", forKey: .status); try values.encode(value, forKey: .value)
        case let .unavailable(reason): try values.encode("unavailable", forKey: .status); try values.encode(reason, forKey: .reason)
        }
    }
}

public struct BenchmarkSource: Sendable, Codable, Equatable {
    public let identifier: String
    public let revision: BenchmarkEvidence
    /// Nil means unknown dirty state, not a clean checkout.
    public let dirty: Bool?
    public init(identifier: String, revision: BenchmarkEvidence, dirty: Bool?) throws {
        try requireText(identifier, "source identifier")
        try revision.validate()
        self.identifier = identifier; self.revision = revision; self.dirty = dirty
    }

    private struct Payload: Decodable { let identifier: String; let revision: BenchmarkEvidence; let dirty: Bool? }
    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try self.init(identifier: p.identifier, revision: p.revision, dirty: p.dirty)
    }
}

/// Caller-supplied provenance; the measurement library does not run commands,
/// inspect repositories or infer build flags while collecting samples.
public struct BenchmarkProvenance: Sendable, Codable, Equatable {
    public let identity: BenchmarkRunIdentity
    public let operatingSystem: String
    public let architecture: String
    public let logicalProcessorCount: Int
    public let toolchain: BenchmarkEvidence
    public let buildConfiguration: BenchmarkEvidence
    public let sources: [BenchmarkSource]
    public let commandLine: [String]
    public let environment: [String: String]

    /// Requires nonblank OS/architecture, a positive processor count and unique,
    /// nonempty source identifiers. Include a `criterion` source entry; its
    /// revision may be explicitly unavailable. Environment entries are supplied
    /// intentionally by the caller, not copied from the whole process environment.
    public init(identity: BenchmarkRunIdentity, operatingSystem: String, architecture: String, logicalProcessorCount: Int,
                toolchain: BenchmarkEvidence, buildConfiguration: BenchmarkEvidence, sources: [BenchmarkSource],
                commandLine: [String], environment: [String: String] = [:]) throws
    {
        try requireText(operatingSystem, "operating system"); try requireText(architecture, "architecture")
        try requireDocument(logicalProcessorCount > 0, "processor count must be positive")
        try toolchain.validate(); try buildConfiguration.validate()
        try requireDocument(Set(sources.map(\.identifier)).count == sources.count && sources.contains { $0.identifier == "criterion" },
                            "unique sources including criterion are required")
        for key in environment.keys {
            try requireText(key, "environment key")
        }
        self.identity = identity; self.operatingSystem = operatingSystem; self.architecture = architecture
        self.logicalProcessorCount = logicalProcessorCount; self.toolchain = toolchain; self.buildConfiguration = buildConfiguration
        self.sources = sources; self.commandLine = commandLine; self.environment = environment
    }

    private struct Payload: Decodable {
        let identity: BenchmarkRunIdentity; let operatingSystem: String; let architecture: String; let logicalProcessorCount: Int
        let toolchain: BenchmarkEvidence; let buildConfiguration: BenchmarkEvidence; let sources: [BenchmarkSource]
        let commandLine: [String]; let environment: [String: String]
    }

    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try self.init(identity: p.identity, operatingSystem: p.operatingSystem, architecture: p.architecture,
                      logicalProcessorCount: p.logicalProcessorCount, toolchain: p.toolchain, buildConfiguration: p.buildConfiguration,
                      sources: p.sources, commandLine: p.commandLine, environment: p.environment)
    }
}

public enum BenchmarkMutationScope: String, Codable, Sendable { case unspecified, immutable, operationLocal, sharedReferenceState }

/// Consumer assertion of the declared unit and input semantics. Matching labels
/// do not prove equivalent kernels; consumer tests own that validation.
public struct BenchmarkContract: Codable, Sendable, Equatable {
    public let workloadID: String
    public let operation: String
    public let execution: BenchmarkExecution
    public let mutationScope: BenchmarkMutationScope
    public init(workloadID: String, operation: String, execution: BenchmarkExecution,
                mutationScope: BenchmarkMutationScope = .unspecified) throws
    {
        try requireText(workloadID, "workload ID"); try requireText(operation, "operation unit")
        self.workloadID = workloadID; self.operation = operation; self.execution = execution; self.mutationScope = mutationScope
    }

    private struct Payload: Decodable {
        let workloadID: String; let operation: String; let execution: BenchmarkExecution; let mutationScope: BenchmarkMutationScope
    }

    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try self.init(workloadID: p.workloadID, operation: p.operation, execution: p.execution, mutationScope: p.mutationScope)
    }
}
