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
import CriterionMemory
import CriterionMemoryCLI
import Foundation

struct CheckFailure: Error { let message: String }
func check(_ value: Bool, _ message: String) throws {
    if !value {
        throw CheckFailure(message: message)
    }
}

enum Expected: Error, CustomStringConvertible {
    case operation
    case teardown
    case blank

    var description: String {
        switch self {
        case .operation: "operation"
        case .teardown: "teardown"
        case .blank: ""
        }
    }
}

final class Output {
    init() {}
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

func definitions() throws -> BenchmarkSuite {
    // Read the environment outside operations: building it allocates during collection.
    let waitReady = ProcessInfo.processInfo.environment["MEMORY_WAIT_READY"]
    let requestPath = CommandLine.arguments.last!
    let blank = ProcessInfo.processInfo.environment["MEMORY_BLANK_FAILURE"] != nil
    let replacement = ProcessInfo.processInfo.environment["MEMORY_REPLACEMENT_EXECUTABLE"]

    let allocate = Benchmark("allocate", setup: { try setup("allocate") }, teardown: { memory_fixture_free($0) }) { _ in
        memory_fixture_allocate(128)
    }
    let asynchronous = Benchmark(
        "async",
        setup: { try setup("async") },
        teardown: {
            memory_fixture_free($0)
            if let replacement {
                try check(rename(replacement, CommandLine.arguments[0]) == 0, "could not replace the executable")
            }
        }
    ) { _ async in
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
    let changed = ProcessInfo.processInfo.environment["MEMORY_CHANGE_MANIFEST"] != nil
        && CommandLine.arguments.contains("--criterion-memory-worker")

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
            Benchmark(changed ? "changed" : "stable") { 1 },
        ],
        comparisons: [
            .init("comparison", baseline: allocate, contenders: [allocate]),
        ]
    )
}

@MainActor
func selfTest() async throws {
    let noop = Benchmark("noop") { 1 }
    let sync = try MemoryBenchmarkRunner.measure(noop)
    let allocation = try MemoryBenchmarkRunner.measure(
        Benchmark("known") { memory_fixture_allocate(128) },
        configuration: MemoryConfiguration(operations: 10, warmup: 3)
    )
    try check(allocation.allocationEvents == sync.allocationEvents + 10, "known sync allocation count")
    try check(allocation.requestedBytes == sync.requestedBytes + 1280, "known sync requested bytes")

    let destruction = try MemoryBenchmarkRunner.measure(Benchmark("output") { Output() })
    try check(destruction.requestedBytes >= 333, "output deinit must be collected")

    var cleaned = false
    do {
        _ = try MemoryBenchmarkRunner.measure(Benchmark("throw", teardown: {
            cleaned = true
            _ = try MemoryBenchmarkRunner.measure(noop) // scope must have ended
            throw Expected.teardown
        }) { () throws(Expected) -> Int in throw .operation })
        throw CheckFailure(message: "throwing operation succeeded")
    } catch let error as BenchmarkCleanupError {
        try check(
            error.primary is Expected && error.cleanupFailures.count == 1 && cleaned,
            "primary and cleanup failures retained"
        )
    }

    let emptyAsync = try await MemoryBenchmarkRunner.measureAsync(Benchmark("empty-async") { () async in 1 })
    let allocatingAsync = try await MemoryBenchmarkRunner.measureAsync(
        Benchmark("known-async") { () async in memory_fixture_allocate(128) }
    )
    try check(
        allocatingAsync.allocationEvents == emptyAsync.allocationEvents + 1
            && allocatingAsync.requestedBytes == emptyAsync.requestedBytes + 128,
        "async dispatch has consistent measured overhead"
    )

    var cancelledCleanup = false
    let task = Task {
        try await MemoryBenchmarkRunner.measureAsync(Benchmark("cancel", teardown: {
            cancelledCleanup = true
            _ = memory_fixture_allocate(4096)
        }) { () async throws -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            try Task.checkCancellation()
            return 1
        })
    }
    do {
        _ = try await task.value
        throw CheckFailure(message: "cancelled run succeeded")
    } catch is CancellationError {
        try check(cancelledCleanup, "cancel cleanup")
    }
    _ = try MemoryBenchmarkRunner.measure(noop)

    // Single-shot: the operation frees its input, so it must not run during a warmup.
    let baseline = try MemoryBenchmarkRunner.measure(
        Benchmark(
            "baseline",
            setup: { memory_fixture_retain(4096) },
            teardown: { _ in },
            operation: { pointer in
                memory_fixture_free(pointer)
                return 1
            }
        ),
        configuration: MemoryConfiguration(operations: 1, warmup: 0)
    )
    if case let .available(heap) = baseline.heap {
        try check(heap.exitDeltaBytes <= -4096, "signed pre-scope free")
    }

    let initialRSS = memory_fixture_rss()
    var afterTeardownRSS: UInt64 = 0
    let retained = try MemoryBenchmarkRunner.measure(Benchmark(
        "rss",
        setup: { memory_fixture_retain(64 * 1024 * 1024) },
        teardown: {
            memory_fixture_free($0)
            let larger = memory_fixture_retain(128 * 1024 * 1024)
            afterTeardownRSS = memory_fixture_rss()
            memory_fixture_free(larger)
        }
    ) { _ in 1 })
    try check(
        retained.processPeakResidentBytes >= initialRSS
            && retained.processPeakResidentBytes >= 64 * 1024 * 1024
            && retained.processPeakResidentBytes < initialRSS + 128 * 1024 * 1024,
        "RSS units/touched setup"
    )
    try check(
        afterTeardownRSS > retained.processPeakResidentBytes + 32 * 1024 * 1024,
        "RSS must be read before teardown: "
            + "initial \(initialRSS), measured \(retained.processPeakResidentBytes), after \(afterTeardownRSS)"
    )

    print(
        "SELF TEST PASSED; sync noop \(sync.allocationEvents) events / \(sync.requestedBytes) bytes; "
            + "async noop \(emptyAsync.allocationEvents) events / \(emptyAsync.requestedBytes) bytes"
    )
}

if CommandLine.arguments.dropFirst().first == "--self-test" {
    try await selfTest()
} else if CommandLine.arguments.dropFirst().first == "--invalid-backend" {
    #if os(Linux)
        var cleaned = false
        do {
            _ = try MemoryBenchmarkRunner.measure(
                Benchmark("capacity", teardown: { cleaned = true }) { memory_fixture_exhaust_capacity() }
            )
            throw CheckFailure(message: "capacity overflow produced a result")
        } catch let error as MemoryBenchmarkError {
            try check(
                error.description.contains("backend flags") && cleaned,
                "invalid evidence must fail after cleanup"
            )
        }
        do {
            _ = try MemoryBenchmarkRunner.measure(Benchmark("still-invalid") { 1 })
            throw CheckFailure(message: "permanent invalidity was cleared")
        } catch is MemoryBenchmarkError {}
    #endif
    print("INVALID BACKEND CHECK PASSED")
} else if CommandLine.arguments.dropFirst().first == "--decode" {
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        let document = try MemoryDocument.decode(data)
        try FileHandle.standardOutput.write(document.json())
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(1)
    }
} else if CommandLine.arguments.dropFirst().first == "--replace-between-workers" {
    let replacement = CommandLine.arguments[2]
    let executable = URL(fileURLWithPath: CommandLine.arguments[0])
    do {
        let result = try await BenchmarkCommand.run(
            definitions(),
            arguments: Array(CommandLine.arguments.dropFirst(3)),
            executableURL: executable,
            output: { text in
                print(text)
                precondition(rename(replacement, executable.path) == 0, "could not replace the executable")
            }
        )
        try result.publish()
    } catch {
        let message = (error as? BenchmarkCommandError)?.description
            ?? "expected BenchmarkCommandError, got \(type(of: error))"
        FileHandle.standardError.write(Data("error: \(message)\n".utf8))
        exit(1)
    }
} else {
    try await BenchmarkCommand.main(definitions())
}
