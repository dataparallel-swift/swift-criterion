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

package struct BenchmarkArguments: ParsableCommand {
    package static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: EmbeddedCommandName.current ?? "benchmarks",
            abstract: "Measure benchmark timing and memory in separate workers.",
            discussion: """
            By default, run timing first, then allocation and peak RSS. Use
            --only-timing or --only-memory for a standalone result instead.
            On Linux, memory uses the allocator library beside the executable.

            Calibration can overshoot the threshold or stop below it at a configured limit.
            Sample durations and total run time are not bounded by --target-ms.

            Timing runs use one fresh process per independent measurement or
            matched comparison. If any comparison member is unsupported, each supported
            member is measured independently. A filter that matches any comparison member
            selects the whole comparison. Use --in-process under a debugger or profiler
            that ignores child processes.

            Completed results stream once to stdout. Running status and DEBUG warnings
            use stderr. Comparison results arrive together after the group completes.

            Choose one of --compact and --detailed. These affect only human-readable
            timing output. Detailed percentiles describe batch averages, not individual
            invocation latencies.

            Memory uses fixed operation counts. Allocation traffic includes output
            destruction. Peak RSS includes startup, setup and warmup and is read
            in a separate clean worker before teardown.

            Publication failure exits nonzero. Complete JSON is saved to a recovery file
            in the system temporary directory, or printed to stderr if recovery fails.
            """
        )
    }

    package enum View {
        case compact
        case detailed
    }

    package enum Mode {
        case both
        case timing
        case memory
    }

    @Flag(help: "Measure timing only.")
    private var onlyTiming = false

    @Flag(help: "Measure allocation traffic and peak RSS only.")
    private var onlyMemory = false

    @Flag(help: "List selected names without setup.")
    package var list = false

    @Option(name: .customLong("filter"), help: "Select literal name substrings (repeat for OR).")
    var filters: [String] = []

    @Flag(help: "Collect the full timing run in the invoking process.")
    package var inProcess = false

    @Flag(help: "Show aligned timing rows (default).")
    var compact = false

    @Flag(help: "Show timing, fit, batch distribution and collection details.")
    var detailed = false

    @Flag(help: "Execute without timing or statistical analysis.")
    package var smoke = false

    @Option(help: "Operations per smoke case (default: 1).")
    package var smokeIterations: Int?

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
    package var roundSeed: UInt64?

    @Option(help: "Hard operation count per batch.")
    var maxIterations: Int?

    @Option(help: "Calibration batch budget.")
    var maxCalibrationBatches: Int?

    @Option(help: "Select one suite occurrence (requires --only-memory).", transform: parseCount)
    package var occurrence: Int?

    @Option(help: "Complete operations per memory worker (default: 1).", transform: parseCount)
    var operations: Int?

    @Option(help: "Terminate a memory worker after this many seconds (default: no limit).", transform: parseCount)
    package var timeout: Int?

    @Flag(name: "-f --force", help: "Atomically replace result JSON (requires --output).")
    package var overwrite = false

    @Option(name: .shortAndLong, help: "Publish JSON on success. Preflight checks for a new destination by default.")
    package var output: String?

    package var view: View {
        detailed ? .detailed : .compact
    }

    package var mode: Mode {
        if onlyTiming { return .timing }
        if onlyMemory { return .memory }
        return .both
    }

    package private(set) var benchmarkConfiguration = BenchmarkConfiguration.standard
    package private(set) var memoryConfiguration = MemoryConfiguration.standard

    package init() {}

    package mutating func validate() throws {
        guard !onlyTiming || !onlyMemory else { throw ValidationError("Choose one of --only-timing and --only-memory.") }
        guard !list || !smoke else { throw ValidationError("Choose one of --list and --smoke.") }
        guard !onlyMemory || !smoke else { throw ValidationError("--smoke requires timing selection.") }
        guard !compact || !detailed else { throw ValidationError("Choose one of --compact and --detailed.") }
        guard !filters.contains("") else { throw ValidationError("--filter must not be empty.") }
        guard occurrence == nil || onlyMemory else { throw ValidationError("--occurrence requires --only-memory.") }
        guard occurrence != 0 else { throw ValidationError("--occurrence must be positive.") }
        guard operations != 0 else { throw ValidationError("--operations must be positive.") }
        guard timeout != 0 else { throw ValidationError("--timeout must be positive.") }
        let timingConfigurationSpecified = samples != nil || targetMs != nil || resamples != nil
            || bootstrapAttempts != nil || seed != nil || bootstrapSeed != nil || roundSeed != nil
            || maxIterations != nil || maxCalibrationBatches != nil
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
        if !onlyMemory {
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

    package func matches(_ name: String) -> Bool {
        filters.isEmpty || filters.contains { name.contains($0) }
    }
}
