# Changelog

## 0.1.0 - 2026-12-15

First release. Requires Swift 6.2 or later on Linux or macOS 14 or later.

- Define synchronous or asynchronous benchmarks, with optional setup and
  teardown. Use the same definitions in a standalone command and in tests.
- Measure calibrated batches, run matched comparisons, and repeat timing in
  fresh processes to see how estimates vary between workers.
- Collect allocation traffic and peak resident memory in separate workers.
- Save results as JSON, generate offline HTML reports, and compare saved runs.
  Opt into timing and allocation budgets for CI.
- Record execution conditions and collect optional process diagnostics.
  Hardware counter profiles depend on the Linux kernel and hardware.

Allocation profiling uses experimental allocator interfaces. See
[platform coverage](docs/MEMORY.md#backend-coverage) for the available metrics.
The public API and saved result format may change before 1.0.
