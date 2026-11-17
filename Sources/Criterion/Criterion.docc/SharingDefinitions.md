# Share definitions between executable and test targets

Create benchmark definitions in the context that will run them.

## Add a definition target

Put shared kernels and definitions in a library target depending on `Criterion`.
Expose a factory rather than a global stored array:

```swift
import Criterion

public func makeBenchmarks() -> [Benchmark] {
    [Benchmark("sum", setup: { Array(0..<1024) }) { values in
        values.reduce(0, +)
    }]
}
```

Call it from your timing executable or test:

```swift
import BenchmarkDefinitions
import Criterion

let benchmarks = makeBenchmarks()
try BenchmarkRunner.smoke(benchmarks, iterations: 2)
```

The factory creates definitions; each `setup` closure still waits until its
benchmark is selected. Keep expensive fixture generation inside `setup` so
listing or filtering does not generate unused inputs.

## Keep captured state in its execution context

``Benchmark`` is intentionally not `Sendable`: its closures can capture state
that cannot safely be shared between concurrency contexts. Swift 6 therefore
rejects an unisolated global `let benchmarks: [Benchmark]` in a library target.
A factory lets each caller create and use definitions in its own context rather
than sharing one global array. Call it in the context that will run the benchmarks;
the factory does not make captured mutable state safe to share.

If the definitions require a particular actor, isolate the factory to that actor
and run them there. Async runners inherit caller isolation by default; see
<doc:AsyncBenchmarks> for examples. The same factory approach works for a throwing
function returning ``BenchmarkSuite``.

For the executable interface, see CriterionTimingCLI's standalone executable tutorial.
The repository's `Examples/Comparisons` package demonstrates a shared definition
target with independent correctness tests.
