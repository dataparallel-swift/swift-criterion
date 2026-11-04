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
import CriterionCLI
import Foundation

enum DeliberateFailure: Error { case rejected }
let contract = try BenchmarkContract(workloadID: "int", operation: "one addition", execution: .synchronous, mutationScope: .immutable)
let forbidSetup = ProcessInfo.processInfo.environment["CRITERION_FORBID_SETUP"] == "1"
let fail = ProcessInfo.processInfo.environment["CRITERION_FAIL"] == "1"
let first = Benchmark("first", setup: {
    precondition(!forbidSetup, "setup must not run")
    return 7
}) { value throws(DeliberateFailure) in
    if fail {
        throw .rejected
    }
    return value + 1
}

let later = Benchmark("later", setup: {
    precondition(!forbidSetup, "setup must not run")
    if fail {
        print("LATER_CASE_STARTED")
    }
    return 10
}) { $0 + 1 }
let suite = try BenchmarkSuite(cases: [
    .init(first, contract: contract), .init(later, contract: contract),
    .init(unsupported: "gpu", contract: contract, reason: "fixture has no backend"),
])
await BenchmarkCommand.main(suite)
