# Criterion

Robust, reliable performance measurement and analysis.

This package is under development. `Criterion` provides sync/async calibrated
timing, statistical analysis and a library runner. Define an operation with
deferred setup; the harness owns repetition and output observation:

```swift
import Criterion

let sum = Benchmark("sum", setup: { (0..<1024).map(Double.init) }) { values in
    values.reduce(0, +)
}
let results = try BenchmarkRunner.run([sum])
```

Build your executable in release mode. See the
[getting-started guide](Sources/Criterion/Criterion.docc/GettingStarted.md) for
results, concrete operations and test-suite smoke execution.

Use `BenchmarkRunner.runAsync` for mixed sync/async definitions; see the
[async guide](Sources/Criterion/Criterion.docc/AsyncBenchmarks.md) for caller
isolation and typed failures. Save versioned evidence with the
[persistence guide](Sources/Criterion/Criterion.docc/PersistingResults.md). The
`CriterionCLI` interface follows; memory instrumentation and richer reports come later. See the
[architecture](docs/ARCHITECTURE.md), [measurement internals](docs/MEASUREMENT.md)
and [contributor guide](docs/DEVELOPMENT.md).
