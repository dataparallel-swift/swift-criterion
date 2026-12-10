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

The command writes “Running …” status to stderr. On a single pass it streams
each completed benchmark's result to stdout once. A comparison delivers its
member timings and ratios together after teardown. Writes are immediate even
when stdout is redirected. If a later benchmark fails, earlier rows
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

## Repeat timing in fresh workers

```sh
./Benchmarks --only-timing --worker-repetitions 10 -o timing.json
```

Each pass launches fresh workers, with its own setup, warmup, calibration,
measurement and teardown. The command shuffles selected units within each
pass using `--seed` and runs workers sequentially. Matched comparisons stay
together within a pass. The default is one pass in declaration order. Repetition
requires a full timing run with worker isolation and works in combined timing
and memory runs. The timing work grows with the number of passes. The memory
pass still runs once.

With multiple passes, progress names the pass and the command prints one
timing summary per placement after collection. The summary shows the median
worker slope, the observed range and the worker count. Ten or more workers
with valid estimates give an approximate 95% interval over workers. An
unavailable worker estimate leaves the aggregate median and interval
unavailable. The summary flags unusually fast or slow workers and keeps their
evidence. Use `--detailed` to see each worker's timing and diagnostics.

## Inspect within-worker warnings

Compact timing output marks a shift in batch times, a batch that substantially
influences the timing estimate, or a changing matched ratio. The command
summarizes the number of flagged results and matched ratios on stderr. In
repeated-worker output, row annotations show how many workers were flagged
out of those where the diagnostic could be assessed. Between-process
estimates and unusual worker passes describe a separate source of variation.

Use `--detailed` to see the size of the early-to-late shift, the largest
single-batch slope change, the full relative interval width, and mild and
severe outlier counts. The command keeps every measured batch in the estimate
and interval. When a result warns, use `criterion plot --kind order` or
`criterion plot --kind residuals` with the saved timing file to inspect the
observations. A stable-looking worker can still be consistently slow. Repeat
workers to measure that variation.

## Stamp build evidence

Before timing or smoke execution, the command warns if Criterion was compiled
with the `DEBUG` conditional enabled. This describes Criterion's build, not the
optimization settings of every consumer module, and does not replace
caller-stamped build metadata. Help and listing do not warn.

Results record the OS, architecture, processor count, and compiler and build
information from Criterion's build. The compiler provides its release number
and, on some toolchains, a build number. Stamp the compiler build identifier,
source revisions, other build details and intentional environment settings with
``BenchmarkCommandMetadata``; unstamped revisions are explicitly unavailable.
To handle results in your own code instead, call Criterion's
`BenchmarkRunner.run`/`runAsync` on an array or a suite. Array runs return
measured results; suite runs additionally retain unsupported and comparison
evidence.

## Record timing conditions

Use `--observe-environment` on a full timing or combined run to save
conditions observed before and after timing collection.

```sh
./Benchmarks --only-timing --observe-environment -o timing.json
```

In fresh-worker mode, each measured worker supplies its own snapshots. With
`--in-process`, the snapshots bracket the full measured selection. Linux
records the sampling thread's allowed CPUs, visible cgroup v2 CPU limits
and throttling. macOS records thermal state and Low Power Mode. The command
summarizes observed changes and warnings on stderr. Expand **Timing
environment** in the HTML report for individual observations.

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

## Recover saved evidence

If a timing worker fails after earlier units completed, the command exits
nonzero and recovers an incomplete timing file. It records the planned
selection and pass count, the completed units in launch order, and the failed
unit and pass. A comparison contributes evidence only after the whole group
finishes. On Ctrl-C, `SIGTERM` or `SIGHUP`, the command stops the active worker
and recovers the completed units. In a combined run, either outcome stops
collection before memory. Caller-process failures and executable changes
abort without a timing recovery file.

With `-o results.json`, look for incomplete timing evidence in
`results.partial.json` beside the requested output. If that path exists, the
command tries `results.partial-2.json` and successive numbers. Existing files
are preserved, even with `--force`.

If publishing a complete timing result fails, or if incomplete evidence
cannot be saved beside the output, the command tries a uniquely named file
in the system temporary directory and prints its path to stderr. Incomplete
evidence from runs without an output path follows the same fallback. Move or
copy the file before the system cleans temporary storage. If the recovery
write fails, copy the JSON between the BEGIN/END markers on stderr.

Use `criterion report` or `criterion plot` to inspect recovered timing
evidence. Saved-run timing comparisons require a complete collection.

## Replace saved results

Add `-f` (`--force`) alongside `-o results.json` (`--output results.json`) to
replace an existing regular file atomically after collection and encoding.
Without `--force`, an existing destination is rejected before setup. Symlinks
and directories are rejected in both modes. Preflight and collection leave
existing evidence untouched; a publication failure retains the document for
recovery.
