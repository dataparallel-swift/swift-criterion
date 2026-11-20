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
import CriterionMemory
import Foundation
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

struct WorkerRequest: Codable {
    let protocolVersion: Int
    let manifest: [MemoryBenchmarkDescriptor]
    let occurrence: Int
    let configuration: MemoryConfiguration
    let resultURL: URL
    let commandLine: [String]
}

struct WorkerFailure: Codable { let message: String }

extension BenchmarkCommand {
    static let workerFlag = "--criterion-memory-worker"

    static func worker(
        _ suite: BenchmarkSuite,
        requestURL: URL,
        metadata: BenchmarkCommandMetadata,
        isolation: isolated (any Actor)?
    ) async throws {
        let request = try JSONDecoder().decode(WorkerRequest.self, from: Data(contentsOf: requestURL))
        do {
            let manifest = MemoryBenchmarkDescriptor.manifest(suite)
            guard request.protocolVersion == 1,
                  manifest == request.manifest,
                  request.occurrence > 0,
                  manifest.indices.contains(request.occurrence - 1)
            else {
                throw BenchmarkCommandError(
                    "parent/worker benchmark manifest mismatch; definitions must be deterministic"
                )
            }

            let descriptor = manifest[request.occurrence - 1]
            let record: MemoryBenchmarkRecord
            if descriptor.unsupportedReason != nil {
                record = try .init(descriptor: descriptor, result: nil, provenance: nil)
            } else {
                let result = try await MemoryBenchmarkRunner.measureAsync(
                    suite.definitions[request.occurrence - 1],
                    configuration: request.configuration,
                    isolation: isolation
                )
                record = try .init(
                    descriptor: descriptor,
                    result: result,
                    provenance: metadata.provenance(result.identity, commandLine: request.commandLine)
                )
            }

            // Encoding and filesystem allocation occur after scope exit, RSS and cleanup.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(record).write(to: request.resultURL, options: .withoutOverwriting)
        } catch {
            // A diagnostic is not a partial measurement. Crashes may leave no file.
            try? JSONEncoder().encode(WorkerFailure(message: String(describing: error))).write(
                to: request.resultURL.appendingPathExtension("failure"),
                options: .withoutOverwriting
            )
            throw error
        }
    }

    static func launch(
        executable: URL,
        request: WorkerRequest,
        requestURL: URL,
        timeout: Int? = nil
    ) async throws -> MemoryBenchmarkRecord {
        try JSONEncoder().encode(request).write(to: requestURL, options: .withoutOverwriting)
        let process = Process()
        process.executableURL = executable
        process.arguments = [workerFlag, requestURL.path]
        // Inherit ordinary output. Worker evidence travels through its private file.
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        try Task.checkCancellation()
        try process.run()
        let deadline = timeout.map { ContinuousClock.now + .seconds($0) }
        do {
            // Poll instead of calling waitUntilExit: on macOS it can block forever once this task
            // resumes on a thread other than the one that launched the worker, and cancellation
            // cannot interrupt it. The termination status is valid once isRunning is false.
            while process.isRunning {
                if let deadline, let timeout, ContinuousClock.now >= deadline {
                    throw BenchmarkCommandError(
                        "worker \(request.occurrence) exceeded --timeout \(timeout) s and was terminated"
                    )
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            try Task.checkCancellation()
        } catch {
            if process.isRunning {
                process.terminate()
                // Bound cleanup after cancellation or timeout, even if benchmark code ignores SIGTERM.
                for _ in 0 ..< 25 where process.isRunning {
                    usleep(10000)
                }
                if process.isRunning {
                    _ = kill(process.processIdentifier, SIGKILL)
                }
            }
            while process.isRunning {
                usleep(1000)
            }
            throw error
        }

        guard process.terminationReason == .exit && process.terminationStatus == 0 else {
            if let data = try? Data(contentsOf: request.resultURL.appendingPathExtension("failure")),
               let failure = try? JSONDecoder().decode(WorkerFailure.self, from: data)
            {
                throw BenchmarkCommandError(failure.message)
            }
            throw BenchmarkCommandError(
                "worker \(request.occurrence) exited with "
                    + "\(process.terminationReason == .exit ? "status" : "signal") \(process.terminationStatus)"
            )
        }

        let record = try JSONDecoder().decode(MemoryBenchmarkRecord.self, from: Data(contentsOf: request.resultURL))
        guard record.descriptor == request.manifest[request.occurrence - 1],
              record.result == nil || record.result?.configuration == request.configuration
        else {
            throw BenchmarkCommandError("worker result does not match request")
        }
        return record
    }

    static func executableURL(_ path: String) throws -> URL {
        if path.contains("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(
            separator: ":",
            omittingEmptySubsequences: false
        ) {
            let url = URL(fileURLWithPath: String(directory.isEmpty ? "." : directory)).appendingPathComponent(path)
            if FileManager.default.isExecutableFile(atPath: url.path) {
                return url.standardizedFileURL
            }
        }
        throw BenchmarkCommandError("cannot locate memory executable: \(path)")
    }
}
