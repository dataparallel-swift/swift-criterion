# Compare implementations in matched rounds

Use a comparison when your question calls for measurements collected together.
The caller decides whether the operations perform meaningfully comparable work.

## Define the comparison

A comparison contains its members directly:

```swift
import Criterion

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
let result = try BenchmarkRunner.run(suite)
```

Do not repeat comparison members in `benchmarks:` unless you also want independent
runs. Each inclusion gets its own setup, samples and teardown. Repeated values and
names are allowed without warnings or deduplication. Names are labels for selection;
occurrence IDs distinguish results, and text output disambiguates repeated labels.

Complete selected comparisons collect seeded shuffled rounds. The timing CLI
selects a whole comparison when `--filter` matches any member. With a library
runner's `matching` closure, selecting only some members runs those occurrences
independently. `BenchmarkGroup` provides optional name organization.
A comparison with an unsupported member records that member and gives an
unavailable estimate, with no matched rounds. The caller
owns whether a comparison is meaningful, including across sync/async implementations.

## Inspect the results

The suite result retains member timings, recorded rounds and execution order.
Build a document with ``BenchmarkSuiteResult/document(provenance:)`` to obtain
validated comparison estimates. See <doc:PersistingResults> for provenance and
persistence, and ``BenchmarkComparisonEstimate`` for the direction of the ratio.

For a performance gate, choose the acceptable range in the reported ratio's
units and run the comparison in a controlled release environment. To establish
that two implementations are within that range, require the entire confidence
interval to fall inside it. An interval crossing a boundary leaves that
decision unresolved.

Use `BenchmarkRunner.runAsync` for comparisons containing async members.
See <doc:DefinitionsAndLifecycle> for how definitions, result identities and
fixture lifetimes fit together.
