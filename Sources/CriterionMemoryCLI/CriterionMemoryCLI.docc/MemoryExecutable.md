# Add a memory executable

Share benchmark definitions while keeping allocator instrumentation out of timing.

## Add the target

Expose `makeBenchmarks()` from a `BenchmarkDefinitions` target depending on
`Criterion`. Add a separate executable target depending on that target and
`CriterionMemoryCLI`:

```swift
.executableTarget(name: "MemoryBenchmarks", dependencies: [
    "BenchmarkDefinitions",
    .product(name: "CriterionMemoryCLI", package: "swift-criterion"),
])
```

Its entire `main.swift` can be:

```swift
import BenchmarkDefinitions
import CriterionMemoryCLI

await BenchmarkCommand.main(makeBenchmarks())
```

Use `try await` if your definition factory throws. Keep the timing executable's
imports and dependencies on `CriterionTimingCLI`; do not link `CriterionMemory`
or `CriterionMemoryCLI` into it. Both CLI modules export `BenchmarkCommand`.
The repository's Standalone and Comparisons examples include both executables.

## Select and collect

```sh
swift build -c release --product MemoryBenchmarks
.build/release/MemoryBenchmarks --list
.build/release/MemoryBenchmarks --filter sum --operations=100 -o memory.json
```

Run with `--help` for the generated option list. The last value wins for
repeated single-value options such as `--operations`. Repeat `--filter` to
select names matching any requested substring. Usage errors exit with status
64 before any worker starts. Worker and publication failures exit with status 1.

Filters can select several occurrences. For one specific declaration use
`--occurrence N`, taking its number from `--list`. Numbers refer to the whole
suite and do not change when filtering. The parent launches itself in internal
worker mode; definitions and declaration order must be deterministic across
launches. Setup remains deferred until the selected worker executes it.

Allocation collection covers complete operations, including output observation
and destruction. Setup, explicit warmup and teardown are outside. See
`BenchmarkCommand.usage` for options and CriterionMemory's **Understand memory
measurements** article for metric interpretation, including RSS and unavailable
macOS heap accounting.

## Recover an interrupted run

Worker failure stops scheduling and exits nonzero. SIGINT, SIGTERM or SIGHUP
sent to the command terminates the active worker and removes its temporary
files. A signal ignored when the command starts, such as SIGHUP under `nohup`,
stays ignored. Pass `--timeout SECONDS` to terminate a worker that runs longer.
There is no timeout by default. After a worker failure or interruption, the
requested output file contains an incomplete document with the earlier results,
selected occurrences and the failed occurrence. It contains no partial
measurement from the failed worker. Unsupported definitions produce declared
unsupported records rather than measurements.

A detected change to the executable aborts collection without writing or
recovering JSON. Completed rows already printed to the terminal remain visible.

Without `--force`, publication never replaces an existing destination; with it,
complete evidence atomically replaces a regular file. Preflight catches common
errors before any worker starts but cannot reserve future filesystem conditions.
If publication fails, or a failed run has no requested destination, the command
writes recoverable JSON to temporary storage and prints its path on stderr. If
stderr is unavailable, look for `criterion-memory-recovery-*.json` in the system
temporary directory. If recovery to temporary storage fails, the command prints
the JSON itself on stderr. Completed result rows go to stdout once. Status and
diagnostics go to stderr. Output from user benchmarks cannot corrupt the private
worker result channel.

Use `BenchmarkCommand.run` for explicit arguments and separate `publish()`;
inspect `succeeded` because worker failure returns an incomplete document.
Provide the path of an executable whose entry point calls this module's `main`
with the same definitions and metadata. For current-process library execution,
use `MemoryBenchmarkRunner.measure` or caller-isolated `measureAsync` from
`CriterionMemory`; that caller owns process isolation.

## Replace saved results

Add `-f` (`--force`) alongside `-o results.json` (`--output results.json`) to
replace an existing regular file atomically after collection and encoding.
Without `--force`, an existing destination is rejected before setup. Symlinks
and directories are rejected in both modes. Preflight and collection leave
existing evidence untouched; a publication failure retains the document for
recovery.
Incomplete memory collection never replaces old results. The executable saves
that evidence to a recovery file instead and exits nonzero.
