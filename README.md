# Criterion

Criterion is a Swift benchmarking library and command-line toolkit inspired by
[Haskell Criterion](https://hackage.haskell.org/package/criterion).

Requires Swift 6.2 or newer on Linux or macOS 14 or newer.
Before 1.0, the API and saved result format may change.

`Criterion` provides synchronous and asynchronous calibrated timing, statistical
analysis and a library runner. Define an operation with deferred setup. The
harness owns repetition and output observation.

```swift
import Criterion

let sum = Benchmark("sum", setup: { (0..<1024).map(Double.init) }) { values in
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

Build your executable in release mode. See the
[getting-started guide](Sources/Criterion/Criterion.docc/GettingStarted.md) for
results and concrete operations.

To exercise benchmark definitions from Swift Testing, run
`swift test --package-path Examples/Comparisons`. The
[shared definitions guide](Sources/Criterion/Criterion.docc/SharingDefinitions.md)
shows how to add the same in-process smoke check to your test suite.

Use `BenchmarkRunner.runAsync` for mixed sync/async definitions; see the
[async guide](Sources/Criterion/Criterion.docc/AsyncBenchmarks.md) for caller
isolation and typed failures. Save versioned evidence with the
[persistence guide](Sources/Criterion/Criterion.docc/PersistingResults.md). The
`CriterionCLI` interface builds a standalone executable that collects timing
and memory by default. Start with the
[executable tutorial](Sources/CriterionCLI/CriterionCLI.docc/StandaloneBenchmarks.md)
or try the minimal example:

```sh
scripts/run-example.sh --list
scripts/run-example.sh --smoke
scripts/run-example.sh --only-timing --samples=10 --target-ms=10 --resamples 200 -o timing.json
```

For shared definitions, concrete operations and matched comparisons, see
`Examples/Comparisons` or run `scripts/run-example.sh --advanced --list`.

Memory runs the same fixed workload in two workers. One measures allocation
traffic, and the other measures peak RSS without allocator hooks. Allocation
collection is experimental and uses allocator-private interfaces. On Linux,
build the separate `CriterionMemoryInterposer` library for memory runs. The
example script builds it for you. See the
[executable tutorial](Sources/CriterionCLI/CriterionCLI.docc/StandaloneBenchmarks.md#collect-timing-and-memory)
for building your own package and the [memory backend guide](docs/MEMORY.md#backend-coverage)
for platform coverage.

```sh
scripts/run-example.sh --filter sum --operations 10 -o combined.json
scripts/run-example.sh --only-memory --operations 10 -o memory.json
```

Build the saved-results tool with `swift build -c release --product criterion`.
Use `criterion plot` to generate KDE/ECDF, fitted-time, residual and sample-order
diagnostics from saved timing JSON. Export editable Vega-Lite specifications,
SVG, or bundled per-chart HTML. Rendering charts requires `vl-convert` 1.9.x.
See the [plotting guide](Sources/CriterionTool/CriterionTool.docc/PlottingResults.md)
and [renderer setup](Sources/CriterionTool/CriterionTool.docc/ComposingReports.md#generate-a-report).

Generate an offline interactive report from saved timing and memory evidence:

```sh
scripts/run-report.sh timing.json memory.json --output report.html
```

See [HTML report composition](Sources/CriterionTool/CriterionTool.docc/ComposingReports.md)
for named groups, downloadable evidence and interpretation. Recipients only need
a browser.

Use `criterion compare baseline.json candidate.json` to compare saved timing and
memory runs across branches, compiler versions or releases. Inputs may be
standalone results or timing/memory bundles. Use `criterion report --compare` to
share the same comparison as HTML. See the
[saved run comparison guide](Sources/CriterionTool/CriterionTool.docc/ComparingSavedRuns.md).

## Command-line conventions

The command-line targets use Swift Argument Parser. Run any command with `-h`
or `--help` for its options. Value options accept `--option=value`, the last
value wins for a repeated single-value option, and repeatable options such as
`--filter` accumulate. For commands with positional paths, put `--` before
paths that begin with a dash. Usage errors exit with status 64. Execution and
publication failures exit with status 1. Compare with budgets uses the
[gate exit statuses](Sources/CriterionTool/CriterionTool.docc/GatingRegressions.md#handle-verdicts-and-publish-evidence).

## Shell completion

Generate a completion script for the command name you use in your shell.
With `criterion` on `PATH` and Zsh completion initialized, this loads
completion for the current session.

```sh
source <(criterion --generate-completion-script zsh)
```

Use Tab after `criterion plot` to find JSON input files, then after the input
to find directories. `criterion report` and `criterion compare` also complete
JSON inputs. Use `bash` or `fish` in place of `zsh` when generating for those
shells. Generate a script for each benchmark executable you use. Its
installed name determines which command the shell completes. Names that
cannot be embedded in the generated shell code use the fallback `benchmarks`.

## Contributing

Use `swift build` and `swift test` to build and test with your local toolchain.
The [contributor guide](docs/DEVELOPMENT.md) covers release validation in the
Noble Swift container. See the [architecture](docs/ARCHITECTURE.md) and
[measurement internals](docs/MEASUREMENT.md) for the harness design.
