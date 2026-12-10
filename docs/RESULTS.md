# Result documents and comparison evidence

This explanation describes the timing persistence model for contributors.
For public usage, see [Persist benchmark
results](../Sources/Criterion/Criterion.docc/PersistingResults.md) and the API
reference. BenchmarkSuite collects shuffled matched rounds and CriterionCLI
publishes their documents from a standalone executable.

## Document boundary

`BenchmarkDocument` is one complete successful run, encoded as JSON. It
requires `schemaVersion`, `method`, `provenance`, `processPolicy`, `benchmarks`,
`executionOrder`, `comparisons` and `comparisonEstimates`. Readers accept
version 1 only, check the version before other fields, and throw for
unsupported versions. Required evidence cannot be omitted. Unknown extra object
keys are ignored for forward-compatible annotations; unknown method
identifiers, execution modes, statuses and units are rejected. There is no
migration or legacy native-protocol importer.

After a timing worker failure or parent interruption, the CLI can recover a
prefix in a separate `criterion-timing-recovery` envelope. It contains the
original unit selection, configuration and pass count, the completed unit
visits and their member IDs in launch order. The stop reason is either a worker
failure at the next visit or a parent interruption with the next planned visit
if any remain.
An interrupted visit may have been pending or in flight. Readers replay the
seeded worker schedule to the stopping point and validate membership, timeline
and matched rounds in the recovered evidence. A partially completed pass can
contribute whole units. Recovery retains per-worker estimates without
between-process summaries. The envelope is distinct from a complete timing
document or result bundle.

The representation uses explicit tags and named payload keys. Outcomes use
`{"status":"measured","result":{...}}` or
`{"status":"unsupported","reason":"missing backend"}`. Regression uses `status:
"available"` with `fit`, or `status: "unavailable"` with `reason` and an
optional diagnostic `fit`. Bootstrap intervals use `status`, `lower`, `upper`
and `diagnostics` when available, or `status`, `reason` and `diagnostics` when
unavailable. Comparison estimates use `status`, `median`, `lower`, `upper`,
`rounds` and `resamples`, or `status` and `reason`. Member ordering uses
`{"algorithm":"shuffledRoundsV1","seed":"12345"}`. Unknown tags are rejected;
there are no Swift positional associated-value keys. Optional absent fields are
omitted on encoding; readers also accept JSON null for those fields.

Every full-width `UInt64` is a canonical decimal string: schedule, bootstrap
and member-order seeds; configured/calibration nanosecond targets; and raw
elapsed nanoseconds. Canonical strings contain only ASCII digits, with no
leading zeroes except `"0"`, and must fit `UInt64`. Signs, spaces and radix
prefixes are forbidden. JSON numbers are rejected for these fields. Public
Swift properties remain numeric. The CLI accepts decimal or `0x`/`0X`-prefixed
hexadecimal seeds, independently of this storage representation. Strings
preserve exact evidence through JSON tools that otherwise round large integers
to binary64.

Counts and indices remain JSON numbers in `0...(2^53 - 1)`. This bound
preserves exact counts through binary64 JSON tools and the regression's integer
coordinates, while full-width timing and seed values use strings. Each count
still has its own positivity and consistency requirements. Configuration bounds
cover sample, calibration, iteration and bootstrap budgets; provenance bounds
the processor count. Derived counts, multipliers and indices are checked
against those bounded inputs and actual evidence. Statistical estimates and
Unix timestamps remain binary64 JSON numbers; they do not promise exact integer
arithmetic. `BenchmarkMethod.integerEncoding` and `.enumEncoding` identify
these conventions.

Provenance evidence uses an explicit `status` of `known` with `value`, or
`unavailable` with `reason`. Missing source revision or build information must
have an unavailable reason; an absent dirty flag means unknown, not clean.
Provenance includes the Criterion source alongside consumer sources. The library
types take every field from the caller. The command layer fills OS (with the
macOS build or Linux kernel release), architecture, processor count and model, and
gets the default toolchain and build configuration from Criterion's build.
Source revisions and environment entries remain caller supplied. Nothing
spawns discovery commands or captures the entire environment.

`toolchainSource` identifies where the known `toolchain` value came from.
`compilerRelease` records the release number obtained from the compiler.
`compilerBuild` records the compiler's build number where available.
`buildStamp` identifies a caller-supplied compiler build. An absent
source means the origin was unrecorded, including for older documents.
Unavailable toolchain evidence omits the source.

A collection identity comprises a generated run UUID, a logical process UUID
for the loaded library instance, and a Unix wall-clock start time. With
`inProcess` policy, every measurement has the document's identity. With
`freshWorkers` policy, the document identifies the parent invocation. Each
independent measurement and each comparison with matched rounds has a distinct
worker identity. Members share a worker identity only in comparisons with
matched rounds. `firstBatchThread` records whether a case entered its first
statistical batch on the `main` or a `secondary` OS thread, and
`firstBatchProcessThreadCount` records the process's OS thread count at that
point where the platform reports it. Monotonic elapsed timing is independent of
the wall clock.

Each result carries an occurrence UUID alongside its display name, optional
description and outcome. This separates execution identity from labels: reusing
a definition produces another result even if its name is unchanged. See the [lifecycle
explanation](../Sources/Criterion/Criterion.docc/DefinitionsAndLifecycle.md)
for the definition-to-occurrence model. Setup/operation/teardown failure aborts
execution and has no successful document representation. Unsupported
occurrences have explicit reasons and no timing values. Unavailable
fits/intervals retain their measured evidence. Other schema versions are
rejected without implicit migration.

### Timing environment

`timingEnvironment` is optional timing evidence collected by
`--observe-environment`. Entries identify the measured process and follow
actual launch order. There is one entry per measured process, shared by
members of a matched comparison. An in-process run has one observation for
the whole measured selection. Unsupported cases have no observation of their
own. The section is empty when observation was requested and every case was
unsupported. A recovery keeps the observations for its validated prefix.

The `before` and `after` snapshots bracket the collection lifecycle, including
setup, warmup, calibration, statistical batches, analysis and teardown. Linux
records the sampling thread's allowed CPU list and visible cgroup v2 evidence.
The cgroup snapshot has the leaf's effective cpuset and lists the leaf and its
visible ancestors in that order. Each group records directory identity,
`cpu.max` quota and period, and cumulative throttled periods and microseconds
from `cpu.stat`, where available. These integers use decimal strings. A
known unlimited (`max`) quota omits `quotaMicroseconds`. Mount and namespace
boundaries can hide ancestor limits. Throttling deltas use matching group identities
and nondecreasing counters. macOS records system thermal state and Low Power
Mode. Failed or unsupported probes carry a reason.

## Measurement meaning

Method identifiers pin calibrated batches, nanoseconds, declared operations,
OLS with an intercept, 95% percentile pairs-bootstrap intervals, bounded
geometric calibration, balanced shuffled multiplier blocks and the SplitMix64
rejection sampler. Configuration retains counts, budgets and separate
schedule/bootstrap seeds. Calibration retains its ordered observations, target,
final measured base and termination reason. Warmup is represented by its
configured count and excluded policy, not fabricated statistical observations.

Each raw observation contains a positive operation count and a nonnegative
elapsed nanosecond count. The effective multiplier array and measurement
timeline retain execution order. A raw batch stays one statistical observation;
it is never expanded into invocation samples. Setup and analysis are excluded.
Output observation and release occur inside every timed repetition. Native
async results include awaiting completion, suspension, resumption and ownership
costs; their execution mode is persisted separately from synchronous timing.

Descriptions are optional caller annotations of one complete invocation. A
fixed loop of 1000 updates remains one operation; reports do not divide by that
1000. No workload-equivalence contract, shared workload ID or mutation
annotation is required. Captured reference state and mutation/reset remain
caller-owned. Setup runs once per placement. Teardown is excluded and attempted
on every post-setup exit; execution and cleanup errors are retained together
when both fail.

## Comparison eligibility

An organizational group does not establish pairing. A comparison definition
owns baseline/contender definitions; each placement creates fresh execution
occurrences. Saved BenchmarkComparisonRecord baselineID/contenderIDs and
execution references use UUIDs, never name lookup. One measured occurrence
belongs to at most one recorded group, but the same definition may be run again
in any group or independently. Repeated names and descriptions are allowed.
Callers own comparison meaning, including mixed sync/async boundaries. Readers
can establish that the recorded batches form complete matched rounds, but
cannot determine whether the kernels perform comparable work. That semantic
judgment remains with the caller.

Complete rounds cover every member's samples exactly once and occupy
consecutive positions in the measurement timeline. Configuration pins each
member's multiplier schedule; separately calibrated bases may differ. Member
ordering is recorded as shuffledRoundsV1 with a separate seed and replayed on
decode. Optional nil ordering supports records that retain only observed
chronology. Calibration/warmup are outside that timeline. Unsupported members
are reported, supported members run independently, and the comparison has no
rounds and unavailable estimates.

For each contender, the estimator is the median of round-wise
`baseline.nsPerOperation / contender.nsPerOperation`. Values above one favour
the contender. The 95% percentile interval resamples complete round ratios with
the configured bootstrap seed and count. It is not a ratio of OLS slopes. Any
zero elapsed batch makes this comparison unavailable; invalid rounds are not
silently dropped.

## Within-worker timing diagnostics

A positive timing fit records optional `statistics.diagnostics` with
`method: "balanced-residuals-v1"` and `policy: "timing-warnings-v1"`.
`relativeBatchShift` is the signed early-to-late median shift in fitted
residuals per operation, divided by the fitted slope. An absolute shift of at
least 0.04 records `batchTimesShifted`. `maximumRelativeSlopeChange` records
the largest relative change under a single-batch deletion and warns
`influentialBatch` at 0.03. Unavailable measures are omitted. When diagnostics
are stored, the reader requires each measure exactly when replay finds it
available.
`relativeIntervalWidth` is the full interval width divided by the slope.
`mildOutliers` counts residuals beyond the 1.5 IQR fences excluding those
counted by `severeOutliers` beyond the 3 IQR fences. Interval width and outlier
counts are descriptive. Validation permits a different classification for a
batch within floating-point tolerance of an outlier fence.

An eligible `comparisonEstimates[].diagnostics` records
`method: "balanced-log-ratios-v1"` under the same policy.
`logRatioShift` is the difference of the late and early median centered
log ratios. `ratioShifted` is true if the absolute log change reaches
`log(1.03)`. This requires enough complete matched rounds and an available
ratio. Older readable documents can derive the same diagnostics from raw
observations. The reader checks stored numbers against the evidence within
floating-point tolerance. It checks stored warnings against the recorded
numbers and policy.

Warnings are advisory within a process. A quiet diagnostic can miss a uniform
slowdown or a transient disturbance. The interval quantifies uncertainty about
a pooled estimate, while a shift describes change across the observed batches.
See the [calculation and its limits](MEASUREMENT.md#within-worker-diagnostics).

## Process diagnostics

The standalone schema-1 `criterion-diagnostics` document has collection
provenance, fixed operation and warmup counts, and records in increasing suite
occurrence order. Each supported record has its own worker provenance and
process identifier. Unsupported records carry the descriptor's reason and
have no observation. A process observation has the elapsed batch nanoseconds
and either a resource counter payload or an unavailability reason.
An incomplete document contains the completed record prefix and a `failure`
with the stopped occurrence's `descriptor` and a `message`. The prefix can
be empty.

`getrusage.RUSAGE_SELF-v1` is the resource source. Its payload contains
`userMicroseconds`, `systemMicroseconds`, `minorFaults` and `contextSwitches`
as canonical unsigned decimal strings. The elapsed batch duration, also a
decimal string, uses the monotonic clock immediately around the operation
batch between two process counter reads. OS counters include runtime
activity on all threads in that worker during the bracket.

The `hardware`, `cache` and `branches` profiles record a hardware outcome per
supported worker. Available outcomes include source
`linux.perf_event_open.user-space-group-v1`, the selected PMU, the worker's
initial logical CPU IDs, and two event readings. `hardware` uses `cycles`
and `instructions`, mapped to the ARM PMUv3 aliases `cpu_cycles` (0x11)
and `inst_retired` (0x08). `cache` uses `l1d_cache` (0x04)
and `l1d_cache_refill` (0x03). `branches` uses `br_retired` (0x21) and
`br_mis_pred_retired` (0x22). Each reading contains raw `value`,
`enabledNanoseconds` and `runningNanoseconds` as decimal strings. Running
time must be positive and no greater than enabled time. A shorter running
time shows that the event ran for less than its enabled time. Affinity is
checked at the batch boundaries. An unavailable outcome contains a reason
and no counts.

An invocation with multiple profiles writes a schema-1
`criterion-diagnostic-bundle` with a `profiles` array of standalone
`criterion-diagnostics` documents in request order. The documents share
invocation provenance, fixed operation and warmup counts, and the same
occurrence descriptors. Every measured occurrence and profile has its own
worker run and process identity. Only the last document in a bundle can
contain a `failure`. Later occurrences and profiles are omitted. If only one
profile was attempted, the incomplete document stands alone.

## Result bundles

A result bundle is a JSON object with `kind` set to `"criterion-bundle"`
and a numeric `schemaVersion` of `1`. Both `timing` and `memory` are
required and contain full standalone documents. Each passes its own decoder
and retains its own run identity, provenance, method and collection evidence.
The bundle adds no run identity or measurement settings. Unknown wrapper
fields are ignored.

Reporting and comparison retain the original bytes of each input file for
downloads. Bundle members are decoded directly from their JSON objects, so
they pass through the same validation and numeric decoding as standalone
evidence. Comparison applies the saved-run rules independently to each shared
kind. See [Compose an HTML report](../Sources/CriterionTool/CriterionTool.docc/ComposingReports.md)
for the jq assembly command.

## Repeated timing workers

`repeatedUnits` is present for multiple fresh timing passes. Each unit is in
declaration order and holds a `repetitions` array with one array of occurrence
IDs per pass. Member order starts with the baseline for a comparison.
`benchmarks` and `comparisons` retain the original records and raw analysis
for each pass. `executionOrder` retains actual batch chronology. The reader
checks that grouping covers every occurrence, input metadata agrees across
passes, comparisons keep their within-worker membership, and passes are in
chronological order. One-pass documents omit the two repetition fields.

Within each unit, passes reuse the multiplier schedule, matched-round
member-order seed, and per-worker bootstrap configuration. Calibration runs
anew in each worker. The parent uses a separate random stream to shuffle
the units within each pass. The worker interval describes variation under
one within-unit schedule, so an effect from that schedule can persist across
workers.

`workerSummaries` refers to each placement by its first-pass occurrence ID.
A matched ratio summary also refers to the first-pass comparison ID. A timing
observation is one worker's positive OLS slope. A matched comparison
observation is one worker's median matched-round ratio. The median gives
every worker equal weight. The range covers available observations, and any
unavailable observation leaves the median and interval unavailable. The range
and interval encode as two-element arrays from lower to upper bound. Workers
whose estimate differs by a factor of at least 1.25 from the median of the
other estimates are flagged when there are at least five valid observations.
Flagged workers participate in all summaries.

With at least ten valid observations and no missing estimates, an approximate
95% percentile bootstrap interval resamples whole worker estimates with
replacement using the standard deterministic resampling budget and seed.
Batch-level intervals remain with individual fits. The worker interval
describes the estimated median, while the observed range describes the
collected workers. It assumes workers are treated as independent draws from
similar conditions. Small samples and drift can limit this interpretation.
The reader checks the stored summaries against the evidence. It retains
each pass's saved classification if it agrees with replay or if the
replayed factor from the median of the other estimates is within
floating-point tolerance of 1.25. Pass indices must still be unique,
sorted and refer to available estimates in a summary eligible for
unusual-pass flags.

## Comparing saved timing runs

`criterion compare` derives an unpaired comparison from two validated timing
documents with distinct run IDs and compatible method identifiers. Both timing
and memory use the same matcher. An explicit comparison key identifies a case
across group or display-name changes. Unkeyed cases match by qualified name
within their own namespace. Worker repetitions are grouped before matching.
Distinct declarations with the same matching identity are ambiguous.
Unsupported, unmatched and unidentifiable results retain their reasons.

A workload declaration records exact positive counts per operation and a
string-to-string map of compatibility settings. Optional fields preserve
readability of existing documents, and absent workloads on both sides preserve
existing comparison behavior. If either side declares a workload, equality of
both declarations is required for a relative result. Timing record metadata
must agree with its measured result. Memory selections carry the metadata in
the descriptor, including for occurrences without worker results.

The point estimate divides the baseline time by the candidate time, using
the median of worker slopes on each repeated side.
For two single-pass runs, these times are the individual OLS slopes.
Each bootstrap attempt independently draws a full resample of batches with
replacement from each run and refits both slopes with intercepts. The analysis
uses the standard deterministic resampling budget and seed, independently of
the input documents' per-run bootstrap settings. The 95% interval is the 2.5th
to 97.5th percentiles of the resulting ratios, conditional on identifiable
fits in both runs. Exhausting the attempt budget or encountering a nonpositive
slope in a jointly identifiable draw makes the interval unavailable. A
positive point estimate remains available. The interval captures batch-level
uncertainty in the two observed runs.

When both sides have at least ten workers with valid slopes, the ratio
interval independently resamples each side's workers and takes the
2.5th and 97.5th percentiles of the ratios of the resampled medians.
With repetitions on either side and fewer than ten workers on either side,
the comparison reports a point estimate when available and leaves the
interval unavailable.

Differences in recorded machine, operating system, toolchain, build,
environment or material per-case collection evidence appear as warnings.
Missing processor model, toolchain or build evidence is also surfaced. Source
and command changes are shown as context. Seeds and observed calibration
counts can vary independently. Comparisons are derived for display and the
original timing documents remain the persisted evidence.

## Resident memory evidence

Memory schema 1 records whole-process RSS in
`residentWorker.processPeakResidentBytes`, as canonical decimal bytes.
An available `residentWorker.window` uses `status: "available"` and
`value` containing `baselineBytes`, `peakBytes` (both canonical decimal
strings), and method `linux-vmhwm-setup-through-operations-v1`. Its increase
is derived as peak minus baseline. The reader requires a positive baseline
no greater than the window peak, and a window peak no greater than the
whole-process peak. The method must match the resident source.

An unavailable window has `status: "unavailable"` and a reason. Older
documents can omit the field, which leaves it unrecorded. See
[memory measurement design](MEMORY.md#resident-memory-window) for the
window boundary and resolution.

## Comparing saved memory runs

Memory comparison uses the full selection in both documents, including occurrences left
unattempted by a worker failure. Each measured side contributes one recorded
observation. The displayed changes are exact candidate-minus-baseline integer
differences. There is no resampling.

In addition to workload compatibility, deltas require equal operation counts,
warmup counts and execution modes.
Allocation and heap deltas also require the same allocator backend. RSS deltas
require the same resident-size source. A peak RSS increase delta additionally
requires an available window with the same method on both sides. Heap deltas
require tracked-heap evidence on both sides. Environment and source differences
are shown from the parent and both workers. Raw values remain visible where a
delta is withheld.

## Saved comparison verdict

`criterion compare --json` with a budget writes a
`criterion-comparison-verdict` document at `schemaVersion: 1`. Its
`baseline` and `candidate` identify the input paths. The top-level `status`
is `pass`, `regression`, or `inconclusive`. Each member of `rows` identifies
its `benchmark` (when applicable), `metric`, `status`, `reason`, and
applicable `warnings`. Rows about a metric with missing evidence or no
eligible cases omit `benchmark`. The verdict schema is independent of the
source result versions.

Top-level `warnings` cover the gate as a whole. Each entry in
`skippedCases` identifies its `benchmark`, measurement `kind` and `reason`
(`candidateOnly` or `unsupportedOnBothSides`).

For `metric: "timing"`, the nested `timing` object records
`maximumSlowdownRatio`, `slowdownRatio`, and worker `lowerBound` and
`upperBound`, where available. All ratios use candidate time divided by
baseline time. The gate evaluates the between-worker interval in its
original speedup direction. If rounding a reciprocal would place it on
the budget or across it, JSON uses the nearest representable slowdown on
the correct side. A ratio equal to the cutoff encodes as the budget.

For `allocationEvents` and `requestedBytes`, `allocation` records
`maximumIncreasePerOperation` as a decimal string. Available `baselineTotal`,
`candidateTotal`, `operations`, and signed `deltaTotal` are integer strings.
Decimal allowances support a UInt64 whole part and up to 19 fractional
digits after dropping trailing zeros.

See the [CI guide](../Sources/CriterionTool/CriterionTool.docc/GatingRegressions.md)
for compatibility, budget and exit-status rules.

## Validation and publication

`BenchmarkResult` decoding replays calibration and the seeded multiplier
schedule, checks operation counts, and recomputes descriptive statistics, OLS
and bootstrap analysis. Document construction/decoding additionally checks
occurrence identities, timeline coverage, rounds and derived comparisons.
Floating estimates allow a small tolerance for target/toolchain rounding, as
specified by `BenchmarkResult.validate()`. The outlier fence rule is
described under [within-worker diagnostics](#within-worker-timing-diagnostics).
Decoding therefore costs analysis work, including bootstrap resampling.
Standalone statistic fragments provide structural Codable decoding;
the result/document boundaries own consistency checks. Inputs are evidence
files, not a resource-limited parser for hostile payloads.

Writing encodes a complete temporary sibling, then atomically creates the final
name with a hard link by default. With `write(to:overwrite: true)`, it instead
renames the complete sibling over an existing regular file (or creates a new
file). Symlinks, directories and other file types are rejected. A concurrent
entry change after validation may be replaced; rename replaces the entry itself
and never follows its symlink target. Parent directory symlinks resolve normally.
Failure removes the temporary file and leaves existing content intact. New-only
publication requires hard links; replacement requires same-filesystem rename.
This is atomic publication, not a power-loss durability guarantee.

`BenchmarkDocument.preflightWrite(to:overwrite:)` tests destination policy and
creates/removes a probe in the parent directory using the selected publication
operation. Both collector CLIs perform this check before setup. The check does
not reserve the destination: space, permissions and directory contents may
change during collection.
Preflight and publication failures carry the requested URL in
`BenchmarkPublicationError`.

Both collector CLIs accept `--force` with `--output` for replacement; their
command results retain this policy for `publish()`. Existing files stay intact
during preflight, collection and encoding. Timing publication at the requested
destination requires a complete run. Incomplete memory evidence refuses the
replacement policy and uses the CLI recovery path instead. Callers can save
incomplete evidence separately with the default new-only policy. Plot and
report exports keep their own new-only publication behavior.

Programmatic `BenchmarkCommand.run` separates collection from publication: it
returns the document and requested output URL without writing them. The caller
can call `BenchmarkCommandResult.publish()` and retain the result if writing
fails. The executable streams completed results before publication. On
publication failure it attempts a uniquely named recovery JSON file in the
system temporary directory and prints the recovery path to stderr. If that
fails too, it prints the complete JSON between BEGIN/END markers on stderr.
Publication failure exits nonzero even when recovery succeeds. Recovery files
persist for the user to move; they remain subject to the system's
temporary-file cleanup policy. In-process execution and teardown failures
abort timing collection. After a worker failure, the CLI can save completed
units in a [timing recovery envelope](#document-boundary).

## Maintaining the format

The checked-in documents in `Tests/CriterionPackageTests/Fixtures/` pin
available, unavailable and partially completed bootstrap evidence. Tests decode
and validate those documents, then compare re-encoded JSON structurally, so
whitespace and object-key ordering do not matter. A changed field name or tag
requires a conscious schema decision rather than an unnoticed writer/reader
refactor.

The builder in `PersistedFormatTests.swift` supplies synthetic durations, fixed
UUIDs and fixed provenance; it never times real operations. Ordinary tests
never regenerate the fixtures. See
[Development](DEVELOPMENT.md#result-format-fixtures) for the regeneration
procedure.
