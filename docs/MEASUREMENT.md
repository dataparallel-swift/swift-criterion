# Synchronous measurement internals

This explanation is for contributors changing collection or analysis. Public
API comments own exact contracts, and the [getting-started guide](../Sources/Criterion/Criterion.docc/GettingStarted.md)
shows caller usage. [EXTRACTION.md](EXTRACTION.md) records source provenance.

## Execution boundaries

`Benchmark` stores a deferred preparation factory. After selection, that factory
constructs one input and two typed callbacks: untimed repetition for warmup/smoke,
and timed repetition for calibration/sampling. Only the callbacks are erased;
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
and registered definitions. The production codegen probes show a remaining indirect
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

## Calibration and schedule

Warmup executes a configured number of whole operations without clock reads.
Calibration starts at one operation and compares elapsed time with the target
divided by the largest multiplier (rounded down, with a one-nanosecond minimum).
It grows by a factor from two through sixteen, stopping at the first reached
target or a configured limit. Every selected base count has actually been timed;
the trace and termination reason remain in the result. Limits prevent runaway
calibration but do not guarantee any wall-time bound on a user's operation.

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

`BatchObservation` and configuration have validated Codable representations for
low-level interchange. `BenchmarkResult` is currently an in-memory execution
record, not a versioned result document. Async records, provenance envelopes,
comparison eligibility and persistence are subsequent work; equal array positions
or seeds do not establish paired observations.
