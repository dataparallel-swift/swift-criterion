# Measurement internals

This explanation is for contributors changing collection or analysis. Public
API comments own exact contracts, and the [getting-started guide](../Sources/Criterion/Criterion.docc/GettingStarted.md)
shows caller usage. [EXTRACTION.md](EXTRACTION.md) records source provenance.

## Execution boundaries

`Benchmark` stores a sync or native async deferred preparation factory. After
selection, that factory constructs one input and two typed callbacks: untimed
repetition for warmup/smoke, and timed repetition for calibration/sampling. Only
the callbacks are erased;
input and output values keep their concrete types. `MeasurementEngine` dispatches
once per batch and is independent of kernel types and the monotonic clock.
Tests can therefore provide known batch durations without timing assertions.

`OperationLoop` surrounds all requested repetitions with `DispatchTime` reads.
Input opacity, operation completion and each output release occur within that
boundary. Setup, warmup, analysis and batch-record construction are outside it.
Stack materialization and iteration control contribute to the measured boundary;
regression can model constant batch overhead but does not remove per-operation
costs. The initial API deliberately has no user batch override: concrete operations
address the small-kernel specialization need while preserving harness repetition
and observation responsibilities.

Closure and concrete-operation variants are both available for direct measurement
and registered definitions. The synchronous production probes show a remaining indirect
operation call in both closure paths. The concrete scalar paths inline arithmetic
and C controls into repetition; larger array/class operations can remain statically
resolved calls. These are supported-toolchain findings, not an optimizer contract.
See [the production checks](OPTIMIZER.md#production-integration) before changing
callback composition or inlining annotations.

Errors leave the timed callback immediately. Phase context and cancellation checks
are supplied around callback execution, outside the operation loop. Cancellation
is checked after a callback as well as before it, including the last batch, so a
cancelled run cannot return a successful result merely because no next batch exists.
User code doing long synchronous work must cooperate itself if it needs faster
cancellation response.

Operation closures are generic over their thrown type, and `BenchmarkOperation`
has an associated `Failure`. The repetition helper propagates `throws(Failure)`
through its pointer-borrow closure; the operation is never adapted to an untyped
function merely to invoke it repeatedly. Timed/untimed host callbacks widen a
failed loop's error to `any Error`, allowing setup, clock, cancellation and
operation failures to share the suite's contextual reporting boundary. The
concrete kernel and repetition signatures keep typed error transport independently
of this host policy. This preserves a prerequisite for device kernels; it does
not make the CPU timer, pointer barriers or suite runner a GPU implementation.

## Native async boundaries

Async callbacks use `nonisolated(nonsending)` function types and collectors carry
an explicit isolated actor parameter defaulting to `#isolation`. This retains
caller isolation across awaits without forcing Sendable fixtures, outputs or
operation state. The concrete async operation protocol uses the same caller-
inheriting method isolation and associated Failure model. Setup may suspend but
remains outside timing. Direct async entry points keep setup/operation nonescaping.

`AsyncOperationLoop` owns native awaited repetition, independently of the sync
loop. It loads an owned opaque input during a synchronous pointer borrow, then
awaits the operation and observes/releases its output on return. No unsafe pointer
borrow crosses suspension. Clock reads surround the complete batch, so waiting,
executor changes chosen by user code, coroutine-frame management and ownership
costs contribute to elapsed time. Task-frame allocation is not creation of a Task.
Consumers define completion by awaiting underlying work within their operation;
returning a future/ticket alone measures its production.

The async collector shares `CalibrationState`, count validation, multiplier
scheduling and the statistics/result finalizer with the sync collector. Their
remaining orchestration differs only where callbacks must be awaited. Deterministic
fake durations test equal traces, schedules and analyses across both collectors.
`BenchmarkResult.execution` distinguishes sync work from awaited async work even
when both are run by `runAsync`. Ordinary mixed groups keep declaration order;
they do not create matched rounds or parallel case execution.

Runtime checks exercise main-actor, custom-actor and explicit actor-parameter
execution with non-Sendable values, same-task identity, suspension, destruction,
typed/untyped failures and cancellation. These do not promise freedom from user-
requested executor hops or tasks. The production codegen reference graph follows
async descriptors and witness tables as well as function bodies. Some typed
concrete operations retain witness dispatch, so it establishes preservation and
ownership rather than general direct-call or sync/async cost equivalence.

## Calibration and schedule

Warmup executes a configured number of whole operations without clock reads.
Calibration starts at one operation and compares elapsed time with the target
divided by the largest multiplier (rounded down, with a one-nanosecond minimum).
It grows by an integer factor from two through sixteen, stopping at the first
measured base batch that reaches this threshold or at a configured limit. The
configured target is therefore a calibration stopping threshold scaled to the
largest multiplier, rather than an expected duration or a time limit. Growth can
overshoot it, and limits can stop calibration below it. Subsequent sample
durations can differ as operation cost changes. Every selected base count has
actually been timed; the trace and termination reason remain in the result.
Limits prevent runaway calibration but do not guarantee any wall-time bound on
a user's operation.

Sampling shuffles one copy of the multiplier set per block, then truncates only
the final block. Every complete block is balanced; configuration ensures the first
block contains all levels. Counts are capped before multiplication can overflow.
The stored multiplier array and raw sample array preserve actual execution order.
Ordinary groups finish each case sequentially; they do not imply matched rounds.

Schedule and bootstrap generators have separate persisted seeds. SplitMix64 mixes
all state bits before rejection sampling into bounded indices. This avoids the
source LCG's short low-bit cycles for power-of-two sample sizes, which can make
bootstrap draws repeat the same index patterns despite apparently varying state.

## Analysis and unavailable estimates

Descriptive statistics weight each batch-average ns/op equally. Regression instead
fits total elapsed nanoseconds against complete-operation count, with an intercept.
Centering raw integer coordinates before floating-point conversion preserves small
differences between large timestamps. The residual sum of squares and R² diagnose
the fit; they do not establish equivalent kernels or an undisturbed environment.

A positive slope is a timing estimate. An unidentifiable or nonpositive slope
does not prevent retaining raw evidence and descriptive statistics. The unavailable
case explains why no timing estimate is offered; a nonpositive fit is retained
for diagnosis. Missing R² for constant totals is distinct from perfect fit.

The interval resamples complete `(iterations, elapsed)` observations with replacement.
It reports interpolated 2.5% and 97.5% quantiles of the fitted slopes. Resamples with
one identifiable iteration level have no slope and consume an attempt without
contributing an estimate. This is a percentile pairs bootstrap conditional on
identifiability. Negative resampled slopes are retained, so a positive point
estimate can have an interval crossing zero. If the attempt budget runs out, the
diagnostics report how many draws succeeded and the interval stays unavailable.

`BenchmarkResult` decoding validates calibration, configuration, scheduling and
derived analysis against the raw observations. The [result model](RESULTS.md)
explains the versioned provenance envelope and comparison eligibility. Equal array
positions or seeds do not establish paired observations.
