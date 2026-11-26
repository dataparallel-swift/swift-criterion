# Build and run a benchmark executable

Use one suite factory with the timing and memory commands.

## Register a benchmark

Add `swift-criterion` as a SwiftPM dependency. Give an executable target named
`Benchmarks` the `Criterion` and `CriterionCLI` products as dependencies. Its
`main.swift` can contain this complete program.

```swift
import Criterion
import CriterionCLI

await BenchmarkCommand.main {
    try BenchmarkSuite(benchmarks: [
        Benchmark("sum", setup: { Array(0..<1024) }) { $0.reduce(0, +) },
    ])
}
```

The worker reconstructs the suite from the factory. Array creation happens in
the selected benchmark's setup. Return the computed result from the operation.

## Measure time

```sh
swift build -c release --product Benchmarks
.build/release/Benchmarks timing --list
.build/release/Benchmarks timing --smoke
.build/release/Benchmarks timing --filter sum -o timing.json
```

Timing calibrates each measurement in a fresh worker. `--smoke` executes
the workload without collecting timing evidence. <doc:TimingCommand> describes
worker policy, output views and publication recovery.

## Measure allocation traffic and peak RSS

On Linux, build the allocator library from the same package and into the same
build directory.

```sh
swift build -c release --product CriterionMemoryInterposer
```

Keep `libCriterionMemoryInterposer.so` beside the executable when deploying it.
Rebuild the interposer after updating Criterion. Use the same build directory
for the executable and library.
The command loads the library only in the allocation worker. On macOS the
allocation worker enables the built-in system allocator logger.

```sh
.build/release/Benchmarks memory --filter sum --operations 100 -o memory.json
```

Memory uses the same fixed operation count and warmup in an allocation worker
and a separate RSS worker. Warmup defaults to one. `--warmup 0` skips it in both.
Each record keeps allocation and RSS provenance independently.

Pass `--occurrence` with the number from `memory --list` to select one
declaration. `--timeout` limits each worker independently. If a worker fails,
the command exits nonzero and their earlier completed pairs remain available
in an incomplete document. Use `-o` to save JSON and `--force` to replace a
regular file after a complete run. For an incomplete run that cannot be saved
to the requested path, the command attempts recovery to a temporary file
before printing the JSON on stderr.

## Share definitions with tests

Move shared definitions into a library target exposing a factory:

```swift
import Criterion

public func makeBenchmarks() throws -> BenchmarkSuite {
    try BenchmarkSuite(benchmarks: [
        Benchmark("sum", setup: { Array(0..<1024) }) { $0.reduce(0, +) },
    ])
}
```

The executable then imports that target and calls
`await BenchmarkCommand.main(makeBenchmarks)`. Definitions can capture state
that is not `Sendable`; the factory lets each caller create them in its own
execution context. Criterion's **Share definitions between executable and test
targets** guide explains this ownership model. The `Examples/Comparisons`
package demonstrates shared definitions, independent answer tests, concrete
operations and async comparisons.

## Find options

Use `Benchmarks --help` for subcommands and `Benchmarks timing --help` or
`Benchmarks memory --help` for options. `swift build -c release --show-bin-path`
prints the directory containing the built products.
