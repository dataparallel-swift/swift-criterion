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

import CriterionCommandSupport
import CriterionMemory
import Foundation

/// Invalid command arguments or failed worker protocol.
public struct BenchmarkCommandError: Error, CustomStringConvertible, Sendable {
    public let description: String

    init(_ description: String) {
        self.description = description
    }
}

struct Arguments {
    var help = false
    var list = false
    var filters: [String] = []
    var occurrence: Int?
    var configuration: MemoryConfiguration
    var output: URL?
    var overwrite = false
    var timeout: Int?

    init(_ arguments: [String]) throws {
        var operations = 1
        var warmup = 1
        var index = 0

        func positive(_ value: String, flag: String, zero: Bool = false) throws -> Int {
            guard !value.isEmpty,
                  value.utf8.allSatisfy({ (48 ... 57).contains($0) }),
                  let n = Int(value),
                  (zero ? 0 : 1) <= n,
                  n <= 9_007_199_254_740_991
            else {
                throw BenchmarkCommandError(
                    "\(flag) requires a \(zero ? "nonnegative" : "positive") decimal integer in the JSON-safe range"
                )
            }
            return n
        }

        var seen: Set<String> = []
        while index < arguments.count {
            let flag = CommandOption.canonical(arguments[index])
            index += 1
            guard flag == "--filter" || seen.insert(flag).inserted else {
                throw BenchmarkCommandError("duplicate option: \(flag)")
            }
            switch flag {
            case "--help": help = true
            case "--list": list = true
            case "--force": overwrite = true
            case "--filter", "--occurrence", "--operations", "--warmup", "--timeout", "--output":
                guard index < arguments.count, !CommandOption.isOption(arguments[index]) else {
                    throw BenchmarkCommandError("\(flag) requires a value")
                }
                let value = arguments[index]
                index += 1
                switch flag {
                case "--filter":
                    guard !value.isEmpty else { throw BenchmarkCommandError("--filter requires nonempty text") }
                    filters.append(value)
                case "--occurrence": occurrence = try positive(value, flag: flag)
                case "--operations": operations = try positive(value, flag: flag)
                case "--warmup": warmup = try positive(value, flag: flag, zero: true)
                case "--timeout": timeout = try positive(value, flag: flag)
                default:
                    guard !value.isEmpty else { throw BenchmarkCommandError("--output requires a path") }
                    output = URL(fileURLWithPath: value)
                }
            default: throw BenchmarkCommandError("unknown option: \(flag)")
            }
        }

        if overwrite, output == nil || list {
            throw BenchmarkCommandError("--force requires --output and a full run")
        }
        configuration = try MemoryConfiguration(operations: operations, warmup: warmup)
    }

    func matches(_ descriptor: MemoryBenchmarkDescriptor) -> Bool {
        (filters.isEmpty || filters.contains { descriptor.name.contains($0) })
            && (occurrence == nil || occurrence == descriptor.occurrence)
    }
}
