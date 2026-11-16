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

/// An execution error with cleanup failures, or several cleanup failures.
///
/// Cleanup attempts every successfully prepared input in reverse preparation order,
/// even after cancellation or another teardown failure.
public struct BenchmarkCleanupError: Error, CustomStringConvertible {
    /// The original execution error, or nil if only cleanup failed.
    public let primary: (any Error)?
    /// All teardown failures in cleanup order.
    public let cleanupFailures: [BenchmarkExecutionError]

    /// A readable description retaining execution and cleanup failures.
    public var description: String {
        let failures = cleanupFailures.map { "\($0.benchmark) teardown: \($0.underlying)" }.joined(separator: "; ")
        return primary.map { "\($0); cleanup failures: \(failures)" } ?? "cleanup failures: \(failures)"
    }
}

@usableFromInline
enum BenchmarkLifecycle {
    @inlinable
    static func run<T>(
        _ name: String,
        body: () throws -> T,
        teardown: () throws -> Void
    ) throws -> T {
        let outcome: Result<T, any Error>
        do {
            outcome = try .success(body())
        } catch {
            outcome = .failure(error)
        }

        var failures: [BenchmarkExecutionError] = []
        do {
            try teardown()
        } catch {
            failures.append(.init(benchmark: name, phase: .teardown, underlying: error))
        }

        return try resolve(outcome, cleanup: failures, completionName: name)
    }

    @usableFromInline
    static func resolve<T>(
        _ outcome: Result<T, any Error>,
        cleanup: [BenchmarkExecutionError],
        completionName: String
    ) throws -> T {
        var outcome = outcome
        // A last teardown can suspend or request cancellation and still return.
        // Do not publish success, but do not invent a cleanup failure on a task
        // whose execution had already failed/cancelled before cleanup began.
        if case .success = outcome, Task.isCancelled {
            outcome = .failure(
                BenchmarkExecutionError(benchmark: completionName, phase: .teardown, underlying: CancellationError())
            )
        }

        guard !cleanup.isEmpty else { return try outcome.get() }
        switch outcome {
        case .success:
            if cleanup.count == 1 {
                throw cleanup[0]
            }
            throw BenchmarkCleanupError(primary: nil, cleanupFailures: cleanup)
        case let .failure(primary): throw BenchmarkCleanupError(primary: primary, cleanupFailures: cleanup)
        }
    }

    @inlinable
    static func runAsync<T>(
        _ name: String,
        isolation _: isolated (any Actor)? = #isolation,
        body: nonisolated(nonsending) () async throws -> T,
        teardown: nonisolated(nonsending) () async throws -> Void
    ) async throws -> T {
        let outcome: Result<T, any Error>
        do {
            outcome = try await .success(body())
        } catch {
            outcome = .failure(error)
        }

        var failures: [BenchmarkExecutionError] = []
        do {
            try await teardown()
        } catch {
            failures.append(.init(benchmark: name, phase: .teardown, underlying: error))
        }

        return try resolve(outcome, cleanup: failures, completionName: name)
    }
}

/// A post-setup cancellation check must happen only after the prepared fixture is
/// registered for cleanup. Generic perform() checks after its body, so cannot be
/// used here: it could discard successful setup before teardown becomes reachable.
enum BenchmarkPreparation {
    static func synchronous(
        _ name: String,
        _ prepare: () throws -> PreparedBenchmark
    ) throws -> PreparedBenchmark {
        do {
            try Task.checkCancellation()
            return try prepare()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }
    }

    static func asynchronous(
        _ name: String,
        isolation _: isolated (any Actor)?,
        _ prepare: nonisolated(nonsending) () async throws -> PreparedAsyncBenchmark
    ) async throws -> PreparedAsyncBenchmark {
        do {
            try Task.checkCancellation()
            return try await prepare()
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: .setup, underlying: error)
        }
    }
}

/// Register immediately after successful setup, before any cancellation check.
/// Both drivers use the same reverse traversal and error aggregation. Popping a
/// pending index leaves every fixture alive until cleanup has finished.
struct PreparedFixtures<Body> {
    private var fixtures: [(name: String, body: Body)] = []

    mutating func append(_ body: Body, name: String) {
        fixtures.append((name, body))
    }

    subscript(index: Int) -> Body {
        fixtures[index].body
    }

    func cleanup() -> FixtureCleanup<Body> {
        FixtureCleanup(fixtures: fixtures)
    }
}

struct FixtureCleanup<Body> {
    private let fixtures: [(name: String, body: Body)]
    private var remaining: Int
    private var failures: [BenchmarkExecutionError] = []

    init(fixtures: [(name: String, body: Body)]) {
        self.fixtures = fixtures
        remaining = fixtures.count
    }

    mutating func next() -> (name: String, body: Body)? {
        guard remaining > 0 else { return nil }
        remaining -= 1
        return fixtures[remaining]
    }

    mutating func record(_ error: any Error, name: String) {
        failures.append(.init(benchmark: name, phase: .teardown, underlying: error))
    }

    func resolve<T>(_ outcome: Result<T, any Error>, completionName: String) throws -> T {
        precondition(remaining == 0, "cleanup must attempt every registered fixture")
        return try BenchmarkLifecycle.resolve(outcome, cleanup: failures, completionName: completionName)
    }
}
