# Build a standalone benchmark executable

Keep benchmark definitions in a shared target and call the runner from a small main.

## Create the targets

Add the swift-criterion package to your package dependencies. During local
integration, a sibling checkout can be referenced with
`.package(path: "../swift-criterion")`. Create a `BenchmarkDefinitions` target
that depends on the `Criterion` product, and an executable target named
`TimingBenchmarks` that depends on `BenchmarkDefinitions` and `CriterionCLI`.

In `BenchmarkDefinitions`, define two implementations of the same declared work:

```swift
import Criterion

public func makeBenchmarks() throws -> BenchmarkSuite {
    let contract = try BenchmarkContract(
        workloadID: "sum-int-1024/v1", operation: "sum one array of 1024 integers",
        execution: .synchronous, mutationScope: .immutable
    )
    let cases = try BenchmarkCase.group("sum", cases: [
        .init(Benchmark("reduce", setup: { Array(0..<1024) }) {
            $0.reduce(0, +)
        }, contract: contract),
        .init(Benchmark("loop", setup: { Array(0..<1024) }) { values in
            var result = 0
            for value in values { result += value }
            return result
        }, contract: contract)
    ])
    return try BenchmarkSuite(cases: cases, comparisons: [
        .init("sum algorithms", baseline: "sum/reduce", contenders: ["sum/loop"])
    ])
}
```

The contract describes the complete operation. Criterion chooses how often to
repeat it. Use your own tests to check each implementation against an independent
answer before collecting benchmark evidence.

In the executable's `main.swift`, write:

```swift
import BenchmarkDefinitions
import CriterionCLI

await BenchmarkCommand.main(try makeBenchmarks())
```

The repository's complete standalone example also includes concrete-operation
implementations, a native async case, an unsupported backend and correctness tests.

## Build and run

Build once in release mode, then run the executable directly. These commands use
the usual SwiftPM binary path; `swift build -c release --show-bin-path` reports it
when your configuration uses another location.

```sh
swift build -c release --product TimingBenchmarks
.build/release/TimingBenchmarks --list
.build/release/TimingBenchmarks --filter sum/ --smoke
.build/release/TimingBenchmarks --filter sum/ --samples 40 --target-ms 100 \
  --resamples 2000 --round-seed 42 --output results.json
.build/release/TimingBenchmarks --help
```

``BenchmarkCommand/usage`` describes the available flags. Listing and filtering
leave setup deferred. A smoke run performs a fixed number of operations without
timing or statistical output. Full runs print timing estimates and optional paired
ratios, retaining unavailable estimates explicitly. JSON paths must be new.

Explicit comparison plans collect complete shuffled rounds when all their members
are selected. Selecting only one member runs that case independently. Organizational
grouping alone does not create paired estimates. Async comparison members must
share the same execution and workload contract; their operations are awaited to
completion on the caller's isolation context.

## Stamp provenance and handle errors

Pass ``BenchmarkCommandMetadata`` to stamp your toolchain, build flags, source
revisions and intentional environment settings. Unstamped fields are explicitly
unavailable. The command records effective options and argv; it does not inspect
repositories or launch discovery tools. Generate reliable build metadata outside
the measurement process.

``BenchmarkCommand/main(_:metadata:isolation:)`` prints failures and exits nonzero.
A setup or operation failure stops the entire suite and produces no JSON result.
For programmatic arguments and error handling, use
``BenchmarkCommand/run(_:arguments:executableName:metadata:isolation:)``. For direct
library use, call `BenchmarkRunner.run` or `runAsync` with a `BenchmarkSuite`; pass
its structured result and your provenance to `document(provenance:)` when needed.

Tests can call `BenchmarkRunner.smoke` or `smokeAsync` on the same suite and keep
answer assertions in their own test code. A future memory executable can reuse
the definition target while linking its own instrumentation.
