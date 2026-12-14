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

import CMemoryFixture
import Criterion
import Dispatch
import Foundation

package struct CheckFailure: Error {
    let message: String

    package init(message: String) {
        self.message = message
    }
}

package func check(_ value: Bool, _ message: String) throws {
    if !value {
        throw CheckFailure(message: message)
    }
}

package enum Expected: Error, CustomStringConvertible {
    case operation
    case teardown
    case blank
    case suiteFactory

    package var description: String {
        switch self {
        case .operation: "operation"
        case .teardown: "teardown"
        case .blank: ""
        case .suiteFactory: "RSS suite factory failed"
        }
    }
}

package final class Output {
    package init() {}
    deinit { _ = memory_fixture_allocate(333) }
}

func setup(_ name: String) throws -> UnsafeMutableRawPointer {
    if let path = ProcessInfo.processInfo.environment["MEMORY_SETUP_LOG"] {
        let line = "\(name)\n"
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(line.utf8))
    }
    if name == "allocate", let path = ProcessInfo.processInfo.environment["MEMORY_OCCUPY_OUTPUT"] {
        try Data("occupied".utf8).write(to: URL(fileURLWithPath: path))
    }
    return memory_fixture_retain(8192)
}

private final class DiagnosticScope {
    var operations = 0
}

private struct ProfileInputGenerator {
    private var state: UInt64 = 0x8CAD_EF93_3541_6F07

    mutating func next() -> UInt64 {
        state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
        return state
    }
}

private func cacheLinks(nodes: Int) -> [UInt32] {
    var random = ProfileInputGenerator()
    var order = Array(0 ..< nodes)
    for index in order.indices.dropFirst().reversed() {
        order.swapAt(index, Int((random.next() >> 32) % UInt64(index + 1)))
    }
    let stride = 32 // 128 bytes between nodes.
    var links = Array(repeating: UInt32(0), count: nodes * stride)
    for index in order.indices {
        links[order[index] * stride] = UInt32(order[(index + 1) % nodes] * stride)
    }
    return links
}

private func hardwareProfileCanaries() throws -> BenchmarkSuite {
    let choiceCount = 1 << 20
    return try BenchmarkSuite(benchmarks: [
        Benchmark("cache-compact", setup: { cacheLinks(nodes: 64) }) { links in
            links.withUnsafeBufferPointer { memory_fixture_chase($0.baseAddress!, 2_000_000) }
        },
        Benchmark("cache-scattered", setup: { cacheLinks(nodes: 16384) }) { links in
            links.withUnsafeBufferPointer { memory_fixture_chase($0.baseAddress!, 2_000_000) }
        },
        Benchmark("branches-predictable", setup: { Array(repeating: UInt8(1), count: choiceCount) }) { choices in
            choices.withUnsafeBufferPointer { memory_fixture_branches($0.baseAddress!, $0.count) }
        },
        Benchmark("branches-unpredictable", setup: {
            var random = ProfileInputGenerator()
            return (0 ..< choiceCount).map { _ in UInt8(random.next() >> 63) }
        }) { choices in
            choices.withUnsafeBufferPointer { memory_fixture_branches($0.baseAddress!, $0.count) }
        },
    ])
}

private func reuseDiagnosticWorkerResult(_ source: String, request: URL) throws -> Never {
    struct ResultPath: Decodable {
        let resultURL: URL
    }

    let path = request.deletingLastPathComponent().appendingPathComponent(source)
    guard var response = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any],
          var observation = response["evidence"] as? [String: Any]
    else { throw CheckFailure(message: "expected a previous diagnostic worker response") }

    // Adapt the resources response to a hardware profile while keeping its worker identity.
    observation["hardware"] = ["unavailableReason": "fixture"]
    response["evidence"] = observation
    let destination = try JSONDecoder().decode(ResultPath.self, from: Data(contentsOf: request))
    try JSONSerialization.data(withJSONObject: response).write(to: destination.resultURL)
    exit(0)
}

package func definitions() throws -> BenchmarkSuite {
    // Read the environment outside operations: building it allocates during collection.
    let environment = ProcessInfo.processInfo.environment
    let isRSS = CommandLine.arguments.dropFirst().first == "--criterion-rss-worker"
    let isTiming = CommandLine.arguments.dropFirst().first == "--criterion-timing-worker"
    let requestPath = CommandLine.arguments.last!
    if isRSS, environment["MEMORY_FAIL_RSS_FACTORY"] == "1" {
        throw Expected.suiteFactory
    }
    if isTiming {
        let request = URL(fileURLWithPath: requestPath).lastPathComponent
        if request == environment["TIMING_FAIL_REQUEST"] {
            throw Expected.operation
        }
        if request == environment["TIMING_WAIT_REQUEST"], let path = environment["TIMING_WAIT_READY"] {
            path.withCString { ready in requestPath.withCString { memory_fixture_wait(ready, $0) } }
        }
    }
    let isDiagnostic = CommandLine.arguments.dropFirst().first == "--criterion-diagnostic-worker"
    if isDiagnostic {
        let request = URL(fileURLWithPath: requestPath)
        let name = request.lastPathComponent
        if name == environment["DIAGNOSTIC_FAIL_REQUEST"] {
            throw Expected.operation
        }
        if name == environment["DIAGNOSTIC_WAIT_REQUEST"] {
            Thread.sleep(forTimeInterval: 30)
        }
        if name == environment["DIAGNOSTIC_REUSE_REQUEST"], let source = environment["DIAGNOSTIC_REUSE_FROM"] {
            try reuseDiagnosticWorkerResult(source, request: request)
        }
    }
    if isRSS || isTiming || isDiagnostic {
        try check(memory_fixture_has_plain_allocator() == 1, "clean worker interposes on allocator entry points")
    }
    if environment["MEMORY_CHECK_PRELOAD_ENVIRONMENT"] != nil {
        try check(environment["LD_PRELOAD"] == nil, "allocator preload escaped into the benchmark environment")
    }
    if environment["HARDWARE_PROFILE_CANARY"] == "1" {
        return try hardwareProfileCanaries()
    }
    if environment["HARDWARE_CANARY"] == "1" {
        return try BenchmarkSuite(benchmarks: [
            Benchmark("hardware-serial") { memory_fixture_instructions(64_000_000) },
            Benchmark("hardware-dispatch") {
                DispatchQueue.concurrentPerform(iterations: 4) { _ in
                    let value = memory_fixture_instructions(16_000_000)
                    if value == 0 { fatalError("unexpected digest") }
                }
            },
            Benchmark("hardware-async") {
                await withTaskGroup(of: UInt64.self) { group in
                    for _ in 0 ..< 4 {
                        group.addTask {
                            let first = memory_fixture_instructions(8_000_000)
                            await Task.yield()
                            return first &+ memory_fixture_instructions(8_000_000)
                        }
                    }
                    var digest: UInt64 = 0
                    for await result in group {
                        digest &+= result
                    }
                    return digest
                }
            },
            Benchmark("hardware-child") {
                let child = Process()
                child.executableURL = Bundle.main.executableURL!
                child.arguments = ["--diagnostic-child"]
                try child.run()
                child.waitUntilExit()
                try check(child.terminationStatus == 0, "diagnostic child failed")
            },
        ])
    }
    if environment["DIAGNOSTIC_CANARY"] == "1" {
        return try BenchmarkSuite(benchmarks: [
            Benchmark("diagnostic-scope", setup: {
                _ = memory_fixture_touch_pages(4096)
                return DiagnosticScope()
            }, teardown: { state in
                _ = memory_fixture_touch_pages(4096)
                try check(state.operations == 3, "diagnostic scope expected one warmup and two operations")
            }) { state in
                state.operations += 1
                return memory_fixture_touch_pages(state.operations == 1 ? 4096 : 256)
            },
            Benchmark("diagnostic-parallel") {
                await withTaskGroup(of: UInt64.self) { group in
                    for _ in 0 ..< 4 {
                        group.addTask { memory_fixture_burn_cpu() }
                    }
                    var digest: UInt64 = 0
                    for await result in group {
                        digest &+= result
                    }
                    return digest
                }
            },
            Benchmark("diagnostic-empty") { 1 },
            .unsupported("diagnostic-unsupported", reason: "fixture unavailable"),
        ])
    }
    if let pass = environment["TIMING_DISTURB_PASS"] {
        let disturbed = isTiming && URL(fileURLWithPath: CommandLine.arguments.last!).lastPathComponent
            .hasPrefix("\(pass).")
        let fail = disturbed && environment["TIMING_FAIL_DISTURBED_PASS"] != nil
        let benchmark = Benchmark("worker-delay", setup: {
            if fail { throw Expected.operation }
            return disturbed ? Duration.milliseconds(8) : .milliseconds(2)
        }) { delay in
            let clock = ContinuousClock()
            let deadline = clock.now + delay
            while clock.now < deadline {}
        }
        return try BenchmarkSuite(benchmarks: [benchmark])
    }
    if let path = environment["MEMORY_RSS_TEARDOWN_LOG"] {
        if isRSS {
            let earlier = memory_fixture_retain(96 * 1024 * 1024)
            memory_fixture_free(earlier)
        }
        let benchmark = Benchmark(
            "rss-boundary",
            setup: { memory_fixture_retain(32 * 1024 * 1024) },
            teardown: { pointer in
                defer { memory_fixture_free(pointer) }
                if isRSS {
                    let larger = memory_fixture_retain(128 * 1024 * 1024)
                    defer { memory_fixture_free(larger) }
                    try Data(String(memory_fixture_rss()).utf8).write(to: URL(fileURLWithPath: path))
                }
            },
            operation: { _ in
                let transient = memory_fixture_retain(16 * 1024 * 1024)
                memory_fixture_free(transient)
            }
        )
        return try BenchmarkSuite(benchmarks: [benchmark])
    }
    if let path = environment["MEMORY_CAPACITY_TEARDOWN_LOG"] {
        let benchmark = Benchmark("ledger-capacity", teardown: {
            try Data("teardown".utf8).write(to: URL(fileURLWithPath: path))
        }) {
            memory_fixture_exhaust_capacity()
        }
        return try BenchmarkSuite(benchmarks: [benchmark])
    }

    let libraryReplacement = environment["MEMORY_REPLACE_ALLOCATOR"]
    let waitReady = isRSS == (environment["MEMORY_WAIT_RSS"] != nil) ? environment["MEMORY_WAIT_READY"] : nil
    let blank = ProcessInfo.processInfo.environment["MEMORY_BLANK_FAILURE"] != nil
    let replacement = isRSS == (environment["MEMORY_REPLACE_RSS"] != nil)
        ? environment["MEMORY_REPLACEMENT_EXECUTABLE"] : nil
    let trace = environment["MEMORY_LIFECYCLE_LOG"]
    let failRSS = isRSS && environment["MEMORY_FAIL_RSS"] != nil
    func event(_ name: String) {
        if let trace {
            name.withCString { event in
                trace.withCString { memory_fixture_record($0, event) }
            }
        }
    }
    let changed = (environment["MEMORY_CHANGE_MANIFEST"] != nil
        && CommandLine.arguments.contains("--criterion-memory-worker"))
        || (environment["MEMORY_CHANGE_RSS_MANIFEST"] != nil && isRSS)
        || (environment["TIMING_CHANGE_WORKLOAD"] != nil
            && CommandLine.arguments.contains("--criterion-timing-worker"))
    let allocate = Benchmark(
        "allocate",
        comparisonKey: "fixture.allocate",
        workload: .init(
            elementsPerOperation: 16,
            logicalBytesPerOperation: 128,
            settings: ["scratch": changed ? "allocated" : "reused"]
        ),
        setup: {
            event("setup")
            return try setup("allocate")
        },
        teardown: {
            event("teardown")
            memory_fixture_free($0)
        }
    ) { _ in
        event("operation")
        return memory_fixture_allocate(128)
    }
    let asynchronous = Benchmark(
        "async",
        comparisonKey: "fixture.async",
        workload: .init(settings: ["executor": "caller"]),
        setup: {
            event("setup")
            return try setup("async")
        },
        teardown: {
            event("teardown")
            memory_fixture_free($0)
            if failRSS { throw Expected.teardown }
            if let replacement {
                try check(rename(replacement, CommandLine.arguments[0]) == 0, "could not replace the executable")
            }
            if let libraryReplacement, !isRSS {
                let request = try Data(contentsOf: URL(fileURLWithPath: requestPath))
                let payload = try JSONSerialization.jsonObject(with: request) as? [String: Any]
                guard let library = payload?["allocatorPath"] as? String else {
                    throw CheckFailure(message: "allocation request did not record its library")
                }
                try check(rename(libraryReplacement, library) == 0, "could not replace the allocator library")
            }
        }
    ) { _ async in
        event("operation")
        if let path = waitReady {
            path.withCString { ready in requestPath.withCString { memory_fixture_wait(ready, $0) } }
        }
        await Task.yield()
        return memory_fixture_allocate(256)
    }
    let hang = ProcessInfo.processInfo.environment["MEMORY_HANG"] != nil
    let output = Benchmark("output", setup: { try setup("output") }, teardown: { memory_fixture_free($0) }) { _ in
        if hang {
            sleep(120)
        }
        return Output()
    }
    if environment["MEMORY_CHECK_SCOPED_ALLOCATIONS"] != nil {
        /// Compare the same async operation shape without introducing scheduler
        /// allocations from a yield in either process.
        func asyncOperation(_ name: String, bytes: Int?) -> Benchmark {
            Benchmark(name) { () async -> UInt64 in
                if let bytes {
                    return memory_fixture_allocate(bytes)
                }
                return 1
            }
        }
        return try BenchmarkSuite(benchmarks: [
            output,
            asyncOperation("async-empty", bytes: nil),
            asyncOperation("async-allocate", bytes: 256),
        ])
    }
    let failure = Benchmark(
        "failure",
        setup: { try setup("failure") },
        teardown: { memory_fixture_free($0) }
    ) { _ throws(Expected) -> Int in
        _ = memory_fixture_allocate(128)
        throw blank ? .blank : .operation
    }
    let crash = Benchmark("crash") { exit(7) }
    let noisy = Benchmark("noisy") {
        print("BENCHMARK STDOUT IS NOT JSON")
        return 1
    }

    return try BenchmarkSuite(
        benchmarks: [
            allocate,
            asynchronous,
            output,
            failure,
            Benchmark("after", setup: { try setup("after") }, teardown: { memory_fixture_free($0) }) { _ in 1 },
            .unsupported("gpu", reason: "fixture has no GPU"),
            crash,
            noisy,
            Benchmark("stable") { 1 },
        ],
        comparisons: [
            .init("comparison", baseline: allocate, contenders: [allocate]),
        ]
    )
}

package func runDiagnosticChild() throws {
    try check(memory_fixture_instructions(64_000_000) != 0, "unexpected digest")
}
