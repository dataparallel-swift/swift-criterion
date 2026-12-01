# Share definitions between executable and test targets

Create benchmark definitions in the context that will run them.

## Add a definition target

Put shared kernels and definitions in a library target depending on `Criterion`.
Expose a factory rather than a global stored array:

```swift
import Criterion

public func makeBenchmarks() throws -> BenchmarkSuite {
    let sum = Benchmark("sum", setup: { Array(0..<1024) }) { values in
        values.reduce(0, +)
    }
    return try BenchmarkSuite(benchmarks: [sum])
}
```

The factory creates definitions; each `setup` closure still waits until its
benchmark is selected. Keep expensive fixture generation inside `setup` so
listing or filtering does not generate unused inputs.

## Run a smoke test with Swift Testing

Add the definition target and the `Criterion` product to your test target's
dependencies. Use the factory directly in the test:

```swift
import BenchmarkDefinitions
import Criterion
import Testing

@Test
func benchmarkSuiteRuns() async throws {
    let suite = try makeBenchmarks()
    try await BenchmarkRunner.smokeAsync(suite, iterations: 2)
}
```

`smokeAsync` runs both synchronous and asynchronous definitions in the test
process. For a synchronous suite or array, use `BenchmarkRunner.smoke` from
a synchronous throwing test. Each supported definition runs setup, the
requested number of operations, and teardown. A thrown error fails the test.
Smoke runs skip unsupported definitions and collect no timings. Use separate
tests to assert the answers returned by your kernels.

Run the smoke test and the independent answer test from the repository root
with `swift test --package-path Examples/Comparisons`. For an A/B performance
check, use <doc:ComparingBenchmarks> in a dedicated release run, where you
can control what else is running and inspect the timing interval.

## Keep captured state in its execution context

``Benchmark`` is intentionally not `Sendable`: its closures can capture state
that cannot safely be shared between concurrency contexts. Swift 6 therefore
rejects an unisolated global `let benchmarks: [Benchmark]` in a library target.
A factory lets each caller create and use definitions in its own context rather
than sharing one global array. Call it in the context that will run the benchmarks;
the factory does not make captured mutable state safe to share.

If the definitions require a particular actor, isolate the factory to that actor
and run them there. Async runners inherit caller isolation by default; see
<doc:AsyncBenchmarks> for examples.

For the executable interface, see CriterionCLI's benchmark executable guide.
