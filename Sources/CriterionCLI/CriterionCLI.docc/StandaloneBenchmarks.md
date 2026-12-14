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

## Measure timing

```sh
swift build -c release --product Benchmarks
.build/release/Benchmarks --list
.build/release/Benchmarks --smoke
.build/release/Benchmarks --only-timing --filter sum -o timing.json
```

Timing calibrates each measurement in a fresh worker. <doc:TimingCommand>
describes worker policy, output views and publication recovery.

## Collect timing and memory

Run without `--only-timing` to collect timing and memory in one command.

```sh
.build/release/Benchmarks --filter sum -o run.json
```

The timing pass runs first. The memory pass measures allocation traffic and
peak resident memory (RSS) in separate workers. Filtering a comparison selects
the whole group. The JSON bundle keeps both documents and their collection
settings. See <doc:RecoveringResults> if the command fails or is interrupted.

Allocation profiling uses experimental allocator interfaces. On macOS, the
allocation worker enables the system allocator logger. On a native SwiftPM
build for glibc Linux (ARM64 or x86-64), the executable includes its allocator
library. The allocation worker needs a writable directory that permits
executable mappings. Set `TMPDIR` to choose a temporary directory. A temporary
path containing spaces, colons or dollar signs falls back to `/tmp`. If staging
there fails, Criterion tries the directory containing the executable.

On Linux, build with `swift build -c release --static-swift-stdlib` to copy the
executable to a compatible host without Swift. The destination still needs
compatible system libraries and any shared libraries your benchmarks use.

## Collect memory alone

```sh
.build/release/Benchmarks --only-memory --filter sum --operations 100 -o memory.json
```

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
earlier completed pairs remain available in an incomplete document. Use `-o`
to save JSON and `--force` to replace a regular file after a complete run.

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
that is not `Sendable`. The factory creates definitions in each caller’s
execution context. Criterion's **Share definitions between executable and test
targets** guide explains this ownership model. The `Examples/Comparisons`
package demonstrates shared definitions, independent answer tests, concrete
operations and async comparisons.

## Find options

Use `Benchmarks --help` for command options. `swift build -c release
--show-bin-path` prints the directory containing the built products.
