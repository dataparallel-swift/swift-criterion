# Control timing execution and result publication

Choose the worker policy, output view and publication behavior of timing
collection.

## Choose output and progress

`Benchmarks --help` prints the generated option list. Use either
`--samples 10` or `--samples=10`. If a single-value option appears more than
once, the last value wins. Repeat `--filter` to select names matching any
requested substring. A match on any qualified comparison member selects the
whole comparison. Use `--list` to see every selected member. Smoke uses the same
selection and executes the selected definitions in-process.
The executable exits with status 64 for usage errors and 1 for execution or
publication failure.

A full timing pass launches one fresh process per independent measurement or
matched comparison, sequentially. Use `--in-process` to run the selection in one
process, including under a debugger or profiler that does not follow child
processes.
Fresh workers separate allocator and runtime history between independent
measurements. A fully supported comparison shares process state across matched
rounds. If any member is unsupported, each supported member gets its own
worker and the comparison reports no matched ratio. Unsupported cases need
no worker. During worker collection, SIGINT, SIGTERM or SIGHUP sent to the
command terminates the active worker and removes its temporary files. A signal
ignored when the command starts, such as SIGHUP under `nohup`, stays ignored.
Interruption and detected executable rebuilds stop collection without
publishing a document.

`--target-ms` sets the calibration threshold for the largest batch.
Calibration may overshoot it or stop below it at a configured limit.
Sample duration and total run time can exceed the threshold.

The command writes “Running …” status to stderr and streams each completed
benchmark's result to stdout once. A comparison delivers its member timings and
ratios together after the whole group finishes teardown. Writes are immediate,
including when stdout is redirected. If a later benchmark fails, earlier rows
remain visible. Optional JSON publication starts only after the whole run
succeeds.

Use `--compact` (the default) for one aligned timing row per benchmark, with
names aligned across the selected cases and ns/op estimates right-aligned in a
minimum-width column. Very large estimates expand that column without truncation.
Use `--detailed` for the slope and its 95% confidence interval, diagnostic R² and
intercept, batch-average median/p10/p90/mean/standard deviation, and sample and
iteration-level counts. Choose only one view flag. Both views retain comparison
ratios and explicit unavailable results; neither changes collection or JSON evidence.
The view flags do not change help, listing or smoke output.

Detailed distribution statistics describe **batch-average ns/op**, not individual
invocation latencies. Batch sizes vary, so these summaries also depend on the
collection schedule. Only the slope and comparison estimates have confidence
intervals; descriptive summaries and R² do not.

Before timing or smoke execution, the command warns if Criterion was compiled
with the `DEBUG` conditional enabled. This describes Criterion's build, not the
optimization settings of every consumer module, and does not replace
caller-stamped build metadata. Help and listing do not warn.

Results record the OS, architecture, processor count, and the Swift compiler and
build configuration inferred when Criterion was compiled. Stamp source revisions,
other build details and intentional environment settings with
``BenchmarkCommandMetadata``; unstamped revisions are explicitly unavailable.
To handle results in your own code instead, call Criterion's
`BenchmarkRunner.run`/`runAsync` on an array or a suite. Array runs return
measured results; suite runs additionally retain unsupported and comparison
evidence.

## Match the production execution context

Each ``BenchmarkCommand`` `main` overload defaults to the caller's actor
isolation. The usual top-level `main.swift` call
therefore uses the main actor. A worker enters the same executable and chooses
its actor or executor there. Actor isolation and OS thread placement are
independent. The timing document records the OS thread role and the process's
thread count at entry to each first statistical batch. Async operations can
resume on another thread. To run a suite on Swift's concurrent executor, pass
the suite factory to the command inside an `@concurrent` function.

```swift
import BenchmarkDefinitions
import CriterionCLI

@concurrent func runBenchmarks() async {
    await BenchmarkCommand.main(makeBenchmarks)
}

await runBenchmarks()
```

Use the actor or executor your production code uses when its execution context
affects performance. Criterion's **Measure native async work** guide describes
how to match the context and whether to include executor hops in the measurement.

## Recover from publication failure

If the requested write fails, the command saves complete JSON to a uniquely
named file in the system temporary directory and prints its path to stderr.
Move or copy that file before the system cleans temporary storage. If recovery
also fails, it prints the complete JSON between BEGIN/END markers on stderr so
it can be copied to a file. Both publication failure paths exit nonzero; an
existing destination is never replaced. Neither execution nor teardown failure
publishes or recovers a successful document.

## Replace saved results

Add `-f` (`--force`) alongside `-o results.json` (`--output results.json`) to
replace an existing regular file atomically after collection and encoding.
Without `--force`, an existing destination is rejected before setup. Symlinks
and directories are rejected in both modes. Preflight and collection leave
existing evidence untouched; a publication failure retains the document for
recovery.
