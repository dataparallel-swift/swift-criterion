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

// The wire representation is explicit and independent of associated-value
// labels. Full-width unsigned integers are canonical decimal strings so that
// JSON tooling can copy evidence without binary64 precision loss.

package struct DecimalUInt64: Codable, Hashable, Sendable {
    package let value: UInt64

    package init(_ value: UInt64) {
        self.value = value
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let value = UInt64(text), String(value) == text else {
            throw BenchmarkDocumentError.invalid("expected a canonical decimal UInt64 string")
        }
        self.value = value
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(String(value))
    }
}

extension KeyedDecodingContainer {
    func decodeDecimalUInt64(forKey key: Key) throws -> UInt64 {
        try decode(DecimalUInt64.self, forKey: key).value
    }
}

extension KeyedEncodingContainer {
    mutating func encodeDecimalUInt64(_ value: UInt64, forKey key: Key) throws {
        try encode(DecimalUInt64(value), forKey: key)
    }
}

public extension CalibrationRecord {
    private enum CodingKeys: String, CodingKey {
        case targetNanoseconds, observations, baseIterations, termination
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            targetNanoseconds: values.decodeDecimalUInt64(forKey: .targetNanoseconds),
            observations: values.decode([BatchObservation].self, forKey: .observations),
            baseIterations: values.decode(Int.self, forKey: .baseIterations),
            termination: values.decode(CalibrationTermination.self, forKey: .termination)
        )
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeDecimalUInt64(targetNanoseconds, forKey: .targetNanoseconds)
        try values.encode(observations, forKey: .observations)
        try values.encode(baseIterations, forKey: .baseIterations)
        try values.encode(termination, forKey: .termination)
    }
}

public extension BenchmarkRecord.Outcome {
    private enum CodingKeys: String, CodingKey {
        case status, result, reason
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .status) {
        case "measured": self = try .measured(values.decode(BenchmarkResult.self, forKey: .result))
        case "unsupported": self = try .unsupported(reason: values.decode(String.self, forKey: .reason))
        default: throw BenchmarkDocumentError.invalid("unknown BenchmarkRecord.Outcome status")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .measured(result):
            try values.encode("measured", forKey: .status)
            try values.encode(result, forKey: .result)
        case let .unsupported(reason):
            try values.encode("unsupported", forKey: .status)
            try values.encode(reason, forKey: .reason)
        }
    }
}

public extension RegressionAnalysis {
    private enum CodingKeys: String, CodingKey {
        case status, fit, reason
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .status) {
        case "available": self = try .available(values.decode(LinearFit.self, forKey: .fit))
        case "unavailable":
            self = try .unavailable(
                values.decode(RegressionFailure.self, forKey: .reason),
                fit: values.decodeIfPresent(LinearFit.self, forKey: .fit)
            )
        default: throw BenchmarkDocumentError.invalid("unknown RegressionAnalysis status")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .available(fit):
            try values.encode("available", forKey: .status)
            try values.encode(fit, forKey: .fit)
        case let .unavailable(reason, fit):
            try values.encode("unavailable", forKey: .status)
            try values.encode(reason, forKey: .reason)
            try values.encodeIfPresent(fit, forKey: .fit)
        }
    }
}

public extension SlopeBootstrap {
    private enum CodingKeys: String, CodingKey {
        case status, lower, upper, diagnostics, reason
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .status) {
        case "available":
            self = try .available(
                lower: values.decode(Double.self, forKey: .lower),
                upper: values.decode(Double.self, forKey: .upper),
                diagnostics: values.decode(BootstrapDiagnostics.self, forKey: .diagnostics)
            )
        case "unavailable":
            self = try .unavailable(
                values.decode(BootstrapFailure.self, forKey: .reason),
                diagnostics: values.decode(BootstrapDiagnostics.self, forKey: .diagnostics)
            )
        default: throw BenchmarkDocumentError.invalid("unknown SlopeBootstrap status")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .available(lower, upper, diagnostics):
            try values.encode("available", forKey: .status)
            try values.encode(lower, forKey: .lower)
            try values.encode(upper, forKey: .upper)
            try values.encode(diagnostics, forKey: .diagnostics)
        case let .unavailable(reason, diagnostics):
            try values.encode("unavailable", forKey: .status)
            try values.encode(reason, forKey: .reason)
            try values.encode(diagnostics, forKey: .diagnostics)
        }
    }
}

public extension BenchmarkComparisonEstimate.Estimate {
    private enum CodingKeys: String, CodingKey {
        case status, median, lower, upper, rounds, resamples, reason
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .status) {
        case "available":
            self = try .available(
                median: values.decode(Double.self, forKey: .median),
                lower: values.decode(Double.self, forKey: .lower),
                upper: values.decode(Double.self, forKey: .upper),
                rounds: values.decode(Int.self, forKey: .rounds),
                resamples: values.decode(Int.self, forKey: .resamples)
            )
        case "unavailable": self = try .unavailable(reason: values.decode(String.self, forKey: .reason))
        default: throw BenchmarkDocumentError.invalid("unknown BenchmarkComparisonEstimate.Estimate status")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .available(median, lower, upper, rounds, resamples):
            try values.encode("available", forKey: .status)
            try values.encode(median, forKey: .median)
            try values.encode(lower, forKey: .lower)
            try values.encode(upper, forKey: .upper)
            try values.encode(rounds, forKey: .rounds)
            try values.encode(resamples, forKey: .resamples)
        case let .unavailable(reason):
            try values.encode("unavailable", forKey: .status)
            try values.encode(reason, forKey: .reason)
        }
    }
}

public extension BenchmarkComparisonOrdering {
    private enum CodingKeys: String, CodingKey {
        case algorithm, seed
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(String.self, forKey: .algorithm) {
        case "shuffledRoundsV1": self = try .shuffledRoundsV1(seed: values.decodeDecimalUInt64(forKey: .seed))
        default: throw BenchmarkDocumentError.invalid("unknown BenchmarkComparisonOrdering algorithm")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .shuffledRoundsV1(seed):
            try values.encode("shuffledRoundsV1", forKey: .algorithm)
            try values.encodeDecimalUInt64(seed, forKey: .seed)
        }
    }
}
