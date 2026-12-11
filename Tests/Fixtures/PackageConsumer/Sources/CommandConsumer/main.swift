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

/// Blocks SIGUSR1 before `main`, which workers must preserve as an in-process run does.
let blockUserSignal = ProcessInfo.processInfo.environment["CRITERION_BLOCK_SIGUSR1"] == "1"
if blockUserSignal {
    var signals = sigset_t()
    sigemptyset(&signals)
    sigaddset(&signals, SIGUSR1)
    pthread_sigmask(SIG_BLOCK, &signals, nil)
}

enum DeliberateFailure: Error { case rejected, suiteFactory }
let forbidSetup = ProcessInfo.processInfo.environment["CRITERION_FORBID_SETUP"] == "1"
let fail = ProcessInfo.processInfo.environment["CRITERION_FAIL"] == "1"
let failLater = ProcessInfo.processInfo.environment["CRITERION_FAIL_LATER"] == "1"
let changeManifest = ProcessInfo.processInfo.environment["CRITERION_CHANGE_MANIFEST"] == "1"
    && CommandLine.arguments.dropFirst().first == "--criterion-timing-worker"
let terminateWorker = ProcessInfo.processInfo.environment["CRITERION_TERMINATE_WORKER"] == "1"
let waitReady = ProcessInfo.processInfo.environment["CRITERION_WAIT_READY"]
let replacement = ProcessInfo.processInfo.environment["CRITERION_REPLACEMENT_EXECUTABLE"]
let first = Benchmark(changeManifest ? "changed" : "first", setup: {
    precondition(!forbidSetup, "setup must not run")
    if let path = ProcessInfo.processInfo.environment["CRITERION_OCCUPY_OUTPUT"] {
        try Data("existing content".utf8).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
    if blockUserSignal {
        // Stays pending while blocked; delivery would end the process.
        kill(getpid(), SIGUSR1)
    }
    return 7
}, teardown: { _ in
    if let replacement {
        precondition(rename(replacement, CommandLine.arguments[0]) == 0, "could not replace the executable")
    }
}) { value throws(DeliberateFailure) in
    if fail {
        throw .rejected
    }
    return value + 1
}

let later = Benchmark("later", setup: {
    precondition(!forbidSetup, "setup must not run")
    if fail || replacement != nil {
        print("LATER_CASE_STARTED")
    }
    if terminateWorker {
        // A process-directed signal to this worker alone, as from kill(1). A blocked
        // signal would stay pending and let the worker finish.
        kill(getpid(), SIGTERM)
        sleep(2)
    }
    return 10
}) { value throws(DeliberateFailure) in
    if let waitReady {
        let marker = "\(getpid())\n\(CommandLine.arguments[2])"
        try! Data(marker.utf8).write(to: URL(fileURLWithPath: waitReady), options: .atomic)
        sleep(10)
        throw .rejected
    }
    if failLater { throw .rejected }
    return value + 1
}

let gpu = Benchmark.unsupported("gpu", reason: "fixture has no backend")
let suspending = Benchmark("first", description: "suspending contender") {
    await Task.yield()
    return 8
}

let comparisons: [BenchmarkComparison] = if ProcessInfo.processInfo.environment["CRITERION_COMPARISONS"] == "1" {
    [
        .init("mixed", description: "fixture comparison", baseline: first, contenders: [gpu, later, suspending]),
        .init("unavailable", baseline: gpu, contenders: [gpu]),
    ]
} else {
    []
}

let suite = try BenchmarkSuite(benchmarks: [first, later, gpu], comparisons: comparisons)

/// Swift 6.2 can emit two isolated parameters for the async benchmark's setup
/// closure when it captures an isolated actor. The fixture uses a plain actor
/// reference to verify placement.
func contextSuite(expectedActor: (any Actor)?) throws -> BenchmarkSuite {
    func checkContext() {
        if let expectedActor {
            expectedActor.preconditionIsolated()
        } else {
            precondition(!Thread.isMainThread)
        }
    }
    func setup(_ label: String) -> Int {
        checkContext()
        #if os(Linux)
            let thread = try! FileManager.default.destinationOfSymbolicLink(atPath: "/proc/thread-self")
            let ids = thread.split(separator: "/")
            let main = ids.first == ids.last
        #else
            let main = pthread_main_np() != 0
        #endif
        FileHandle.standardError.write(Data("\(label) setup OS thread: \(main ? "main" : "secondary")\n".utf8))
        return 7
    }
    return try BenchmarkSuite(benchmarks: [
        Benchmark("suspending", setup: { setup("async") }) { input in
            checkContext()
            await Task.yield()
            checkContext()
            return input
        },
        Benchmark("sync", description: "first occurrence", setup: { setup("first") }) { input in
            checkContext()
            return input + 1
        },
        Benchmark("sync", description: "second occurrence", setup: { setup("second") }) { input in
            checkContext()
            return input + 2
        },
    ])
}

@concurrent func runConcurrentContext() async throws {
    try await BenchmarkCommand.main(contextSuite(expectedActor: nil), isolation: nil)
}

switch ProcessInfo.processInfo.environment["CRITERION_CONTEXT"] {
case "main": try await BenchmarkCommand.main(contextSuite(expectedActor: MainActor.shared))
case "concurrent": try await runConcurrentContext()
default:
    await BenchmarkCommand.main({
        if ProcessInfo.processInfo.environment["CRITERION_FAIL_WORKER_FACTORY"] == "1",
           CommandLine.arguments.dropFirst().first == "--criterion-timing-worker"
        {
            throw DeliberateFailure.suiteFactory
        }
        return suite
    }, metadata: .init(toolchain: .buildCompiler))
}
if ProcessInfo.processInfo.environment["CRITERION_AFTER_MAIN"] == "1" {
    print("code after main")
}
