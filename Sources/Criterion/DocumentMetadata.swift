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

/// The collection, analysis and encoding methods used by a result document.
///
/// Readers require these identifiers to match the supported schema-1 methods.
public struct BenchmarkMethod: Codable, Sendable, Equatable {
    /// The encoding convention for integer evidence.
    public let integerEncoding = "decimalUInt64Strings-safeIntegerCounts-v1"
    /// The encoding convention for tagged outcomes and analysis.
    public let enumEncoding = "namedTaggedObjects-v1"
    /// The measurement collection model.
    public let collection = "calibratedBatch"
    /// The unit of recorded elapsed time.
    public let timeUnit = "nanoseconds"
    /// The unit counted by each observation.
    public let operationUnit = "declaredOperation"
    /// The estimator for absolute operation cost.
    public let absoluteEstimator = "olsSlopeWithIntercept-v1"
    /// The confidence-interval method for absolute operation cost.
    public let slopeInterval = "percentilePairsBootstrap95-v1"
    /// The estimator for matched comparison ratios.
    public let comparisonEstimator = "medianWithinRoundBaselineOverContender-v1"
    /// The confidence-interval method for matched ratios.
    public let comparisonInterval = "percentileMedianBootstrap95-v1"
    /// The random generator and bounded-draw algorithm.
    public let randomGenerator = "splitMix64-rejection-v1"
    /// The operation-count scheduling algorithm.
    public let schedule = "balancedShuffledBlocks-v1"
    /// The base-count calibration algorithm.
    public let calibration = "boundedGeometric-v1"
    /// The setup and input-reuse policy.
    public let fixturePolicy = "setupOnce-inputReused-referenceSemanticsCallerOwned"
    /// The cleanup frequency and measurement boundary.
    public let teardownPolicy = "onceAfterSuccessfulSetup-excluded-evenOnFailure"
    /// The warmup policy and measurement boundary.
    public let warmupPolicy = "fixedCount-excluded"
    /// The output-observation and destruction policy.
    public let outputPolicy = "observeAndReleaseEveryOperation-included"

    private var identifiers: [(String, String)] {
        [
            ("integerEncoding", integerEncoding),
            ("enumEncoding", enumEncoding),
            ("collection", collection),
            ("timeUnit", timeUnit),
            ("operationUnit", operationUnit),
            ("absoluteEstimator", absoluteEstimator),
            ("slopeInterval", slopeInterval),
            ("comparisonEstimator", comparisonEstimator),
            ("comparisonInterval", comparisonInterval),
            ("randomGenerator", randomGenerator),
            ("schedule", schedule),
            ("calibration", calibration),
            ("fixturePolicy", fixturePolicy),
            ("teardownPolicy", teardownPolicy),
            ("warmupPolicy", warmupPolicy),
            ("outputPolicy", outputPolicy),
        ]
    }

    /// Creates identifiers for the currently supported measurement methods.
    init() {}

    /// Decodes and checks the supported measurement method identifiers.
    ///
    /// - Throws: ``BenchmarkDocumentError`` for an unsupported identifier, or
    ///   `DecodingError` for malformed or missing fields.
    public init(from decoder: any Decoder) throws {
        // Decode explicitly: synthesized decoding would ignore supplied values
        // for let properties with defaults.
        self.init()
        let values = try decoder.container(keyedBy: MethodKey.self)
        for (key, expected) in identifiers {
            try requireDocument(
                values.decode(String.self, forKey: MethodKey(key)) == expected,
                "unsupported method \(key)"
            )
        }
    }

    /// Encodes the value using the current evidence representation.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: MethodKey.self)
        for (key, value) in identifiers {
            try values.encode(value, forKey: MethodKey(key))
        }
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

/// A provenance value or an explicit reason it is unavailable.
///
/// Required fields carry a value or an explicit unavailable reason.
public enum BenchmarkEvidence: Sendable, Equatable, Codable {
    /// A nonblank value supplied as provenance evidence.
    case known(String)
    /// A nonblank explanation of why the value is unknown.
    case unavailable(reason: String)

    private enum CodingKeys: CodingKey {
        case status
        case value
        case reason
    }

    func validate() throws {
        switch self {
        case let .known(value): try requireText(value, "provenance value")
        case let .unavailable(reason): try requireText(reason, "provenance reason")
        }
    }

    /// Decodes the stored representation and checks its required fields.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .status) {
        case "known": self = try .known(values.decode(String.self, forKey: .value))
        case "unavailable": self = try .unavailable(reason: values.decode(String.self, forKey: .reason))
        default: throw BenchmarkDocumentError.invalid("unknown provenance status")
        }
        try validate()
    }

    /// Encodes the value using the current evidence representation.
    public func encode(to encoder: any Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .known(value):
            try values.encode("known", forKey: .status)
            try values.encode(value, forKey: .value)
        case let .unavailable(reason):
            try values.encode("unavailable", forKey: .status)
            try values.encode(reason, forKey: .reason)
        }
    }
}

/// The revision and checkout state of one source dependency.
public struct BenchmarkSource: Sendable, Codable, Equatable {
    /// The unique source label; Criterion itself uses `criterion`.
    public let identifier: String
    /// The source revision or an explicit reason it is unavailable.
    public let revision: BenchmarkEvidence
    /// Nil means unknown dirty state, not a clean checkout.
    public let dirty: Bool?

    private struct Payload: Decodable {
        let identifier: String
        let revision: BenchmarkEvidence
        let dirty: Bool?
    }

    /// Records the revision and checkout state of a source dependency.
    ///
    /// - Parameters:
    ///   - identifier: A nonblank source label, unique within the provenance envelope.
    ///   - revision: A nonblank revision or an explicit unavailable reason.
    ///   - dirty: Whether the checkout is modified; nil means unknown.
    /// - Throws: ``BenchmarkDocumentError`` for blank identifiers or revision evidence.
    public init(identifier: String, revision: BenchmarkEvidence, dirty: Bool?) throws {
        try requireText(identifier, "source identifier")
        try revision.validate()
        self.identifier = identifier
        self.revision = revision
        self.dirty = dirty
    }

    /// Decodes the stored representation and checks its required fields.
    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try self.init(identifier: p.identifier, revision: p.revision, dirty: p.dirty)
    }
}

/// How the recorded Swift toolchain was identified.
public enum BenchmarkToolchainSource: String, Sendable, Codable {
    /// The release number reported by the compiler in Swift 6 language mode.
    case compilerRelease
    /// A compiler build number reported by the Clang importer.
    case compilerBuild
    /// A build identifier supplied by the benchmark executable.
    case buildStamp
}

/// Caller-supplied build and environment evidence for a run.
///
/// The measurement library does not run commands, inspect repositories or infer
/// build flags while collecting samples.
public struct BenchmarkProvenance: Sendable, Codable, Equatable {
    /// The run and process identity of the recorded collection.
    public let identity: BenchmarkRunIdentity
    /// The caller-supplied operating system description.
    public let operatingSystem: String
    /// The caller-supplied processor architecture.
    public let architecture: String
    /// The caller-supplied number of logical processors.
    public let logicalProcessorCount: Int
    /// The processor identification or an explicit unavailable reason.
    public let processorModel: BenchmarkEvidence
    /// The compiler identification or an explicit unavailable reason.
    public let toolchain: BenchmarkEvidence
    /// The origin of the toolchain value, if recorded.
    public let toolchainSource: BenchmarkToolchainSource?
    /// The build settings or an explicit unavailable reason.
    public let buildConfiguration: BenchmarkEvidence
    /// Unique source entries, including an entry named `criterion`.
    public let sources: [BenchmarkSource]
    /// The command and arguments associated with the run.
    public let commandLine: [String]
    /// Only the environment settings intentionally recorded by the caller.
    public let environment: [String: String]

    private struct Payload: Decodable {
        let identity: BenchmarkRunIdentity
        let operatingSystem: String
        let architecture: String
        let logicalProcessorCount: Int
        let processorModel: BenchmarkEvidence
        let toolchain: BenchmarkEvidence
        let toolchainSource: BenchmarkToolchainSource?
        let buildConfiguration: BenchmarkEvidence
        let sources: [BenchmarkSource]
        let commandLine: [String]
        let environment: [String: String]
    }

    /// Creates caller-supplied provenance for a completed run.
    ///
    /// - Parameters:
    ///   - identity: The identity returned by the collector.
    ///   - operatingSystem: A nonblank operating system description.
    ///   - architecture: A nonblank processor architecture description.
    ///   - logicalProcessorCount: A processor count in `1...(2^53 - 1)`.
    ///   - processorModel: Processor identification or an explicit unavailable reason.
    ///   - toolchain: Compiler identification or an explicit unavailable reason.
    ///   - toolchainSource: Use `.buildStamp` with a known build identifier for regression gates.
    ///   - buildConfiguration: Build settings or an explicit unavailable reason.
    ///   - sources: Unique source entries, including an entry named `criterion`.
    ///   - commandLine: The command and arguments associated with this run.
    ///   - environment: Only settings intentionally recorded by the caller.
    /// - Throws: ``BenchmarkDocumentError`` for invalid provenance fields.
    public init(
        identity: BenchmarkRunIdentity,
        operatingSystem: String,
        architecture: String,
        logicalProcessorCount: Int,
        processorModel: BenchmarkEvidence,
        toolchain: BenchmarkEvidence,
        toolchainSource: BenchmarkToolchainSource? = nil,
        buildConfiguration: BenchmarkEvidence,
        sources: [BenchmarkSource],
        commandLine: [String],
        environment: [String: String] = [:]
    ) throws {
        try requireText(operatingSystem, "operating system")
        try requireText(architecture, "architecture")
        try requireDocument(
            logicalProcessorCount > 0 && logicalProcessorCount <= maximumExactIterations,
            "processor count must be in 1...(2^53 - 1)"
        )
        try processorModel.validate()
        try toolchain.validate()
        if case .unavailable = toolchain {
            try requireDocument(toolchainSource == nil, "unavailable toolchain cannot have an identification source")
        }
        try buildConfiguration.validate()
        try requireDocument(
            Set(sources.map(\.identifier)).count == sources.count && sources.contains { $0.identifier == "criterion" },
            "unique sources including criterion are required"
        )
        for key in environment.keys {
            try requireText(key, "environment key")
        }

        self.identity = identity
        self.operatingSystem = operatingSystem
        self.architecture = architecture
        self.logicalProcessorCount = logicalProcessorCount
        self.processorModel = processorModel
        self.toolchain = toolchain
        self.toolchainSource = toolchainSource
        self.buildConfiguration = buildConfiguration
        self.sources = sources
        self.commandLine = commandLine
        self.environment = environment
    }

    /// Decodes the stored representation and checks its required fields.
    public init(from decoder: any Decoder) throws {
        let p = try Payload(from: decoder)
        try self.init(
            identity: p.identity,
            operatingSystem: p.operatingSystem,
            architecture: p.architecture,
            logicalProcessorCount: p.logicalProcessorCount,
            processorModel: p.processorModel,
            toolchain: p.toolchain,
            toolchainSource: p.toolchainSource,
            buildConfiguration: p.buildConfiguration,
            sources: p.sources,
            commandLine: p.commandLine,
            environment: p.environment
        )
    }
}
