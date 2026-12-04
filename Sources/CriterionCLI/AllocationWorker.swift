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

import CCriterionSupport
import Criterion
import Foundation
#if os(Linux)
    import Glibc
#endif

extension MemoryCommand {
    static let workerFlag = "--criterion-memory-worker"

    static func worker(
        _ makeSuite: () throws -> BenchmarkSuite,
        arguments: [String],
        linkedAllocator: criterion_allocator? = nil,
        metadata: BenchmarkCommandMetadata,
        isolation: isolated (any Actor)?
    ) async throws {
        try memoryRequire(arguments.count == 2, "invalid internal allocation worker invocation")
        WorkerProcess.resetSignals()
        let requestURL = URL(fileURLWithPath: arguments[1])
        let request = try JSONDecoder().decode(MemoryWorkerRequest.self, from: Data(contentsOf: requestURL))
        do {
            let allocator: criterion_allocator
            if let linkedAllocator {
                allocator = linkedAllocator
            } else {
                allocator = try loadAllocator(path: request.allocatorPath)
                // The image has already loaded the interposer. Restore the
                // caller's environment for any subprocess started by the benchmark.
                #if os(Linux)
                    let restored = if let inherited = request.inheritedPreload {
                        setenv("LD_PRELOAD", inherited, 1)
                    } else {
                        unsetenv("LD_PRELOAD")
                    }
                    try memoryRequire(restored == 0, "could not restore the allocation worker environment")
                #endif
            }
            let (descriptor, benchmark) = try request.select(in: makeSuite())
            let result = try await MemoryCollector.measureAllocations(
                benchmark,
                allocator: allocator,
                configuration: request.configuration,
                isolation: isolation
            )
            try request.respond(
                result,
                for: descriptor,
                provenance: metadata.provenance(result.identity, commandLine: request.commandLine)
            )
        } catch {
            WorkerProcess.recordFailure(error, resultURL: request.resultURL)
            throw error
        }
    }

    private static func loadAllocator(path: String?) throws -> criterion_allocator {
        guard let path else { throw BenchmarkCommandError("expected allocator library is missing") }
        var table: UnsafePointer<criterion_allocator>?
        let status = criterion_preloaded_allocator(path, &table)
        switch Int(status) {
        case CRITERION_PRELOAD_READY:
            if let table { return table.pointee }
        case CRITERION_PRELOAD_WRONG_REVISION:
            throw BenchmarkCommandError(
                "allocator library revision mismatch at \(path). "
                    + "Rebuild it with swift build -c release --product CriterionMemoryInterposer"
            )
        case CRITERION_PRELOAD_CONFLICT:
            throw BenchmarkCommandError("expected allocator library does not own all allocation entry points")
        default: break
        }
        throw BenchmarkCommandError("expected allocator library is missing or incompatible at \(path)")
    }

    static func launch<Value: Codable>(
        _: Value.Type,
        executable: WorkerProcess.Executable,
        flag: String,
        pass: String,
        allocator: WorkerProcess.Executable? = nil,
        diagnosticProfile: BenchmarkDiagnosticProfile? = nil,
        descriptor: MemoryBenchmarkDescriptor,
        manifest: [MemoryBenchmarkDescriptor],
        configuration: MemoryConfiguration,
        directory: URL,
        commandLine: [String],
        timeout: Int?
    ) async throws -> MemoryWorkerResponse<Value> {
        var environment = if allocator != nil || diagnosticProfile != nil {
            ProcessInfo.processInfo.environment
        } else {
            nil as [String: String]?
        }
        let inheritedPreload = allocator != nil ? environment?["LD_PRELOAD"] : nil
        if allocator != nil {
            let preload = "$ORIGIN/\(interposerName)"
            environment?["LD_PRELOAD"] = [preload, inheritedPreload].compactMap { $0 }.joined(separator: ":")
        }
        if let diagnosticProfile {
            environment?["CRITERION_HARDWARE_DIAGNOSTICS"] =
                diagnosticProfile.hardwareEvents == nil ? nil : diagnosticProfile.rawValue
        }
        let fileStem = "\(descriptor.occurrence)-\(pass)"
        let request = MemoryWorkerRequest(
            manifest: manifest,
            occurrence: descriptor.occurrence,
            configuration: configuration,
            resultURL: directory.appendingPathComponent("\(fileStem).result.json"),
            commandLine: commandLine,
            allocatorPath: allocator?.path,
            inheritedPreload: inheritedPreload,
            diagnosticProfile: diagnosticProfile
        )
        let response: MemoryWorkerResponse<Value>
        do {
            try allocator?.validate()
            response = try await WorkerProcess.exchange(
                request,
                as: MemoryWorkerResponse<Value>.self,
                executable: executable,
                flag: flag,
                requestURL: directory.appendingPathComponent("\(fileStem).request.json"),
                resultURL: request.resultURL,
                environment: environment,
                timeout: timeout
            )
        } catch {
            try allocator?.validate()
            throw workerError(error, pass: pass, occurrence: descriptor.occurrence)
        }
        try allocator?.validate()

        guard response.descriptor == descriptor, response.configuration == configuration else {
            throw BenchmarkCommandError("\(pass) worker result does not match request")
        }
        return response
    }

    private static func workerError(_ error: any Error, pass: String, occurrence: Int) -> any Error {
        switch error {
        case is WorkerProcess.ExecutableChanged:
            error
        case WorkerProcess.Error.interrupted:
            error
        case let WorkerProcess.Error.timeout(seconds):
            BenchmarkCommandError("\(pass) worker \(occurrence) exceeded --timeout \(seconds) s and was terminated")
        case let WorkerProcess.Error.exited(status, signaled):
            BenchmarkCommandError("\(pass) worker \(occurrence) exited with \(signaled ? "signal" : "status") \(status)")
        default:
            BenchmarkCommandError("\(pass) worker \(occurrence): \(error)")
        }
    }
}
