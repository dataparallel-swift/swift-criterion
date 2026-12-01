# Definitions, occurrences and fixture lifetime

Understand which parts of the definition API are optional and what is executed.

## Definitions describe work

A ``Benchmark`` pairs an optional deferred setup with a sync or async operation.
Closures are the starting point. ``BenchmarkOperation`` and ``AsyncBenchmarkOperation``
are optional concrete alternatives for reusable implementations and compiler-dependent
specialization. Typed throws work with both forms. The harness owns repetition,
input opacity and output observation/release. Unrelated captured constants are not
made opaque; captured reference state remains caller-owned.

``BenchmarkGroup`` qualifies names. ``BenchmarkSuite`` optionally combines independent
benchmarks, groups and comparisons. A ``BenchmarkComparison`` contains its baseline
and contenders directly. Its description is optional, and the caller decides
whether the inputs and work make a meaningful within-suite comparison.

## Describe work for saved runs

Attach a `comparisonKey` to match a case across renames or regrouping, and a
``BenchmarkWorkload`` to describe the work performed by one invocation. Both are
optional. For example, reuse the input count when declaring a buffer sum.

```swift
let count = 1_048_576
let sum = Benchmark(
    "buffer sum",
    comparisonKey: "sum.buffer",
    workload: BenchmarkWorkload(
        elementsPerOperation: count,
        logicalBytesPerOperation: count * MemoryLayout<Double>.stride,
        settings: ["elementType": "Double", "shape": String(count)]
    ),
    setup: { Array(repeating: 1.0, count: count) }
) { values in
    values.reduce(0, +)
}
```

Put a setting in the map when changing it should prevent a saved-run comparison.
For example, scratch reuse and task count can change the work inside the measured
boundary. Reuse the same configuration values in the definition and setup so the
metadata describes the actual input. See <doc:PersistingResults> for how these
declarations appear in saved evidence.

## A definition can produce several results

A definition describes work; an **occurrence** is one inclusion of that definition
in a run. For example, using the same definition independently and as a comparison
baseline requests two occurrences. Each receives its own result ID, setup and
cleanup. This lets comparisons retain their own samples without silently sharing
measurements with an independent run.

Names are display labels, so two occurrences can have the same name while their
IDs distinguish their results. Filtering selects every occurrence with a matching
name. Captured reference state is not cloned when a definition is reused; the
caller still owns that state's sharing and mutation.

See <doc:SharingDefinitions> for sharing definitions between targets, and
<doc:ComparingBenchmarks> for declaring comparisons.

## Input lifetime spans the run

After setup, the input is reused through unmeasured warmup, calibration and samples.
An optional teardown closes the resource once, outside timing. For example:

```swift
let benchmark = Benchmark("resource", setup: { try openResource() },
                          teardown: { try $0.close() }) { resource in
    try resource.performOneOperation()
}
```

Keeping input alive across samples avoids introducing fixture generation into
the timing boundary. It also means that teardown closes the run's resources;
it does not reset mutable state between operations. For comparisons, all members'
inputs coexist so every round can use the same prepared state. This lifetime can
matter for memory pressure and shared resources when choosing a comparison.

Failure still requires cleanup. The runner attempts all prepared teardowns before
reporting failure, and retains cleanup errors alongside the original execution
error. This prevents a cleanup failure from hiding the reason the run stopped.
See ``Benchmark`` for the exact lifecycle contract and ``BenchmarkCleanupError``
for combined failures. See <doc:AsyncBenchmarks> for isolation and cancellation.

## Errors distinguish execution from evidence

The error categories reflect which part of the run needs attention.
``BenchmarkError`` describes invalid definitions, selection or runtime settings;
``BenchmarkExecutionError`` adds benchmark and phase context to a failure during
execution. Their structured fields let a caller decide what to do without parsing
a diagnostic string. The CLI can translate configuration field names into flags
while the library retains the validation rules.

Saved evidence introduces a different boundary: it can be syntactically valid
JSON yet describe inconsistent measurements. ``BenchmarkDocumentError`` reports
unsupported or inconsistent evidence; malformed JSON and field types retain
Swift's `DecodingError` and coding path. ``BenchmarkPublicationError`` describes
a failure to save a completed document, retaining both the destination and the
original error. Separating publication from execution lets the caller recover
measurements without treating a failed write as a failed benchmark.
