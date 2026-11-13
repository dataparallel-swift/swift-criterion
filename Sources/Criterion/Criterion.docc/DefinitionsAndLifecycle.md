# Definitions, occurrences and fixture lifetime

Understand which parts of the definition API are optional and what is executed.

A ``Benchmark`` pairs an optional deferred setup with a sync or async operation.
Closures are the starting point. ``BenchmarkOperation`` and ``AsyncBenchmarkOperation``
are optional concrete alternatives for reusable implementations and compiler-dependent
specialization. Typed throws work with both forms. The harness owns repetition,
input opacity and output observation/release. Unrelated captured constants are not
made opaque; captured reference state remains caller-owned.

``BenchmarkGroup`` qualifies names. ``BenchmarkSuite`` optionally combines independent
benchmarks, groups and comparisons. A ``BenchmarkComparison`` contains its baseline
and contenders directly; its description is optional. No workload-equivalence
contract or shared ID is required. The caller asserts comparison meaning.

Every placement requests an independent execution occurrence. Reusing a definition
independently, in several comparisons or as both baseline and contender is allowed.
Setup runs anew for every selected occurrence; execution IDs and recorded rounds
are separate. Closures' captured reference state is not cloned. Names are labels,
so filtering matches every occurrence with that label. Partially selected comparisons
run independently. There is no source-location-based identity or duplicate warning.

After setup, the input is reused through unmeasured warmup, calibration and samples.
An optional teardown closes the resource once, outside timing. For example:

```swift
let benchmark = Benchmark("resource", setup: { try openResource() },
                          teardown: { try $0.close() }) { resource in
    try resource.performOneOperation()
}
```

Teardown also runs after operation failure or cooperative cancellation, and receives
the input even if setup itself requested cancellation before returning successfully.
A throwing setup is responsible for its own partial resources. Async setup/operations/
teardown inherit caller isolation; they need not be Sendable. Teardown is attempted
on the cancelled task, so an awaited cleanup API may itself report cancellation.
There is no cancellation-shield task or blocking bridge.

Comparison fixtures coexist through their rounds and are torn down in reverse
preparation order. Cleanup attempts continue even if one teardown throws.
``BenchmarkExecutionError`` records an isolated teardown failure; ``BenchmarkCleanupError``
retains execution and cleanup failures together, or multiple cleanup failures.
Failure aborts the whole suite, including remaining independent declarations, and
no successful document is published. See ``Benchmark`` for the exact lifecycle contract.
This teardown is once per occurrence, not a mutable-input reset between operations.

Configuration and definition failures throw ``BenchmarkError`` before setup.
Benchmark, group and comparison names must contain non-whitespace text; accepted
labels retain their original spelling. Unsupported reasons must also be nonblank.
Repeated names remain allowed. An empty array selection returns no results;
selecting nothing from a suite throws ``BenchmarkError/noBenchmarksSelected``.

``BenchmarkError/invalidConfiguration(field:value:requirement:)`` identifies the
field, supplied value and requirement. Error descriptions are readable diagnostics;
use the error cases and fields for programmatic handling rather than parsing text.
The CLI translates configuration fields into flag names without repeating the
library's validation rules.

Evidence validation and semantic decoding failures use ``BenchmarkDocumentError``.
Malformed JSON, missing keys and type mismatches retain Swift's `DecodingError`
and its coding path. Publication failures use ``BenchmarkPublicationError`` and
retain the destination and underlying error. All public Criterion error types
provide readable `CustomStringConvertible` descriptions; Foundation's
`LocalizedError` presentation is not currently provided.
