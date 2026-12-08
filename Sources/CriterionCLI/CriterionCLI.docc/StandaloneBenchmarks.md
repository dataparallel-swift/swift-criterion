# Build and run a benchmark executable

Use one suite factory to collect timing and memory.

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

## Collect timing and memory

```sh
swift build -c release --product Benchmarks
.build/release/Benchmarks --list
.build/release/Benchmarks --smoke
```

Listing and smoke need only the benchmark executable. On Linux, also
build the allocator library for memory collection.

```sh
swift build -c release --product CriterionMemoryInterposer
```

Keep `libCriterionMemoryInterposer.so` beside the executable and rebuild both
after updating Criterion. On macOS the allocation worker enables the built-in
system allocator logger. Allocation collection is experimental. It relies on
private interfaces in glibc and macOS libmalloc.

```sh
.build/release/Benchmarks --filter sum -o run.json
```

The command runs timing first and then measures allocation traffic and
peak RSS in separate workers. Filtering a comparison selects the whole
group for both passes. `--warmup` sets the unmeasured operation count for
each pass. The JSON bundle keeps both documents and their
provenance. If timing fails or is interrupted, the command stops before
memory and can recover earlier completed timing units on their own. If
memory fails after timing finishes, the command exits nonzero and recovers
the completed timing with any incomplete memory document. If publishing fails,
recovery includes both completed documents. The command prints the recovery
file path, or prints the JSON on stderr if writing the recovery file also fails.

## Collect one kind of evidence

```sh
.build/release/Benchmarks --only-timing --filter sum -o timing.json
.build/release/Benchmarks --only-memory --filter sum --operations 100 -o memory.json
```

Timing calibrates each measurement in a fresh worker. <doc:TimingCommand>
describes worker policy, output views and publication recovery.

Memory uses the same fixed operation count and warmup in an allocation worker
and a separate RSS worker. Warmup defaults to one. `--warmup 0` skips it in both.
Allocation traffic includes destruction of each operation's result. The
whole-process RSS peak includes startup. Where supported, the RSS worker also
reports its baseline before setup and the peak increase through setup, warmup
and operations. Both peaks are read before teardown. Already-resident pages
can be reused in the window, and small increases can read as zero. macOS
reports the whole-process peak. Each record keeps allocation and RSS
provenance independently.

Pass `--occurrence` with the number from `--only-memory --list` to select one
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

Use `Benchmarks --help` for command options. `swift build -c release
--show-bin-path` prints the directory containing the built products.
