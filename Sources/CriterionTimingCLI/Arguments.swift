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
import CriterionCommandSupport
import Foundation

/// Command-line syntax, selection or configuration errors. Measurement failures
/// retain the library's benchmark/phase context instead.
public struct BenchmarkCommandError: Error, CustomStringConvertible, Sendable {
    /// A readable diagnostic describing the argument error.
    public let description: String

    /// Creates an argument error from a readable diagnostic.
    ///
    /// - Parameter description: The problem to report to the command user.
    public init(_ description: String) {
        self.description = description
    }
}

struct BenchmarkArguments {
    enum Action {
        case measure
        case help
        case list
        case smoke
    }

    enum View {
        case compact
        case detailed
    }

    var view: View = .compact
    var action: Action = .measure
    var filters: [String] = []
    var smokeIterations = 1
    var configuration = BenchmarkConfiguration.standard
    var comparisonSeed: UInt64?
    var output: String?
    var overwrite = false

    init(_ arguments: [String]) throws {
        var values: [String: String] = [:]
        var seen = Set<String>()
        var actions = 0
        var index = 0
        let valueOptions: Set = [
            "--filter",
            "--smoke-iterations",
            "--samples",
            "--target-ms",
            "--warmup",
            "--resamples",
            "--bootstrap-attempts",
            "--seed",
            "--bootstrap-seed",
            "--round-seed",
            "--max-iterations",
            "--max-calibration-batches",
            "--output",
        ]

        while index < arguments.count {
            let option = CommandOption.canonical(arguments[index])
            guard option == "--filter" || seen.insert(option).inserted else {
                throw BenchmarkCommandError("duplicate option: \(option)")
            }
            switch option {
            case "--force":
                overwrite = true
            case "--compact", "--detailed":
                guard !seen.contains(option == "--compact" ? "--detailed" : "--compact") else {
                    throw BenchmarkCommandError("choose one of --compact and --detailed")
                }
                view = option == "--compact" ? .compact : .detailed
            case "--help":
                action = .help
                actions += 1
            case "--list":
                action = .list
                actions += 1
            case "--smoke":
                action = .smoke
                actions += 1
            default:
                guard valueOptions.contains(option) else { throw BenchmarkCommandError("unknown option: \(option)") }
                index += 1
                guard index < arguments.count, !CommandOption.isOption(arguments[index]) else {
                    throw BenchmarkCommandError("missing value for \(option)")
                }
                let value = arguments[index]
                if option == "--filter" {
                    guard !value.isEmpty else { throw BenchmarkCommandError("filter must not be empty") }
                    filters.append(value)
                } else {
                    values[option] = value
                }
            }
            index += 1
        }

        guard actions <= 1 else { throw BenchmarkCommandError("choose one of --help, --list and --smoke") }
        if action == .help {
            return
        }
        if action != .smoke, values["--smoke-iterations"] != nil {
            throw BenchmarkCommandError("--smoke-iterations requires --smoke")
        }
        if action != .measure, values.keys.contains(where: { $0 != "--smoke-iterations" }) {
            throw BenchmarkCommandError("measurement/output options require a full run")
        }

        func integer(_ name: String, _ fallback: Int) throws -> Int {
            guard let value = values[name] else { return fallback }
            guard let parsed = Int(value) else { throw BenchmarkCommandError("invalid integer for \(name): \(value)") }
            return parsed
        }
        func seed(_ name: String, _ fallback: UInt64) throws -> UInt64 {
            guard let value = values[name] else { return fallback }
            let hexadecimal = value.hasPrefix("0x") || value.hasPrefix("0X")
            let digits = hexadecimal ? String(value.dropFirst(2)) : value
            let alphabet = hexadecimal ? "0123456789abcdefABCDEF" : "0123456789"
            guard digits.utf8.allSatisfy({ alphabet.utf8.contains($0) }),
                  let parsed = UInt64(digits, radix: hexadecimal ? 16 : 10)
            else {
                throw BenchmarkCommandError("invalid unsigned seed for \(name): \(value)")
            }
            return parsed
        }

        smokeIterations = try integer("--smoke-iterations", 1)
        guard smokeIterations > 0, smokeIterations <= (1 << 53) - 1 else {
            throw BenchmarkCommandError("--smoke-iterations (\(smokeIterations)) must be in 1...(2^53 - 1)")
        }

        let defaults = BenchmarkConfiguration.standard
        var target = defaults.targetSampleNanoseconds
        if let value = values["--target-ms"] {
            guard let milliseconds = Double(value),
                  milliseconds.isFinite,
                  milliseconds * 1_000_000 >= 1,
                  milliseconds * 1_000_000 < Double(UInt64.max)
            else {
                throw BenchmarkCommandError("invalid --target-ms: \(value)")
            }
            target = UInt64(milliseconds * 1_000_000)
        }
        let resamples = try integer("--resamples", defaults.statistics.resamples)
        let (attempts, overflow) = resamples.multipliedReportingOverflow(by: 10)
        guard !overflow else {
            throw BenchmarkCommandError("--resamples (\(resamples)) overflows the default bootstrap attempt budget")
        }
        do {
            let statistics = try StatisticsConfiguration(
                resamples: resamples,
                maximumAttempts: integer("--bootstrap-attempts", max(defaults.statistics.maximumAttempts, attempts)),
                seed: seed("--bootstrap-seed", defaults.statistics.seed)
            )
            configuration = try .init(
                samples: integer("--samples", defaults.samples),
                targetSampleNanoseconds: target,
                batchMultipliers: defaults.batchMultipliers,
                warmupIterations: integer("--warmup", defaults.warmupIterations),
                maximumCalibrationBatches: integer("--max-calibration-batches", defaults.maximumCalibrationBatches),
                maximumIterationsPerBatch: integer("--max-iterations", defaults.maximumIterationsPerBatch),
                scheduleSeed: seed("--seed", defaults.scheduleSeed),
                statistics: statistics
            )
        } catch let BenchmarkError.invalidConfiguration(field, value, requirement) {
            throw BenchmarkCommandError("\(Self.option(for: field)) (\(value)) \(requirement)")
        }

        if values["--round-seed"] != nil {
            comparisonSeed = try seed("--round-seed", 0)
        }
        output = values["--output"]
        if overwrite, action != .measure || output == nil {
            throw BenchmarkCommandError("--force requires --output and a full run")
        }
        if let output, output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw BenchmarkCommandError("output path must not be empty")
        }
    }

    private static func option(for field: BenchmarkError.ConfigurationField) -> String {
        switch field {
        case .samples: "--samples"
        case .targetSampleNanoseconds: "--target-ms (converted to nanoseconds)"
        case .batchMultipliers: "batchMultipliers"
        case .warmupIterations: "--warmup"
        case .maximumCalibrationBatches: "--max-calibration-batches"
        case .maximumIterationsPerBatch: "--max-iterations"
        case .resamples: "--resamples"
        case .maximumAttempts: "--bootstrap-attempts"
        case .smokeIterations: "--smoke-iterations"
        }
    }

    func matches(_ name: String) -> Bool {
        filters.isEmpty || filters.contains { name.contains($0) }
    }
}
