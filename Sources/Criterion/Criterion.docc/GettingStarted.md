# Measure a synchronous operation

Define an operation, measure it from a Swift executable, and read its estimated time per call.

## Run a complete example

Add the `Criterion` product to your executable target's dependencies, then use
this as `main.swift`:

```swift
import Criterion

let sum = Benchmark("sum", setup: {
    (0..<1024).map(Double.init)
}) { values in
    values.reduce(0, +)
}

let results = try BenchmarkRunner.run([sum])
for result in results {
    let estimate = result.estimate
    if let ns = estimate.nanosecondsPerOperation {
        print("\(result.name): \(ns) ns/op")
    } else if let reason = estimate.unavailableReason {
        print("\(result.name): estimate unavailable (\(reason))")
    }
}
```

Build and run the executable in release mode. Setup creates the data for a
selected case. Read that data through the operation’s parameter and return the
computed result. Criterion uses these values to limit what the optimizer can
eliminate across the measurement boundary.
The harness chooses its repetition counts. An operation's own fixed-length
loop, such as ten updates, is part of that operation's workload.

See ``Benchmark`` for fixture ownership and observation semantics, and
``BenchmarkRunner`` for selection and failure behavior. Choose explicit settings
with ``BenchmarkConfiguration`` when the default run length is unsuitable.

Read ``BenchmarkResult/estimate`` for the estimated time per operation and its
confidence interval. The estimate comes from fitting a line to elapsed times
at different batch sizes. The interval may be unavailable even when the estimate
is available. Use ``BenchmarkResult/statistics`` to inspect the fit and the
bootstrap used to estimate uncertainty. To study individual-call latency,
measure each call separately.

## Reuse the definitions

When moving definitions into a library target shared with tests, expose a
factory instead of a global stored array:

```swift
public func makeBenchmarks() -> [Benchmark] {
    [Benchmark("sum", setup: { Array(0..<1024) }) { $0.reduce(0, +) }]
}
```

`Benchmark` can capture state that is not `Sendable`. A factory lets the caller
create definitions in the context that will run them. Continue with
<doc:SharingDefinitions> for library-target setup, actor-isolated definitions
and a Swift Testing smoke test.

## Measure a small concrete operation

A stored operation closure can add dispatch cost to each repetition. For a
small kernel, express the operation as a concrete type:

```swift
struct Mix: BenchmarkOperation {
    func run(_ input: UInt64) -> UInt64 {
        let value = input &* 0x9E37_79B9_7F4A_7C15
        return value ^ (value >> 17)
    }
}

let mix = Benchmark("mix", setup: { UInt64(49) }, operation: Mix())
let results = try BenchmarkRunner.run([mix])
```

A concrete operation gives the compiler more opportunity to specialize the
measurement loop. For very small operations, inspect the optimized code to see
what was measured. The estimate includes the cost of invoking the operation and
observing its result.

For a direct library call with nonescaping setup, use
`BenchmarkRunner.measure("mix", setup: { UInt64(49) }, operation: Mix())`.
Both the closure and concrete-operation forms also support throwing operations.

For a kernel with a specific error type, declare `run` with typed throws:

```swift
enum KernelFailure: Error { case invalidInput }

struct CheckedMix: BenchmarkOperation {
    func run(_ input: UInt64) throws(KernelFailure) -> UInt64 {
        if input == 0 { throw .invalidInput }
        return input &* 3
    }
}
```

``BenchmarkOperation/Failure`` is inferred from the method, including `Never`
for a nonthrowing operation. The closure API also preserves a declared thrown
type. Annotate a closure with `throws(KernelFailure)` to specify that type explicitly. ``BenchmarkExecutionError`` describes how
the host runner adds context after a failed operation loop.
