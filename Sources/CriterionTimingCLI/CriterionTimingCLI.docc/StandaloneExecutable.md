# Build a standalone benchmark executable

Start with a closure and an ordinary executable target.

## Define and run one benchmark

Add the `Criterion` and `CriterionTimingCLI` products to your executable target's
dependencies. During local integration, use `.package(path: "../swift-criterion")`.
Your `main.swift` can be:

```swift
import Criterion
import CriterionTimingCLI

let sum = Benchmark("sum", setup: { Array(0..<1024) }) { values in
    values.reduce(0, +)
}

await BenchmarkCommand.main([sum])
```

Setup is deferred until the benchmark is selected. Return the computed output;
the harness chooses repetition counts and observes each output. No operation
protocol, workload contract, suite wrapper or explicit result construction is needed.
For work without prepared input, omit `setup` and use a zero-argument closure.

Build once in release mode, then run the executable directly:

```sh
swift build -c release --product TimingBenchmarks
.build/release/TimingBenchmarks --list
.build/release/TimingBenchmarks --smoke
.build/release/TimingBenchmarks --samples 40 --target-ms 100 --resamples 2000 --output results.json
```

`swift build -c release --show-bin-path` reports the binary directory if your
configuration uses another location. ``BenchmarkCommand/usage`` describes flags.
A standalone timing run launches the same executable again in fresh workers;
<doc:UsingCommand#Choose-output-and-progress> describes which measurements share
a process. Make definitions reproducible across launches and put fixture
construction in `setup`. Use `--in-process` when your suite
deliberately shares process state, or under a debugger or profiler that does not
follow child processes.
A smoke run performs fixed-count work without timing or statistical output.
Listing/filtering does not set up unselected definitions. Output paths must be new.
Before setup, the command checks the destination by creating, hard-linking and
removing a probe in its parent directory. This catches common path, permission
and filesystem problems early, but cannot reserve future space or permissions.
The repository's `Examples/Standalone` package contains this introductory example.

## Share definitions with tests

Move shared definitions into a library target exposing a factory:

```swift
import Criterion

public func makeBenchmarks() -> [Benchmark] {
    [Benchmark("sum", setup: { Array(0..<1024) }) { $0.reduce(0, +) }]
}
```

The executable then imports that target and calls
`await BenchmarkCommand.main(makeBenchmarks())`. Definitions can capture state
that is not `Sendable`; the factory lets each caller create them in its own
execution context. Criterion's **Share definitions between executable and test
targets** guide explains this ownership model.

The intermediate `Examples/Comparisons` package demonstrates shared definitions,
independent answer tests, concrete operations and async comparisons. Continue with
Criterion's **Compare implementations in matched rounds** guide for comparison
setup, or <doc:UsingCommand> for explicit arguments, progress and recovery.
