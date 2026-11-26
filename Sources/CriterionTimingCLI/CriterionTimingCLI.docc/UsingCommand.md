# Control command execution and result publication

Use the command library when your executable needs custom output or recovery.
Start with <doc:StandaloneExecutable> for a complete minimal executable.

## Run with explicit arguments

Use ``BenchmarkCommand``'s `run` overloads for explicit arguments and error handling;
`run` collects in the caller's process and preflights `--output`. Call
``BenchmarkCommandResult/publish()`` on the returned result to write the document.

Import your shared definition target alongside `CriterionTimingCLI` and Foundation.
The example assumes it exposes `makeBenchmarks()`.

```swift
import BenchmarkDefinitions
import CriterionTimingCLI
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
let recoveryURL = URL(fileURLWithPath: "recovered-results.json")
let benchmarks = makeBenchmarks()
let result = try await BenchmarkCommand.run(benchmarks, arguments: arguments)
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

## Match the production execution context

`main` and `run` default to the caller's actor isolation. The usual top-level
`main.swift` call therefore uses the main actor. A standalone worker enters the
same executable and chooses its actor or executor there. Actor isolation and
OS thread placement are independent. The timing document records the OS thread
role and the process's thread count at entry to each first statistical batch.
Async operations can resume on another thread. To run a suite on Swift's
concurrent executor, create its definitions and call the command inside an
`@concurrent` function. This example assumes a nonthrowing definition factory.

```swift
import BenchmarkDefinitions
import CriterionTimingCLI

@concurrent func runBenchmarks() async {
    await BenchmarkCommand.main(makeBenchmarks())
}

await runBenchmarks()
```

Use the actor or executor your production code uses when its execution context
affects performance. Criterion's **Measure native async work** guide describes
how to match the context and whether to include executor hops in the measurement.

## Choose output and progress

`--help` prints the generated option list. Use either `--samples 10` or
`--samples=10`. If a single-value option appears more than once, the last value
wins. Repeat `--filter` to select names matching any requested substring.
A match on any qualified comparison member selects the whole comparison.
Use `--list` to see every selected member. Smoke uses the same selection and
executes the selected definitions in-process.
The executable exits with status 64 for usage errors and 1 for execution or
publication failure. `run` returns help as text and throws argument errors.

For full timing runs, `main` launches one fresh process per independent
measurement or matched comparison, sequentially. Use `--in-process` to run the
selection in one process, including under a debugger or profiler that does not
follow child processes.
Fresh workers separate allocator and runtime history between independent
measurements. A fully supported comparison shares process state across matched
rounds. If any member is unsupported, each supported member gets its own
worker and the comparison reports no matched ratio. Unsupported cases need
no worker. During worker collection, SIGINT, SIGTERM or SIGHUP sent to the
command terminates the active worker and removes its temporary files. A signal
ignored when the command starts, such as SIGHUP under `nohup`, stays ignored.
Interruption and detected executable rebuilds stop collection without
publishing a document.

`main` reads argv, writes “Running …” status to stderr, and streams each completed
benchmark's result to stdout once. A comparison delivers its member timings and
ratios together after the whole group finishes teardown. These rows use the same
format as the complete report returned by `run`; `main` does not repeat that report
at the end. Writes are immediate, including when stdout is redirected. If a later
benchmark fails, earlier rows remain visible. Optional JSON publication starts
only after the whole run succeeds.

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

## Recover from publication failure

If the requested write fails, it saves complete JSON to a uniquely named file in the
system temporary directory and prints its path to stderr. Move or copy that file
before the system cleans temporary storage. If recovery also fails, it prints
the complete JSON between BEGIN/END markers on stderr so it can be copied to a
file. Both publication failure paths exit nonzero; an existing destination is
never replaced. Neither execution nor teardown failure publishes or recovers a
successful document.

Direct library callers can use `BenchmarkRunner.run`/`runAsync` on an array or a suite. Array runs return measured
results; suite runs additionally retain unsupported and comparison evidence.

Results record the OS, architecture, processor count, and the Swift compiler and
build configuration inferred when Criterion was compiled. Stamp source revisions,
other build details and intentional environment settings with
``BenchmarkCommandMetadata``; unstamped revisions are explicitly unavailable. A future
memory executable can import a shared definition target without CriterionTimingCLI.

## Replace saved results

Add `-f` (`--force`) alongside `-o results.json` (`--output results.json`) to
replace an existing regular file atomically after collection and encoding.
Without `--force`, an existing destination is rejected before setup. Symlinks
and directories are rejected in both modes. Preflight and collection leave
existing evidence untouched; a publication failure retains the document for
recovery.
