# Criterion

Robust, reliable performance measurement and analysis.

This package is under development. `Criterion` provides synchronous calibrated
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

Async execution, versioned result documents and the `CriterionCLI` interface
follow. Memory instrumentation and richer reports come later. See the
[architecture](docs/ARCHITECTURE.md), [measurement internals](docs/MEASUREMENT.md)
and [contributor guide](docs/DEVELOPMENT.md).
