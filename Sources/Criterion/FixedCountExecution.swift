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

/// Shared workload for allocation and RSS collection. The callback receives
/// the warmed fixture's configured operation batch; input stays alive through cleanup.
package extension Benchmark {
    func withFixedOperations<T>(
        _ configuration: MemoryConfiguration,
        body: (() throws -> Void) throws -> T
    ) throws -> T {
        try validateBenchmarkDefinition(self)
        guard case let .synchronous(prepare) = self.body else {
            throw BenchmarkError.invalidDefinition("synchronous executable benchmark required")
        }
        let fixture = try BenchmarkPreparation.synchronous(name, prepare)
        return try BenchmarkLifecycle.run(
            name,
            body: {
                try Task.checkCancellation()
                if configuration.warmup > 0 {
                    try fixture.warmup(configuration.warmup)
                }
                try Task.checkCancellation()
                let result = try body { try fixture.warmup(configuration.operations) }
                try Task.checkCancellation()
                return result
            },
            teardown: fixture.teardown
        )
    }

    func withFixedOperationsAsync<T>(
        _ configuration: MemoryConfiguration,
        isolation: isolated (any Actor)? = #isolation,
        body: nonisolated(nonsending) (nonisolated(nonsending) () async throws -> Void) async throws -> T
    ) async throws -> T {
        try validateBenchmarkDefinition(self)
        let repeatOperations: nonisolated(nonsending) (Int) async throws -> Void
        let teardown: nonisolated(nonsending) () async throws -> Void
        switch self.body {
        case let .synchronous(prepare):
            let fixture = try BenchmarkPreparation.synchronous(name, prepare)
            repeatOperations = { try fixture.warmup($0) }
            teardown = { try fixture.teardown() }
        case let .asynchronous(prepare):
            let fixture = try await BenchmarkPreparation.asynchronous(name, isolation: isolation, prepare)
            repeatOperations = fixture.warmup
            teardown = fixture.teardown
        case .unsupported:
            throw BenchmarkError.invalidDefinition("executable benchmark required")
        }
        return try await BenchmarkLifecycle.runAsync(
            name,
            isolation: isolation,
            body: {
                try Task.checkCancellation()
                if configuration.warmup > 0 {
                    try await repeatOperations(configuration.warmup)
                }
                try Task.checkCancellation()
                let result = try await body { try await repeatOperations(configuration.operations) }
                try Task.checkCancellation()
                return result
            },
            teardown: teardown
        )
    }
}

package struct ProcessResidentMemory: Codable, Sendable {
    package let bytes: UInt64
    package let source: String

    package static func peak() throws -> Self {
        var bytes: UInt64 = 0
        try memoryRequire(criterion_process_peak_rss(&bytes) == 1, "cannot read process peak RSS")
        return Self(bytes: bytes, source: String(cString: criterion_process_rss_source()))
    }
}
