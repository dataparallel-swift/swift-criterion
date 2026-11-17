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

/// Shared fixture/lifecycle boundary for the memory runner. The callback receives
/// the existing untimed operation loop; input stays captured until after cleanup.
package extension Benchmark {
    func withOperations<T>(body: ((Int) throws -> Void) throws -> T) throws -> T {
        try validateBenchmarkDefinition(self)
        guard case let .synchronous(prepare) = self.body else {
            throw BenchmarkError.invalidDefinition("synchronous executable benchmark required")
        }
        let fixture = try BenchmarkPreparation.synchronous(name, prepare)
        return try BenchmarkLifecycle.run(
            name,
            body: { try body(fixture.warmup) },
            teardown: fixture.teardown
        )
    }

    func withOperationsAsync<T>(
        isolation: isolated (any Actor)? = #isolation,
        body: nonisolated(nonsending) (nonisolated(nonsending) (Int) async throws -> Void) async throws -> T
    ) async throws -> T {
        try validateBenchmarkDefinition(self)
        switch self.body {
        case let .synchronous(prepare):
            let fixture = try BenchmarkPreparation.synchronous(name, prepare)
            return try await BenchmarkLifecycle.runAsync(
                name,
                isolation: isolation,
                body: { try await body { try fixture.warmup($0) } },
                teardown: { try fixture.teardown() }
            )
        case let .asynchronous(prepare):
            let fixture = try await BenchmarkPreparation.asynchronous(name, isolation: isolation, prepare)
            return try await BenchmarkLifecycle.runAsync(
                name,
                isolation: isolation,
                body: { try await body(fixture.warmup) },
                teardown: fixture.teardown
            )
        case .unsupported:
            throw BenchmarkError.invalidDefinition("executable benchmark required")
        }
    }
}
