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

import ArgumentParser
import Criterion
import Foundation

struct BenchmarkArguments: ParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: EmbeddedCommandName.current ?? "benchmarks",
            abstract: "Measure benchmark timing and memory in separate workers.",
            discussion: """
            Run timing and memory by default. Save both in one JSON file with -o PATH.
            Use --only-timing or --only-memory to collect one kind of evidence.
            Use --list to preview the selection or --smoke for a quick execution check.

            A filter matching a comparison member selects the whole group for timing
            and combined runs. On Linux, memory requires libCriterionMemoryInterposer.so
            beside the executable.
            """
        )
    }

    enum View {
        case compact
        case detailed
    }

    enum DiagnosticProfile: String, CaseIterable, ExpressibleByArgument {
        case resources
        case hardware
        case cache
        case branches

        var evidence: BenchmarkDiagnosticProfile {
            switch self {
            case .resources: .resources
            case .hardware: .hardware
            case .cache: .cache
            case .branches: .branches
            }
        }
    }

    enum Mode {
        case both
        case timing
        case memory
        case diagnostics
    }

    @Flag(help: "Measure timing only.")
    private var onlyTiming = false

    @Flag(help: "Measure allocation traffic and peak RSS only.")
    private var onlyMemory = false

    @Option(help: "Run a separate fixed-operation diagnostic pass. Repeat to collect multiple profiles.")
    var diagnostics: [DiagnosticProfile] = []

    @Flag(help: "List selected names without setup.")
    var list = false

    @Option(name: .customLong("filter"), help: "Select literal name substrings (repeat for OR).")
    var filters: [String] = []

    @Flag(help: "Collect the full timing run in the invoking process.")
    var inProcess = false

    @Flag(help: "Record CPU constraints and system conditions around timing collection.")
    var observeEnvironment = false

    @Option(help: "Fresh timing passes over the selected cases (default: 1).", transform: parseCount)
    var workerRepetitions: Int?

    @Flag(help: "Show aligned timing rows (default).")
    var compact = false

    @Flag(help: "Show timing, fit, batch distribution and collection details.")
    var detailed = false

    @Flag(help: "Execute without timing or statistical analysis.")
    var smoke = false

    @Option(help: "Operations per smoke case (default: 1).")
    var smokeIterations: Int?

    @Option(help: "Statistical batches per case (default: 40, minimum: 5).")
    var samples: Int?

    @Option(help: "Calibration threshold in milliseconds for the largest batch (default: 100).")
    var targetMs: Double?

    @Option(help: "Unmeasured warmup operations for each pass (default: 1).")
    var warmup: Int?

    @Option(help: "Bootstrap draws (default: 2000).")
    var resamples: Int?

    @Option(help: "Maximum slope-bootstrap attempts.")
    var bootstrapAttempts: Int?

    @Option(help: "Multiplier schedule seed (decimal or 0x hexadecimal UInt64).", transform: parseSeed)
    var seed: UInt64?

    @Option(help: "Bootstrap seed (decimal or 0x hexadecimal UInt64).", transform: parseSeed)
    var bootstrapSeed: UInt64?

    @Option(help: "Member-order seed (decimal or 0x hexadecimal UInt64).", transform: parseSeed)
    var roundSeed: UInt64?

    @Option(help: "Hard operation count per batch.")
    var maxIterations: Int?

    @Option(help: "Calibration batch budget.")
    var maxCalibrationBatches: Int?

    @Option(help: "Select one occurrence for memory-only or diagnostics.", transform: parseCount)
    var occurrence: Int?

    @Option(help: "Operations per memory or diagnostic worker (default: 1).", transform: parseCount)
    var operations: Int?

    @Option(help: "Timeout in seconds for memory or diagnostic workers.", transform: parseCount)
    var timeout: Int?

    @Flag(name: "-f --force", help: "Atomically replace result JSON (requires --output).")
    var overwrite = false

    @Option(name: .shortAndLong, help: "Write result JSON. By default, the destination must be new.")
    var output: String?

    var view: View {
        detailed ? .detailed : .compact
    }

    var mode: Mode {
        if !diagnostics.isEmpty { return .diagnostics }
        if onlyTiming { return .timing }
        if onlyMemory { return .memory }
        return .both
    }

    private(set) var benchmarkConfiguration = BenchmarkConfiguration.standard
    private(set) var memoryConfiguration = MemoryConfiguration.standard

    init() {}

    mutating func validate() throws {
        guard !onlyTiming || !onlyMemory else { throw ValidationError("Choose one of --only-timing and --only-memory.") }
        guard !list || !smoke else { throw ValidationError("Choose one of --list and --smoke.") }
        guard !onlyMemory || !smoke else { throw ValidationError("--smoke requires timing selection.") }
        guard !compact || !detailed else { throw ValidationError("Choose one of --compact and --detailed.") }
        guard !filters.contains("") else { throw ValidationError("--filter must not be empty.") }
        guard occurrence == nil || onlyMemory || !diagnostics.isEmpty else {
            throw ValidationError("--occurrence requires --only-memory or --diagnostics.")
        }
        guard occurrence != 0 else { throw ValidationError("--occurrence must be positive.") }
        guard operations != 0 else { throw ValidationError("--operations must be positive.") }
        guard timeout != 0 else { throw ValidationError("--timeout must be positive.") }
        if observeEnvironment, onlyMemory || list || smoke {
            throw ValidationError("--observe-environment requires a full timing run.")
        }
        if let workerRepetitions {
            guard workerRepetitions > 0 else { throw ValidationError("--worker-repetitions must be positive.") }
            guard !inProcess, !onlyMemory, !list, !smoke else {
                throw ValidationError("--worker-repetitions requires a full timing run in fresh workers.")
            }
        }
        let timingConfigurationSpecified = samples != nil || targetMs != nil || resamples != nil
            || bootstrapAttempts != nil || seed != nil || bootstrapSeed != nil || roundSeed != nil
            || maxIterations != nil || maxCalibrationBatches != nil
        if !diagnostics.isEmpty {
            guard Set(diagnostics).count == diagnostics.count else {
                throw ValidationError("--diagnostics profiles must be distinct.")
            }
            guard !onlyMemory, !onlyTiming, !smoke, !observeEnvironment, workerRepetitions == nil,
                  !timingConfigurationSpecified, !inProcess, !compact, !detailed
            else {
                throw ValidationError("--diagnostics requires a separate run with fixed-operation options.")
            }
        }
        if onlyMemory, timingConfigurationSpecified || inProcess || compact || detailed {
            throw ValidationError("Timing options require timing selection.")
        }
        if onlyTiming, operations != nil || timeout != nil {
            throw ValidationError("Memory options require memory selection.")
        }
        if let smokeIterations {
            guard smoke else { throw ValidationError("--smoke-iterations requires --smoke.") }
            guard (1 ... ((1 << 53) - 1)).contains(smokeIterations) else {
                throw ValidationError("--smoke-iterations (\(smokeIterations)) must be in 1...(2^53 - 1).")
            }
        }
        if overwrite, list || smoke || output == nil {
            throw ValidationError("--force requires --output and a full run.")
        }
        if let output, output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--output requires a nonblank path.")
        }
        if inProcess, list || smoke {
            throw ValidationError("--in-process requires a full timing run.")
        }
        if list || smoke {
            guard !timingConfigurationSpecified,
                  warmup == nil,
                  operations == nil,
                  timeout == nil,
                  output == nil
            else {
                throw ValidationError("Measurement and output options require a full run.")
            }
            return
        }
        if !onlyMemory, diagnostics.isEmpty {
            benchmarkConfiguration = try makeConfiguration()
        }
        if !onlyTiming {
            let defaults = MemoryConfiguration.standard
            do {
                memoryConfiguration = try MemoryConfiguration(
                    operations: operations ?? defaults.operations,
                    warmup: warmup ?? defaults.warmup
                )
            } catch {
                throw ValidationError(String(describing: error))
            }
        }
    }

    private func makeConfiguration() throws -> BenchmarkConfiguration {
        let defaults = BenchmarkConfiguration.standard
        var target = defaults.targetSampleNanoseconds
        if let targetMs {
            let nanoseconds = targetMs * 1_000_000
            guard nanoseconds >= 1, nanoseconds < Double(UInt64.max) else {
                throw ValidationError(
                    "--target-ms (\(targetMs)) must represent at least one nanosecond and fit in UInt64."
                )
            }
            target = UInt64(nanoseconds)
        }
        let resamples = resamples ?? defaults.statistics.resamples
        let (attempts, overflow) = resamples.multipliedReportingOverflow(by: 10)
        guard !overflow else {
            throw ValidationError("--resamples (\(resamples)) overflows the default bootstrap attempt budget.")
        }
        do {
            let statistics = try StatisticsConfiguration(
                resamples: resamples,
                maximumAttempts: bootstrapAttempts ?? max(defaults.statistics.maximumAttempts, attempts),
                seed: bootstrapSeed ?? defaults.statistics.seed
            )
            return try .init(
                samples: samples ?? defaults.samples,
                targetSampleNanoseconds: target,
                batchMultipliers: defaults.batchMultipliers,
                warmupIterations: warmup ?? defaults.warmupIterations,
                maximumCalibrationBatches: maxCalibrationBatches ?? defaults.maximumCalibrationBatches,
                maximumIterationsPerBatch: maxIterations ?? defaults.maximumIterationsPerBatch,
                scheduleSeed: seed ?? defaults.scheduleSeed,
                statistics: statistics
            )
        } catch let BenchmarkError.invalidConfiguration(field, value, requirement) {
            throw ValidationError("\(Self.option(for: field)) (\(value)) \(requirement)")
        }
    }

    private static func parseSeed(_ value: String) throws -> UInt64 {
        let hexadecimal = value.hasPrefix("0x") || value.hasPrefix("0X")
        let digits = hexadecimal ? String(value.dropFirst(2)) : value
        let alphabet = hexadecimal ? "0123456789abcdefABCDEF" : "0123456789"
        guard digits.utf8.allSatisfy({ alphabet.utf8.contains($0) }),
              let seed = UInt64(digits, radix: hexadecimal ? 16 : 10)
        else {
            throw ValidationError("Expected a decimal or 0x hexadecimal UInt64.")
        }
        return seed
    }

    private static func parseCount(_ value: String) throws -> Int {
        guard value.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              let count = Int(value), count <= 9_007_199_254_740_991
        else {
            throw ValidationError("Expected a decimal count in 0...(2^53 - 1).")
        }
        return count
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
