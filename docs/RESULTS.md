# Result documents and comparison evidence

This explanation describes the version 1 persistence model for contributors.
For public usage, see the DocC **Persist benchmark results** guide and API reference.
BenchmarkSuite collects shuffled matched rounds and CriterionCLI publishes their
documents from a standalone executable.

## Document boundary

`BenchmarkDocument` is one complete successful run, encoded as JSON. It requires
`schemaVersion`, `method`, `provenance`, `cases`, `executionOrder`, `comparisons`
and `comparisonEstimates`. Readers accept version 1 only, check the version before
other fields, and throw for unsupported versions. Required evidence cannot be
omitted. Unknown extra object keys are ignored for forward-compatible annotations;
unknown method identifiers, execution modes, statuses and units are rejected.
There is no migration or legacy native-protocol importer.

The Codable representation of the public records defines field names. Enumerated
outcomes use Swift's externally tagged representation: for example
`{"unsupported":{"reason":"missing backend"}}`. A measured outcome contains
its result under `measured._0`. Provenance evidence uses an explicit `status` of
`known` with `value`, or `unavailable` with `reason`. Missing source revision or
build information must have an unavailable reason; an absent dirty flag means
unknown, not clean. Provenance includes the Criterion source alongside consumer
sources. Toolchain, OS, architecture, processor count, build configuration,
command line and intentionally selected environment entries are caller supplied.
The library neither spawns discovery commands nor captures the entire environment.

A suite collection invocation shares a generated run UUID, logical process UUID
and Unix wall-clock start time. Direct calls create separate runs. The process
token identifies this loaded library instance, not an OS PID or cross-process
campaign. Monotonic elapsed timing remains independent of wall-clock provenance.
The initial model does not support forked-process collection.

A case is measured or explicitly unsupported. Setup/operation failure aborts
execution; a partial or failed run has no successful document representation.
An unsupported case has a nonblank reason and no timing values. An unavailable
regression or interval still retains its raw measured evidence and diagnostics.

## Measurement meaning

Method identifiers pin calibrated batches, nanoseconds, declared operations,
OLS with an intercept, 95% percentile pairs-bootstrap intervals, bounded geometric
calibration, balanced shuffled multiplier blocks and the SplitMix64 rejection
sampler. Configuration retains counts, budgets and separate schedule/bootstrap
seeds. Calibration retains its ordered observations, target, final measured base
and termination reason. Warmup is represented by its configured count and excluded
policy, not fabricated statistical observations.

Each raw observation contains a positive operation count and a nonnegative elapsed
nanosecond count. The effective multiplier array and measurement timeline retain
execution order. A raw batch stays one statistical observation; it is never
expanded into invocation samples. Setup and analysis are excluded. Output
observation and release occur inside every timed repetition. Native async results
include awaiting completion, suspension, resumption and ownership costs; their
execution mode is persisted separately from synchronous timing.

The consumer's contract identifies the workload, describes one declared operation,
and states execution mode and fixture mutation scope. A fixed loop of 1000 updates
inside an operation remains one operation; reports never divide by that 1000.
Inputs are set up once and reused. Reference semantics and any operation-local
copies remain caller-owned; the scope annotation supplies no reset mechanism.
These labels are consumer assertions, not a proof of equivalent computation.

## Comparison eligibility

An organizational `BenchmarkGroup` does not establish pairing. A comparison has
its own UUID, a baseline, distinct contenders and explicit round UUIDs. Every
member must be measured in this document's run/process, share configuration and
workload contract, and declare mutation scope. Each case belongs to at most one
comparison; one comparison may have multiple contenders sharing a baseline.

Rounds cover every member sample exactly once, in per-case sample order, and
record their effective multiplier and actual member execution order. Each round
must occupy consecutive positions in the measurement timeline. Configuration
pins each member's multiplier schedule; separately calibrated bases may differ.
Warmup and calibration traces belong to each case and are outside the statistical
measurement timeline. Library-collected comparisons include optional versioned `ordering` evidence
(`shuffledRoundsV1` with its seed); decoding replays that member shuffle. Older
records without this field retain only recorded-order evidence.
The collector owns faithful recording; metadata validation
cannot detect invented chronology or guarantee absence of environmental drift.

For each contender, the estimator is the median of round-wise
`baseline.nsPerOperation / contender.nsPerOperation`. Values above one favour the
contender. The 95% percentile interval resamples complete round ratios with the
configured bootstrap seed and count. It is not a ratio of OLS slopes. Any zero
elapsed batch makes this comparison unavailable; invalid rounds are not silently
dropped. Separate process runs require a different future campaign design.

## Validation and publication

`BenchmarkResult` decoding replays calibration and the seeded multiplier schedule,
checks operation counts, and recomputes descriptive statistics, OLS and bootstrap
analysis. Document construction/decoding additionally checks contracts, identities,
timeline coverage, rounds and derived comparisons. Floating estimates allow a small tolerance
for target/toolchain rounding, as specified by `BenchmarkResult.validate()`;
statuses, counts and budgets must match exactly. Decoding therefore costs analysis
work, including bootstrap resampling. Standalone statistic fragments provide
structural Codable decoding; the result/document boundaries own consistency checks.
Inputs are evidence files, not a resource-limited parser for hostile payloads.

Writing encodes a complete temporary sibling, then atomically creates the final
name with a hard link. Existing destinations are never replaced. Failure removes
the temporary file and leaves existing content intact. The filesystem must support
hard links; this is atomic publication, not a power-loss durability guarantee.
