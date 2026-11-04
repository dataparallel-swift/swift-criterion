# Measure native async work

Await completion of each operation while keeping setup outside timing.

## Run a mixed suite

Use this complete example as an executable's `main.swift`:

```swift
import Criterion

let setup = { (0..<1024).map(Double.init) }
let sum = Benchmark("sum", setup: setup) { values in
    values.reduce(0, +)
}
let yieldingSum = Benchmark("yield-and-sum", setup: setup) { values in
    await Task.yield()
    return values.reduce(0, +)
}

let results = try await BenchmarkRunner.runAsync([sum, yieldingSum])
for result in results {
    print("\(result.name): \(result.execution), \(result.samples.count) batches")
}
```

Build in release mode. The second operation intentionally includes yielding and
resumption in its measured work. Both cases share the collection and analysis
policy. ``BenchmarkResult/execution`` distinguishes their operation boundaries.

``BenchmarkRunner`` handles mixed cases sequentially, keeping each sync case on its ordinary path. Use
`BenchmarkRunner.measureAsync` for a direct call or `BenchmarkRunner.smokeAsync`
for fixed-count test-suite execution. A synchronous runner rejects selected async
cases before any setup runs; filtering can still select only synchronous cases.

An async closure or concrete async operation selects the async initializer. To
declare an async closure that never suspends, annotate it with `async`; an
ordinary closure continues to declare synchronous work.

## Preserve isolation and typed failures

The async runner defaults to the caller's actor isolation. Non-Sendable input,
output and operation state can remain in that context. You can also pass an
actor using `isolation:`. An actor's executor determines where its jobs run.
A regular actor can resume on different OS threads across suspension. See
``AsyncBenchmarkOperation`` and ``BenchmarkRunner`` for the concurrency contracts.

For a concrete operation with typed throws:

```swift
enum KernelFailure: Error { case invalidInput }

struct YieldAndMix: AsyncBenchmarkOperation {
    nonisolated(nonsending)
    func run(_ input: UInt64) async throws(KernelFailure) -> UInt64 {
        await Task.yield()
        if input == 0 { throw .invalidInput }
        return input &* 3
    }
}
```

Declare it as `Benchmark("yield-and-mix", setup: { UInt64(49) }, operation: YieldAndMix())`.
The explicit `nonisolated(nonsending)` spelling preserves caller isolation without
requiring an upcoming language-feature setting. ``AsyncBenchmarkOperation/Failure``
is inferred from the method. Typed failures remain concrete during awaited
repetition and are wrapped at the host execution boundary on failure.

Await the work whose completion you want to measure inside the operation. Returning
a Task or device ticket does not implicitly wait for its underlying work. Explicit
executor hops, suspension and output release contribute to elapsed operation time;
they are not subtracted as a baseline. The harness's cancellation checks occur
between batches, so an operation awaiting long-running work must implement its
own cooperative cancellation behavior.
