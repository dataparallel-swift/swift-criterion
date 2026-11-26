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
import Foundation

package struct MemoryWorkerRequest: Codable {
    package static let residentFlag = "--criterion-rss-worker"

    let protocolVersion: Int
    let manifest: [MemoryBenchmarkDescriptor]
    let occurrence: Int
    let debugBuild: Bool
    let compiler: String
    package let configuration: MemoryConfiguration
    package let resultURL: URL
    package let commandLine: [String]
    package let allocatorPath: String?
    package let inheritedPreload: String?

    package init(
        manifest: [MemoryBenchmarkDescriptor],
        occurrence: Int,
        configuration: MemoryConfiguration,
        resultURL: URL,
        commandLine: [String],
        allocatorPath: String? = nil,
        inheritedPreload: String? = nil
    ) {
        protocolVersion = 1
        self.manifest = manifest
        self.occurrence = occurrence
        debugBuild = BenchmarkRunner.isDebugBuild
        compiler = BenchmarkCommandMetadata.inferredCompiler
        self.configuration = configuration
        self.resultURL = resultURL
        self.commandLine = commandLine
        self.allocatorPath = allocatorPath
        self.inheritedPreload = inheritedPreload
    }

    package func select(in suite: BenchmarkSuite) throws -> (MemoryBenchmarkDescriptor, Benchmark) {
        try memoryRequire(protocolVersion == 1, "unsupported memory worker protocol")
        try memoryRequire(
            debugBuild == BenchmarkRunner.isDebugBuild && compiler == BenchmarkCommandMetadata.inferredCompiler,
            "worker was built with a different Swift compiler or build configuration"
        )
        let current = MemoryBenchmarkDescriptor.manifest(suite)
        try memoryRequire(
            manifest == current && occurrence > 0 && current.indices.contains(occurrence - 1),
            "parent/worker benchmark manifest mismatch; definitions must be deterministic"
        )
        let descriptor = current[occurrence - 1]
        try memoryRequire(descriptor.execution != nil, "unsupported occurrence was sent to a worker")
        return (descriptor, suite.definitions[occurrence - 1])
    }

    package func respond(
        _ evidence: some Codable,
        for descriptor: MemoryBenchmarkDescriptor,
        provenance: BenchmarkProvenance
    ) throws {
        let result = MemoryWorkerResponse(
            descriptor: descriptor,
            configuration: configuration,
            evidence: evidence,
            provenance: provenance
        )
        try JSONEncoder().encode(result).write(to: resultURL, options: .withoutOverwriting)
    }
}

package struct MemoryWorkerResponse<Value: Codable>: Codable {
    package let descriptor: MemoryBenchmarkDescriptor
    package let configuration: MemoryConfiguration
    package let evidence: Value
    package let provenance: BenchmarkProvenance
}

package struct ResidentWorkerEvidence: Codable {
    package let memory: ProcessResidentMemory
    package let processIdentifier: Int
}

package func runResidentWorker(
    _ makeSuite: () throws -> BenchmarkSuite,
    arguments: [String],
    metadata: BenchmarkCommandMetadata,
    isolation: isolated (any Actor)?
) async throws {
    try memoryRequire(arguments.count == 2, "invalid internal RSS worker invocation")
    WorkerProcess.resetSignals()
    let path = URL(fileURLWithPath: arguments[1])
    let request = try JSONDecoder().decode(MemoryWorkerRequest.self, from: Data(contentsOf: path))
    do {
        let (descriptor, benchmark) = try request.select(in: makeSuite())
        let identity = BenchmarkRunIdentity()
        let rss = try await benchmark.withFixedOperationsAsync(request.configuration, isolation: isolation) { operations in
            try await operations()
            return try ProcessResidentMemory.peak()
        }
        try request.respond(
            ResidentWorkerEvidence(memory: rss, processIdentifier: Int(ProcessInfo.processInfo.processIdentifier)),
            for: descriptor,
            provenance: metadata.provenance(identity, commandLine: request.commandLine)
        )
    } catch {
        WorkerProcess.recordFailure(error, resultURL: request.resultURL)
        throw error
    }
}
