# Build a standalone benchmark executable

Start with a closure and an ordinary executable target.

## Define and run one benchmark

Add the `Criterion` and `CriterionCLI` products to your executable target's
dependencies. During local integration, use `.package(path: "../swift-criterion")`.
Your `main.swift` can be:

```swift
import Criterion
import CriterionCLI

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
A smoke run performs fixed-count work without timing or statistical output.
Listing/filtering does not set up unselected definitions. Output paths must be new.
Before setup, the command checks the destination by creating, hard-linking and
removing a probe in its parent directory. This catches common path, permission
and filesystem problems early, but cannot reserve future space or permissions.
The repository's `Examples/Standalone` package contains this introductory example.

## Compare implementations

The intermediate `Examples/Comparisons` package shares definitions between a thin
main and independent answer tests. It demonstrates optional concrete-operation
protocols, async execution, unsupported backends and matched comparisons.

A comparison contains its members directly:

```swift
let reduce = Benchmark("reduce", setup: { Array(0..<1024) }) { $0.reduce(0, +) }
let loop = Benchmark("loop", setup: { Array(0..<1024) }) { values in
    var total = 0
    for value in values { total += value }
    return total
}
let suite = try BenchmarkSuite(comparisons: [
    BenchmarkComparison(
        "sum",
        description: "Sum one array of 1024 integers",
        baseline: reduce,
        contenders: [loop]
    )
])
await BenchmarkCommand.main(suite)
```

Do not repeat comparison members in `benchmarks:` unless you also want independent
runs. Every placement gets fresh setup, samples and teardown. Repeated values and
names are allowed without warnings or deduplication. Names are labels for selection;
occurrence IDs distinguish results, and text output disambiguates repeated labels.

Complete selected comparisons collect seeded shuffled rounds. A filter selecting
only some members runs those occurrences independently. `BenchmarkGroup` is optional
name organization and never requests pairing. Unsupported members are reported;
a comparison containing one has no rounds and an unavailable estimate. The caller
owns whether a comparison is meaningful, including across sync/async implementations.

## Lifecycle and programmatic use

Optional `teardown` receives the prepared input and runs outside measurement after
successful setup, including failure/cancellation paths. Compare the lifecycle and
cleanup-error contracts in Criterion's public API. It is not a per-operation reset.

Use ``BenchmarkCommand``'s `run` overloads for explicit arguments and error handling;
`run` preflights `--output` but does not publish. Keep the returned result and call
``BenchmarkCommandResult/publish()`` separately:

```swift
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
let recoveryURL = URL(fileURLWithPath: "recovered-results.json")
let result = try await BenchmarkCommand.run([sum], arguments: arguments)
print(result.text)
do {
    try result.publish()
} catch {
    // The complete document remains available for retry at another destination.
    if let document = result.document {
        try document.write(to: recoveryURL)
    }
}
```

`main` reads argv, writes “Running …” status to stderr, and streams each completed
benchmark's result to stdout once. A comparison delivers its member timings and
ratios together after the whole group finishes teardown. These rows use the same
format as the complete report returned by `run`; `main` does not repeat that report
at the end. Writes are immediate, including when stdout is redirected. If a later
benchmark fails, earlier rows remain visible, but there is no complete result
document. Optional JSON publication starts only after the whole run succeeds.

`run` is silent by default. Supply its `output` callback for completed result blocks
and `errorOutput` for status and warnings. Its returned `text` still contains the
complete report. Criterion's suite runners also accept a `progress` callback for
custom displays, delivered on caller isolation outside timed batches. Callbacks
can still affect the environment of later measurements; comparison callbacks occur
only at group boundaries.

Before timing or smoke execution, `main` warns if Criterion was compiled with the
`DEBUG` conditional enabled. This describes Criterion's build, not the optimization
settings of every consumer module, and does not replace caller-stamped build
metadata. Help and listing do not warn.

If the requested write fails, it saves complete JSON to a uniquely named file in the
system temporary directory and prints its path to stderr. Move or copy that file
before the system cleans temporary storage. If recovery also fails, it prints
the complete JSON between BEGIN/END markers on stderr so it can be copied to a
file. Both publication failure paths exit nonzero; an existing destination is
never replaced. Neither execution nor teardown failure publishes or recovers a
successful document.

Direct library callers can use `BenchmarkRunner.run`/`runAsync` on an array or a suite. Array runs return measured
results; suite runs additionally retain unsupported and comparison evidence.

Stamp toolchain, build flags, revisions and intentional environment settings with
``BenchmarkCommandMetadata``. Unstamped values are explicitly unavailable. A future
memory executable can import a shared definition target without CriterionCLI.
