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

struct WorkerRequest: Codable {
    let protocolVersion: Int
    let manifest: [MemoryBenchmarkDescriptor]
    let occurrence: Int
    let configuration: MemoryConfiguration
    let resultURL: URL
    let commandLine: [String]
}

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
            WorkerProcess.recordFailure(error, resultURL: request.resultURL)
            throw error
        }
    }

    static func launch(
        executable: WorkerProcess.Executable,
        request: WorkerRequest,
        requestURL: URL,
        timeout: Int? = nil
    ) async throws -> MemoryBenchmarkRecord {
        let record: MemoryBenchmarkRecord
        do {
            record = try await WorkerProcess.exchange(
                request,
                as: MemoryBenchmarkRecord.self,
                executable: executable,
                flag: workerFlag,
                requestURL: requestURL,
                resultURL: request.resultURL,
                timeout: timeout
            )
        } catch let WorkerProcess.Error.timeout(seconds) {
            throw BenchmarkCommandError(
                "worker \(request.occurrence) exceeded --timeout \(seconds) s and was terminated"
            )
        } catch let WorkerProcess.Error.failed(message) {
            throw BenchmarkCommandError(message)
        } catch let WorkerProcess.Error.exited(status, signaled) {
            throw BenchmarkCommandError(
                "worker \(request.occurrence) exited with \(signaled ? "signal" : "status") \(status)"
            )
        }

        guard record.descriptor == request.manifest[request.occurrence - 1],
              record.result == nil || record.result?.configuration == request.configuration
        else {
            throw BenchmarkCommandError("worker result does not match request")
        }
        return record
    }
}
