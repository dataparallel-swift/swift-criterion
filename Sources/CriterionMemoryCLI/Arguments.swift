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
import CriterionCommandSupport

/// Invalid command arguments or failed worker protocol.
public struct BenchmarkCommandError: Error, CustomStringConvertible, Sendable {
    public let description: String

    let diagnostic: CommandArgumentDiagnostic?

    init(_ description: String) {
        self.description = description
        diagnostic = nil
    }

    init(_ diagnostic: CommandArgumentDiagnostic) {
        description = diagnostic.message
        self.diagnostic = diagnostic
    }
}

struct Arguments: ParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: EmbeddedCommandName.current ?? "memory-benchmarks",
            abstract: "Measure allocation traffic and peak RSS in separate fresh workers.",
            discussion: """
            Workers run sequentially, each in a fresh process. Failure, including a worker
            exceeding --timeout, stops scheduling, exits nonzero and preserves completed
            evidence as an incomplete document.
            Allocation totals include output destruction and all observed process threads.
            Peak RSS includes startup, setup and warmup of the clean RSS worker and
            is read before teardown. Both workers use the same workload and counts.
            Tracked usable heap is unavailable on macOS.
            """
        )
    }

    @Flag(help: "List selected occurrences without setup.")
    var list = false

    @Option(name: .customLong("filter"), help: "Select literal name substrings (repeat for OR).")
    var filters: [String] = []

    @Option(help: "Select a one-based suite occurrence, independent of filters.", transform: parseCount)
    var occurrence: Int?

    @Option(help: "Complete operations per worker (default: 1).", transform: parseCount)
    var operations: Int?

    @Option(help: "Operations before collection (default: 1, 0 disables).", transform: parseCount)
    var warmup: Int?

    @Option(help: "Terminate a worker after this many seconds (default: no limit).", transform: parseCount)
    var timeout: Int?

    @Option(
        help: "Matching timing executable for RSS (default: sibling TimingBenchmarks).",
        completion: .file()
    )
    var rssExecutable: String?

    @Flag(name: "-f --force", help: "Atomically replace complete JSON (requires --output).")
    var overwrite = false

    @Option(name: .shortAndLong, help: "Publish memory JSON. Preflight checks for a new destination by default.")
    var output: String?

    private(set) var memoryConfiguration = MemoryConfiguration.standard

    mutating func validate() throws {
        guard !filters.contains("") else { throw ValidationError("--filter requires nonempty text.") }
        guard occurrence != 0 else { throw ValidationError("--occurrence must be positive.") }
        guard operations != 0 else { throw ValidationError("--operations must be positive.") }
        guard timeout != 0 else { throw ValidationError("--timeout must be positive.") }
        guard output != "" else { throw ValidationError("--output requires a path.") }
        if overwrite, output == nil || list {
            throw ValidationError("--force requires --output and a full run.")
        }
        let defaults = MemoryConfiguration.standard
        memoryConfiguration = try MemoryConfiguration(
            operations: operations ?? defaults.operations,
            warmup: warmup ?? defaults.warmup
        )
    }

    private static func parseCount(_ value: String) throws -> Int {
        guard value.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              let count = Int(value), count <= 9_007_199_254_740_991
        else {
            throw ValidationError("Expected a decimal count in 0...(2^53 - 1).")
        }
        return count
    }

    func matches(_ descriptor: MemoryBenchmarkDescriptor) -> Bool {
        (filters.isEmpty || filters.contains { descriptor.name.contains($0) })
            && (occurrence == nil || occurrence == descriptor.occurrence)
    }
}
