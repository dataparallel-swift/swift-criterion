# Result documents and comparison evidence

This explanation describes the version 2 persistence model for contributors.
For public usage, see the DocC **Persist benchmark results** guide and API reference.
BenchmarkSuite collects shuffled matched rounds and CriterionCLI publishes their
documents from a standalone executable.

## Document boundary

`BenchmarkDocument` is one complete successful run, encoded as JSON. It requires
`schemaVersion`, `method`, `provenance`, `benchmarks`, `executionOrder`, `comparisons`
and `comparisonEstimates`. Readers accept version 2 only, check the version before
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

Each occurrence has a UUID, display name, optional description and measured or
unsupported outcome. Names may repeat. Run/process identity is shared by the suite;
occurrence identity is new for every placement. Setup/operation/teardown failure
aborts execution and has no successful document representation. Unsupported
occurrences have explicit reasons and no timing values. Unavailable fits/intervals
retain their measured evidence. Schema 1 used names/contracts; it is rejected by
the schema-2 reader, without implicit migration.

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

Descriptions are optional caller annotations of one complete invocation. A fixed
loop of 1000 updates remains one operation; reports do not divide by that 1000.
No workload-equivalence contract, shared workload ID or mutation annotation is
required. Captured reference state and mutation/reset remain caller-owned. Setup
runs once per placement. Teardown is excluded and attempted on every post-setup
exit; execution and cleanup errors are retained together when both fail.

## Comparison eligibility

An organizational group does not establish pairing. A comparison definition owns
baseline/contender definitions; each placement creates fresh execution occurrences.
Saved BenchmarkComparisonRecord baselineID/contenderIDs and execution references
use UUIDs, never name lookup. One measured occurrence belongs to at most one
recorded group, but the same definition may be run again in any group or independently.
Repeated names and descriptions are allowed. Callers own comparison meaning,
including mixed sync/async boundaries. Readers check mechanical evidence, not
workload equivalence.

Complete rounds cover every member's samples exactly once and occupy consecutive
positions in the measurement timeline. Configuration pins each member's multiplier
schedule; separately calibrated bases may differ. Member ordering is recorded as
shuffledRoundsV1 with a separate seed and replayed on decode. Optional nil ordering
supports records that retain only observed chronology. Calibration/warmup are
outside that timeline. Unsupported members are reported, supported members run
independently, and the comparison has no rounds and unavailable estimates.

For each contender, the estimator is the median of round-wise
`baseline.nsPerOperation / contender.nsPerOperation`. Values above one favour the
contender. The 95% percentile interval resamples complete round ratios with the
configured bootstrap seed and count. It is not a ratio of OLS slopes. Any zero
elapsed batch makes this comparison unavailable; invalid rounds are not silently
dropped. Separate process runs require a different future campaign design.

## Validation and publication

`BenchmarkResult` decoding replays calibration and the seeded multiplier schedule,
checks operation counts, and recomputes descriptive statistics, OLS and bootstrap
analysis. Document construction/decoding additionally checks occurrence identities,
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

`BenchmarkDocument.preflightWrite(to:)` tests a new destination by creating,
hard-linking and removing a probe in the parent directory. CriterionCLI performs
this check before setup. The check does not reserve the destination: space,
permissions and directory contents may change during collection. Preflight and
publication failures carry the requested URL in `BenchmarkPublicationError`.

Programmatic `BenchmarkCommand.run` separates collection from publication: it
returns the document and requested output URL without writing them. The caller
can call `BenchmarkCommandResult.publish()` and retain the result if writing
fails. The executable prints its summary before publication. On publication
failure it attempts a uniquely named recovery JSON file in the system temporary
directory and prints the recovery path to stderr. If that fails too, it prints
the complete JSON between BEGIN/END markers on stderr. Publication failure exits
nonzero even when recovery succeeds. Recovery files persist for the user to move;
they remain subject to the system's temporary-file cleanup policy. Execution or
teardown failure never produces a successful document or recovery file.
