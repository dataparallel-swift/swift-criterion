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
import CriterionCommandSupport
import CriterionMemory
import Foundation

extension BenchmarkCommand {
    static let workerFlag = "--criterion-memory-worker"

    static func worker(
        _ suite: BenchmarkSuite,
        requestURL: URL,
        metadata: BenchmarkCommandMetadata,
        isolation: isolated (any Actor)?
    ) async throws {
        let request = try JSONDecoder().decode(MemoryWorkerRequest.self, from: Data(contentsOf: requestURL))
        do {
            let (descriptor, benchmark) = try request.select(in: suite)
            let result = try await MemoryBenchmarkRunner.measureAllocations(
                benchmark,
                configuration: request.configuration,
                isolation: isolation
            )
            try request.respond(
                result,
                for: descriptor,
                provenance: metadata.provenance(result.identity, commandLine: CommandLine.arguments)
            )
        } catch {
            WorkerProcess.recordFailure(error, resultURL: request.resultURL)
            throw error
        }
    }

    static func launch<Value: Codable>(
        _: Value.Type,
        executable: WorkerProcess.Executable,
        flag: String,
        pass: String,
        descriptor: MemoryBenchmarkDescriptor,
        manifest: [MemoryBenchmarkDescriptor],
        configuration: MemoryConfiguration,
        directory: URL,
        timeout: Int?
    ) async throws -> MemoryWorkerResponse<Value> {
        let fileStem = "\(descriptor.occurrence)-\(pass)"
        let request = MemoryWorkerRequest(
            manifest: manifest,
            occurrence: descriptor.occurrence,
            configuration: configuration,
            resultURL: directory.appendingPathComponent("\(fileStem).result.json")
        )
        let response: MemoryWorkerResponse<Value>
        do {
            response = try await WorkerProcess.exchange(
                request,
                as: MemoryWorkerResponse<Value>.self,
                executable: executable,
                flag: flag,
                requestURL: directory.appendingPathComponent("\(fileStem).request.json"),
                resultURL: request.resultURL,
                timeout: timeout
            )
        } catch let error as WorkerProcess.ExecutableChanged {
            throw error
        } catch let WorkerProcess.Error.timeout(seconds) {
            throw BenchmarkCommandError(
                "\(pass) worker \(descriptor.occurrence) exceeded --timeout \(seconds) s and was terminated"
            )
        } catch let WorkerProcess.Error.exited(status, signaled) {
            throw BenchmarkCommandError(
                "\(pass) worker \(descriptor.occurrence) exited with \(signaled ? "signal" : "status") \(status)"
            )
        } catch WorkerProcess.Error.interrupted {
            throw WorkerProcess.Error.interrupted
        } catch {
            let message = String(describing: error)
            if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw error }
            throw BenchmarkCommandError("\(pass) worker \(descriptor.occurrence): \(message)")
        }

        guard response.descriptor == descriptor, response.configuration == configuration else {
            throw BenchmarkCommandError("\(pass) worker result does not match request")
        }
        return response
    }
}
