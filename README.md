# Criterion

Benchmark Swift code, inspect how measurements vary, and compare results across
revisions. Inspired by [Haskell Criterion](https://hackage.haskell.org/package/criterion).

- **Criterion** measures synchronous and asynchronous operations from Swift, including
  from a test target.
- **CriterionCLI** turns the same definitions into a standalone timing and memory
  benchmark executable.
- **`criterion`** turns saved results into interactive HTML reports, plots and comparisons.
  It can also check explicit regression budgets in CI.

## Example report

![An array sum benchmark report showing batch timings, a fitted line and allocation results](docs/images/array-sum-report.png)

The report includes the measured batches, timing estimates and intervals, and
allocation counts. Readers can inspect the charts and download the original data
from the HTML file without a network connection.

## Get started

Requires Swift 6.2 or later on Linux or macOS 14 or later. Allocation profiling is
experimental and uses private allocator interfaces on both platforms. See the
[memory platform coverage](docs/MEMORY.md#backend-coverage).

Add this dependency to your `Package.swift`:

```swift
.package(
    url: "https://github.com/dataparallel-swift/swift-criterion.git",
    .upToNextMinor(from: "0.1.0")
)
```

[Measure an operation in Swift](Sources/Criterion/Criterion.docc/GettingStarted.md),
[build a benchmark executable](Sources/CriterionCLI/CriterionCLI.docc/StandaloneBenchmarks.md),
or [generate a report](Sources/CriterionTool/CriterionTool.docc/ComposingReports.md).
From a checkout, run `scripts/build-docs.sh --serve` to browse the DocC API reference
and guides locally.

The API and saved result format may change before 1.0. See the [release notes](CHANGELOG.md)
for the scope of 0.1.0.

## Contributing

Start with `swift build` and `swift test`. The [contribution guide](CONTRIBUTING.md)
covers validation and reporting issues. The [fidelity harness](Examples/Fidelity/README.md)
provides reproducible checks of timing and memory measurements.

Licensed under the [Apache License 2.0](LICENSE).
