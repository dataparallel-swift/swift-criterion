# Definitions, occurrences and fixture lifetime

Understand which parts of the definition API are optional and what is executed.

## Definitions describe work

A ``Benchmark`` pairs an optional deferred setup with a sync or async operation.
Closures are the starting point. ``BenchmarkOperation`` and ``AsyncBenchmarkOperation``
are optional concrete alternatives for reusable implementations and compiler-dependent
specialization. Both forms support typed throws. Criterion chooses the batch
sizes and observes the returned values during timing. Pass the data you want
the optimizer to treat as unknown through setup. You still own any state
captured by the operation.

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

An **occurrence** is one use of a benchmark definition in a run. For example, using the same definition independently and as a comparison
baseline requests two occurrences. Each receives its own result ID, setup and
cleanup. This lets comparisons retain their own samples without silently sharing
measurements with an independent run.

Names are display labels, so two occurrences can have the same name while their
IDs distinguish their results. Filtering selects every occurrence with a matching
name. If a reused definition captures a reference, the occurrences share that
reference. The caller manages access to the shared state.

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
the timed work. Teardown runs once after measurement. If the operation mutates
the fixture, its next invocation sees the mutated state. For comparisons, all members'
inputs coexist so every round can use the same prepared state. This lifetime can
matter for memory pressure and shared resources when choosing a comparison.

Failure still requires cleanup. The runner attempts all prepared teardowns before
reporting failure, and retains cleanup errors alongside the original execution
error. This prevents a cleanup failure from hiding the reason the run stopped.
See ``Benchmark`` for the exact lifecycle contract and ``BenchmarkCleanupError``
for combined failures. See <doc:AsyncBenchmarks> for isolation and cancellation.

## Errors distinguish execution from evidence

``BenchmarkError`` reports invalid definitions, selections or settings.
``BenchmarkExecutionError`` identifies the failing benchmark and phase, such
as setup or a measured batch. Read the fields on these errors when handling
failures in your own runner.

When reading results, `DecodingError` identifies malformed JSON or fields.
``BenchmarkDocumentError`` identifies unsupported or inconsistent timing or
bundle contents. When saving a result, ``BenchmarkPublicationError`` includes
the destination and the underlying error so you can save the completed
measurements elsewhere.
