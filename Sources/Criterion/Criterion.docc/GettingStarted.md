# Measure a synchronous operation

Define a workload, run it from your executable and inspect its timing evidence.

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
selected case; pass that data through the operation's parameter so the harness
can make the input opaque to the optimizer. Return the operation's result.
The harness chooses its repetition counts. An operation's own fixed-length
loop, such as ten updates, is part of that operation's workload.

See ``Benchmark`` for fixture ownership and observation semantics, and
``BenchmarkRunner`` for selection and failure behavior. Choose explicit settings
with ``BenchmarkConfiguration`` when the default run length is unsuitable.

The result's ``BenchmarkResult/estimate`` provides the point estimate and
bootstrap interval with explicit unavailable reasons. An unavailable interval
does not discard an available point estimate. Use ``BenchmarkResult/statistics``
for detailed regression and bootstrap diagnostics.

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
<doc:SharingDefinitions> for library-target setup and actor-isolated definitions.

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

This provides a route for specialization through registration. Compiler choices
and the workload still determine the resulting code; a benchmark is not proof
that its intended work survived optimization. Neither closure dispatch nor
output observation cost is automatically subtracted from the reported slope.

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
type; annotate a closure literal with `throws(KernelFailure)` when that type
must be fixed rather than inferred. ``BenchmarkExecutionError`` describes how
the host runner adds context after a failed operation loop.

## Exercise definitions in tests

```swift
try BenchmarkRunner.smoke([sum], iterations: 2)
```

This runs a fixed amount of work without calibration or statistical analysis.
Keep numerical correctness assertions in your test suite. Inspect raw
``BatchObservation`` values and ``TimingStatistics`` when assessing a measured
run: batch averages describe throughput, not individual-call latency.
