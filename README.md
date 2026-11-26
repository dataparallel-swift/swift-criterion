# Criterion

Robust, reliable performance measurement and analysis.

Requires Swift 6.2 or newer on Linux or macOS 14 or newer.

This package is under development. `Criterion` provides sync/async calibrated
timing, statistical analysis and a library runner. Define an operation with
deferred setup; the harness owns repetition and output observation:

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
results, concrete operations and test-suite smoke execution.

Use `BenchmarkRunner.runAsync` for mixed sync/async definitions; see the
[async guide](Sources/Criterion/Criterion.docc/AsyncBenchmarks.md) for caller
isolation and typed failures. Save versioned evidence with the
[persistence guide](Sources/Criterion/Criterion.docc/PersistingResults.md). The
`CriterionTimingCLI` interface builds standalone executables; start with the
[executable tutorial](Sources/CriterionTimingCLI/CriterionTimingCLI.docc/StandaloneExecutable.md)
or try the minimal example:

```sh
scripts/run-example.sh --list
scripts/run-example.sh --smoke
scripts/run-example.sh --samples=10 --target-ms=10 --resamples 200 -o results.json
```

For shared definitions, concrete operations and matched comparisons, see
`Examples/Comparisons` or run `scripts/run-example.sh --advanced --list`.

Memory uses shared definitions and two fresh workers per benchmark. The memory
executable measures allocation traffic, and the timing executable measures
peak RSS without allocator hooks.

```sh
scripts/run-example.sh --memory --list
scripts/run-example.sh --memory --operations 10 --output memory.json
scripts/run-example.sh --advanced --memory --filter sum --operations 10
```

`CriterionMemory` provides current-process collection; `CriterionMemoryCLI`
provides orchestration. See the [memory executable guide](Sources/CriterionMemoryCLI/CriterionMemoryCLI.docc/MemoryExecutable.md).
The timing command product/module is now named `CriterionTimingCLI` (formerly
`CriterionCLI`); update imports and package product dependencies together.

`CriterionReporting` and the `criterion-plot` executable generate single-run
KDE/ECDF, fitted-time, residual and sample-order diagnostics from saved timing
JSON. Export editable Vega-Lite specifications, SVG, or bundled per-chart HTML.
See the [plotting guide](Sources/CriterionReporting/CriterionReporting.docc/PlottingResults.md)
and [renderer setup](docs/PLOTTING.md). See the
[architecture](docs/ARCHITECTURE.md), [measurement internals](docs/MEASUREMENT.md), and the
[contributor guide](docs/DEVELOPMENT.md).

Generate an offline interactive report from saved timing and memory evidence:

```sh
scripts/run-report.sh timing.json memory.json --output report.html
```

See [HTML report composition](Sources/CriterionReporting/CriterionReporting.docc/ComposingReports.md)
for named groups, downloadable evidence and interpretation. Report generation uses
the [pinned plotting renderer](docs/PLOTTING.md); recipients only need a browser.

Use `criterion-compare baseline.json candidate.json` to compare saved timing and
memory runs across branches, compiler versions or releases. Inputs may be
standalone results or timing/memory bundles. Use `criterion-report --compare` to
share the same comparison as HTML. See the
[saved run comparison guide](Sources/CriterionReporting/CriterionReporting.docc/ComparingSavedRuns.md).

## Command-line conventions

The command-line targets use Swift Argument Parser. Run any command with `-h`
or `--help` for its options. Value options accept `--option=value`, the last
value wins for a repeated single-value option, and repeatable options such as
`--filter` accumulate. For commands with positional paths, put `--` before
paths that begin with a dash. Usage errors exit with status 64. Execution and
publication failures exit with status 1.

## Shell completion

Generate a completion script for the command name you use in your shell.
With `criterion-plot` on `PATH` and Zsh completion initialized, this loads
completion for the current session.

```sh
source <(criterion-plot --generate-completion-script zsh)
```

Use Tab after `criterion-plot` to find JSON input files, then after the input
to find directories. `criterion-report` and `criterion-compare` also complete
JSON inputs. Use `bash` or `fish` in place of `zsh` when generating for those
shells. Generate a script for each timing or memory executable you use. Its
installed name determines which command the shell completes. Names that
cannot be embedded in the generated shell code use the fallback
`timing-benchmarks` or `memory-benchmarks`.
