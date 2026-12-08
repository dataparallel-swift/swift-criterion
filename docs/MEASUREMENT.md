# Measurement internals

This explanation is for contributors changing collection or analysis. Public
API comments own exact contracts, and the [getting-started
guide](../Sources/Criterion/Criterion.docc/GettingStarted.md) shows caller
usage. [EXTRACTION.md](EXTRACTION.md) records source provenance.

## Execution boundaries

`Benchmark` stores a sync or native async deferred preparation factory. After
selection, that factory constructs one input and two typed callbacks: untimed
repetition for warmup/smoke, and timed repetition for calibration/sampling. The
runner stores callbacks with a common function signature so heterogeneous
operations can share scheduling code. The input and output values themselves
keep their concrete types inside each callback. `MeasurementEngine` dispatches
once per batch and is independent of kernel types and the monotonic clock.
Tests can therefore provide known batch durations without timing assertions.

`OperationLoop` surrounds all requested repetitions with `DispatchTime` reads.
Input opacity, operation completion and each output release occur within that
boundary. Setup, warmup, analysis and batch-record construction are outside it.
Stack materialization and iteration control contribute to the measured
boundary; regression can model constant batch overhead but does not remove
per-operation costs. The initial API deliberately has no user batch override:
concrete operations address the small-kernel specialization need while
preserving harness repetition and observation responsibilities.

Closure and concrete-operation variants are both available for direct
measurement and registered definitions. The synchronous production probes show
a remaining indirect operation call in both closure paths. The concrete scalar
paths inline arithmetic and C controls into repetition; larger array/class
operations can remain statically resolved calls. These are supported-toolchain
findings, not an optimizer contract. See [the production
checks](OPTIMIZER.md#production-integration) before changing callback
composition or inlining annotations.

Errors leave the timed callback immediately. Phase context and cancellation
checks are supplied around callback execution, outside the operation loop.
Cancellation is checked after a callback as well as before it, including the
last batch, so a cancelled run cannot return a successful result merely because
no next batch exists. User code doing long synchronous work must cooperate
itself if it needs faster cancellation response.

Operation closures are generic over their thrown type, and `BenchmarkOperation`
has an associated `Failure`. The repetition helper propagates `throws(Failure)`
through its pointer-borrow closure; the operation is never adapted to an
untyped function merely to invoke it repeatedly. After an error leaves that
typed loop, the batch callback reports it as `any Error`. This boundary lets
setup, clock, cancellation and operation failures share the suite's contextual
reporting without changing the kernel signature. The concrete kernel and
repetition signatures keep typed error transport independently of this host
policy. This preserves a prerequisite for device kernels; it does not make the
CPU timer, pointer barriers or suite runner a GPU implementation.

## Native async boundaries

Async callbacks use `nonisolated(nonsending)` function types and collectors
carry an explicit isolated actor parameter defaulting to `#isolation`. This
retains caller isolation across awaits without forcing Sendable fixtures,
outputs or operation state. The concrete async operation protocol uses the same
caller- inheriting method isolation and associated Failure model. Setup may
suspend but remains outside timing. Direct async entry points keep
setup/operation nonescaping.

`AsyncOperationLoop` owns native awaited repetition, independently of the sync
loop. It loads an owned opaque input during a synchronous pointer borrow, then
awaits the operation and observes/releases its output on return. No unsafe
pointer borrow crosses suspension. Clock reads surround the complete batch, so
waiting, executor changes chosen by user code, coroutine-frame management and
ownership costs contribute to elapsed time. Task-frame allocation is not
creation of a Task. Consumers define completion by awaiting underlying work
within their operation; returning a future/ticket alone measures its
production.

Both collectors use `CalibrationState` for growth and termination and
`MeasurementCollection` for the sampling plan, count validation, sample storage
and statistics/result finalization. Warmup and calibration phase wrappers are
reused for individual cases and comparison members. Deterministic fake
durations test equal traces, schedules and analyses across both collectors.
`BenchmarkResult.execution` distinguishes sync work from awaited async work
even when both are run by `runAsync`. Ordinary mixed groups keep declaration
order; they do not create matched rounds or parallel case execution.

## Suite orchestration

Synchronous suite entry points remain available to callers without an async
context. Swift has no `reasync` abstraction for executing one body with either
synchronous or awaited callbacks. The two drivers therefore retain explicit
selection traversal, setup/batch invocation and outcome capture. The async
driver also dispatches mixed members to their native execution mode;
synchronous members retain synchronous timed callbacks. No blocking bridge or
task is introduced.

The policy behind those calls is shared. `ComparisonCollection` creates member
orders and batch requests, records actual rounds and execution references, and
assembles results. `PreparedFixtures` registers successful setups before any
post-setup cancellation check. Its cleanup cursor owns reverse traversal,
retains all fixtures until cleanup finishes, and records contextual teardown
failures. Both drivers only invoke each yielded teardown (awaiting when
necessary), report its error to the cursor, and resolve the outcome through
`BenchmarkLifecycle`. Cleanup never checks cancellation before invoking
teardown. Single-case execution and smoke reuse the same lifecycle resolver;
suite evidence appending has one implementation for independent cases.

This deliberately leaves small sync/async control-flow shells rather than an
interpreter for lifecycle actions or an asynchronous wrapper around synchronous
execution. Changes to which calls occur still need review in both shells;
parameterized comparison tests cover successful collection, failure in each
execution phase, reverse cleanup after partial setup, multiple teardown
failures, stopping before the next comparison, and cancellation through the
final teardown for synchronous, synchronous-via-async, native async and mixed
suites. Production code-generation checks guard the unchanged operation loops
and specialization.

Runtime checks exercise main-actor, custom-actor and explicit actor-parameter
execution with non-Sendable values, same-task identity, suspension,
destruction, typed/untyped failures and cancellation. These do not promise
freedom from user- requested executor hops or tasks. The production codegen
reference graph follows async descriptors and witness tables as well as
function bodies. Some typed concrete operations retain witness dispatch, so it
establishes preservation and ownership rather than general direct-call or
sync/async cost equivalence.

## Standalone timing workers

The timing command plans independent occurrences and whole comparisons as
collection units. Each worker re-enters the executable, reconstructs its
definitions and checks their ordered manifest against the parent's before setup.
The request identifies the unit and, when needed, a member by position, since
names can repeat. The usual suite runner collects on the worker's caller
isolation. A fully supported comparison runs calibration and matched rounds in
one worker. If any member is unsupported, the parent collects each supported
member in its own worker and assembles the comparison with no rounds.

Launch, transport and validation sit outside the timing boundary, but not
outside the heap history a case starts from: a worker decodes its request where
an in-process run parses arguments. Workers run sequentially and return
evidence through private files. The parent launches its own executable's
resolved path and snapshots its device, inode, size and modification time at
the start of collection. It checks those fields immediately before launch and
after exit. This detects ordinary executable replacement and aborts publication.
The checks sample a path at those points, so a transient replacement between
checks can escape detection. The parent records unsupported members itself,
validates each complete unit before displaying it, and assembles the final
batch timeline in launch order. Execution or worker failure aborts collection.
See the
[timing command guide](../Sources/CriterionCLI/CriterionCLI.docc/TimingCommand.md)
for filtering, `--in-process` and publication behavior.

With `--worker-repetitions N`, the parent repeats the full selection in N
sequential passes. It uses a separate SplitMix64 stream seeded from the
multiplier-schedule seed to shuffle the units within each pass. The unit
reconstructs its suite and calibrates anew on every launch. The existing
matched-round and multiplier schedules still apply within each worker. The
parent keeps declaration order for results and actual launch order for the
batch timeline.

Worker repetition measures sensitivity to process state under the conditions
of one collection. It can expose a worker that is slow throughout even if
its own batch-level interval is narrow. A shift that affects every worker,
such as changed code layout or a different production execution context, may
remain stable across passes. Interleaving units across passes distributes
each case across the run but workers can still share time-varying conditions.
See [worker evidence and estimators](RESULTS.md#repeated-timing-workers).

The collector observes the OS thread role and the process's OS thread count
once per measured occurrence before its first statistical batch. Both reads sit
outside the clock interval, and the count is read without heap allocation,
since glibc's allocator behaves differently once a process has other threads.
An async operation can move between OS threads while maintaining actor
isolation.

## Interpreting worker conditions

For parallel workloads, check the timing environment alongside the declared
task count. On Linux, affinity determines where the sampling thread can run.
Its mask can differ from other threads' masks. The effective cpuset describes
the CPUs granted to the cgroup. A CPU quota is a shared time budget across
eligible CPUs. For example, a 250 ms budget per 100 ms period allows an
average of 2.5 CPUs' worth of time even if eight CPUs are eligible. An
ancestor may further constrain that budget.

An increase in throttling counters means the cgroup reported throttling
during the observation window. Other members can contribute to it. If the
quota or cpuset differs across runs, repeat with the same constraints to
compare code under the same scheduling conditions. On macOS, compare under
the same power mode and check for thermal pressure. Snapshots can miss
changes between reads, and the reads themselves add work around collection.

## Calibration and schedule

Warmup executes a configured number of whole operations without clock reads.
Calibration starts at one operation and compares elapsed time with the target
divided by the largest multiplier (rounded down, with a one-nanosecond
minimum). It grows by an integer factor from two through sixteen, stopping at
the first measured base batch that reaches this threshold or at a configured
limit. The configured target is therefore a calibration stopping threshold
scaled to the largest multiplier, rather than an expected duration or a time
limit. Growth can overshoot it, and limits can stop calibration below it.
Subsequent sample durations can differ as operation cost changes. Every
selected base count has actually been timed; the trace and termination reason
remain in the result. Limits prevent runaway calibration but do not guarantee
any wall-time bound on a user's operation.

Sampling shuffles one copy of the multiplier set per block, then truncates only
the final block. Every complete block is balanced; configuration ensures the
first block contains all levels. Counts are capped before multiplication can
overflow. The stored multiplier array and raw sample array preserve actual
execution order. Ordinary groups finish each case sequentially; they do not
imply matched rounds.

Schedule and bootstrap generators have separate persisted seeds. SplitMix64
mixes all state bits before rejection sampling into bounded indices. This
avoids the source LCG's short low-bit cycles for power-of-two sample sizes,
which can make bootstrap draws repeat the same index patterns despite
apparently varying state.

## Analysis and unavailable estimates

Descriptive statistics weight each batch-average ns/op equally. Regression
instead fits total elapsed nanoseconds against complete-operation count, with
an intercept. Centering raw integer coordinates before floating-point
conversion preserves small differences between large timestamps. The residual
sum of squares and R² diagnose the fit; they do not establish equivalent
kernels or an undisturbed environment.

A positive slope is a timing estimate. An unidentifiable or nonpositive slope
does not prevent retaining raw evidence and descriptive statistics. The
unavailable case explains why no timing estimate is offered; a nonpositive fit
is retained for diagnosis. Missing R² for constant totals is distinct from
perfect fit.

The interval resamples complete `(iterations, elapsed)` observations with
replacement. It reports interpolated 2.5% and 97.5% quantiles of the fitted
slopes. Resamples with one identifiable iteration level have no slope and
consume an attempt without contributing an estimate. This is a percentile pairs
bootstrap conditional on identifiability. Negative resampled slopes are
retained, so a positive point estimate can have an interval crossing zero. If
the attempt budget runs out, the diagnostics report how many draws succeeded
and the interval stays unavailable.

`BenchmarkResult` decoding validates calibration, configuration, scheduling and
derived analysis against the raw observations. The [result model](RESULTS.md)
explains the versioned provenance envelope and comparison eligibility. Equal
array positions or seeds do not establish paired observations.


## Within-worker diagnostics

Fit residuals use centered integer coordinates, like the regression. Dividing
each residual by its operation count and the positive fitted slope puts the
deviation on a relative per-operation scale. A change in fixed overhead can
still move those residuals, particularly for smaller batches. The early-to-late
measure describes a shift in batch times over sample order. It does not isolate
operation-cost drift or convert sample order to elapsed time.

The first and last halves use equal numbers of complete multiplier blocks,
with at least two blocks on each side. The early and late medians omit any
incomplete final block and unmatched middle block. All batches still inform
the fit and the per-multiplier centering for matched ratios. The balanced
split limits the effect of isolated stalls on the medians. A burst confined to the middle can escape both the median shift
and the influence warning. Use the sample-order plot to inspect those cases.

The single-batch sensitivity uses the OLS deletion identity. For centered
count `x`, elapsed residual `e`, count sum of squares `Sxx` and leverage `h`,
omitting the batch changes the slope by `-e * x / (Sxx * (1 - h))`. The
diagnostic reports the maximum absolute relative change. When a batch
accounts for more than half of `Sxx`, its deletion uses the remaining
batches' count variance and a direct refit to avoid cancellation. The
diagnostic is unavailable if any deletion leaves a leverage complement
of `1e-12` or less, including when all remaining batches have the same
count. A disturbance spread across batches can move the estimate more
than any individual omission suggests.

Matched comparisons apply the same balanced split to log ratios after
subtracting the median at each multiplier. A change that affects both members
proportionally in every round cancels. Differing execution conditions within
a round can still affect that ratio. Member timing warnings and ratio drift
describe separate observations. None of these diagnostics changes the OLS
estimate, ratio estimate, bootstrap interval or collection schedule.
