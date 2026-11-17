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
import CriterionTimingCLI
import Foundation

#if os(Linux)
    import Glibc
#else
    import Darwin
#endif

// Permission checks must also exercise an unprivileged process when Linux tests
// run as container root. This affects only the explicit test-fixture mode.
if ProcessInfo.processInfo.environment["CRITERION_UNPRIVILEGED"] == "1", geteuid() == 0 {
    precondition(setgid(65534) == 0 && setuid(65534) == 0)
}

enum DeliberateFailure: Error { case rejected }
let forbidSetup = ProcessInfo.processInfo.environment["CRITERION_FORBID_SETUP"] == "1"
let fail = ProcessInfo.processInfo.environment["CRITERION_FAIL"] == "1"
let first = Benchmark("first", setup: {
    precondition(!forbidSetup, "setup must not run")
    if let path = ProcessInfo.processInfo.environment["CRITERION_OCCUPY_OUTPUT"] {
        try Data("existing content".utf8).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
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
let suite = try BenchmarkSuite(benchmarks: [
    first,
    later,
    .unsupported("gpu", reason: "fixture has no backend"),
])
await BenchmarkCommand.main(suite)
