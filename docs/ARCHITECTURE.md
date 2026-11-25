# Architecture

This document explains the design for contributors. Criterion implements
sync/async operation definitions, library runners, calibrated batch timing,
statistical analysis, versioned result documents and explicit comparison
analysis. An independent consumer builds and runs the API. BenchmarkSuite
collects shuffled matched rounds, and CriterionTimingCLI supplies a standalone
executable interface. Public API comments own exact implemented contracts; the
[measurement explanation](MEASUREMENT.md) covers collection and analysis
internals. The [result model](RESULTS.md) explains persistence, provenance and
comparison validation.

## Scope and composition

The first release provides calibrated timing, statistical analysis, structured
results and a small runner, plus separate-process memory instrumentation.
The allocator backend and runner integration are described in
[Memory measurement](MEMORY.md). Single-run KDE/ECDF, fit, residual and sample-order plots are exported through
CriterionReporting and an external renderer. Offline HTML reports compose timing
and memory evidence with interactive plots. Dedicated mutable-input/reset policies, built-in answer
validators, additional collection modes and native-suite import are deferred
until a consumer needs them.

The package starts at Swift 6.2, with Linux as its authoritative development
environment and native macOS 14 or newer support. See [development and
validation](DEVELOPMENT.md).

The following layers separate workload definitions from execution and process policy:

- `Criterion` contains benchmark definitions and groups, library execution,
  calibration and scheduling, statistics, and timing/memory evidence types.
- `CriterionTimingCLI` provides the executable interface: argument parsing, selection,
  rendering/persistence and exit status. Library calls take explicit configuration
  and return structured results without reading process arguments or requiring
  files or process exit.
- `CriterionMemory` provides fixed-count current-process memory collection.
  `CriterionMemoryCLI` runs sequential fresh workers
  and publishes individual records, including an explicit completed prefix after
  failure. Only these targets depend on `CCriterionMemory`.
- `CriterionReporting` prepares self-contained Vega-Lite diagnostics from validated
  timing documents and optionally invokes pinned vl-convert. The `criterion-plot`
  executable owns plot selection, file publication and manifest state.
  `criterion-report` composes independent timing/memory sources into grouped HTML.
  Reporting depends on
  Criterion, without allocator instrumentation or a renderer linked into collectors.
  See [plotting setup and design](PLOTTING.md).
- `CriterionCommandSupport` shares command provenance and adapts ArgumentParser
  diagnostics for the embedded timing and memory commands. Package-only Criterion
  interfaces reuse prepared operation loops, fixture cleanup, file publication,
  and the duration and ratio precision shared by the command line and HTML report.
- A consumer owns its kernels and fixtures in a shared benchmark-definition
  target. Thin timing and memory executable targets invoke the relevant
  runner. Only the memory executable links allocator instrumentation. SPM builds
  these ordinary targets; a benchmark plugin is not the execution interface.

The internal CCriterionSupport target supplies inline Clang/C optimizer
controls. SwiftPM resolves Swift Argument Parser at package level. Its product
is a dependency of the command-line targets and their shared support target.

## Operation and fixture model

A normal declaration describes one synchronous or asynchronous operation and
its returned output. A deferred setup closure constructs the immutable input
once for the selected benchmark, before warmup and calibration. Listing or
filtering benchmarks does not construct fixtures. Input stays alive for the
selected benchmark's execution; consumers own the semantics of any referenced
objects. An immutable binding alone does not make an arbitrary object graph
deeply immutable.

The user defines the unit of work. An operation can perform one update or a
fixed sequence of 1,000 updates; these can be separate named cases. The harness
does not inspect that internal count or divide by it in reports. It chooses how
many complete operations to repeat for measurement. Explicit copying or
mutation inside an operation is part of its measured work; dedicated reset and
fresh-state policies are outside the initial API.

Synchronous execution retains its own path. Native async execution awaits each
operation's return without a blocking bridge or harness-created Task per
operation. The `Benchmark` descriptor selects either a sync or async
preparation factory; `runAsync` executes mixed definitions sequentially while
sync entry points reject selected async cases before preparation. Result
execution kind records the declared operation boundary. Async callbacks inherit
caller isolation, with no imposed Sendable requirement on fixtures/outputs and
nonescaping direct-call entry points. See the [async usage
guide](../Sources/Criterion/Criterion.docc/AsyncBenchmarks.md) and API
reference for exact contracts.

The inner async repetition/timer helpers use `nonisolated(nonsending)` directly.
They inherit the runtime caller executor instead of reconstructing it with a
`#isolation` default inside a stored callback, which Swift 6.2 can evaluate as
nil. Async runner filters and direct-call teardown use nil defaults instead of
closure defaults to avoid Swift 6.2 isolation-checker failures. Missing filters
are resolved before selection; missing teardown performs no work. Neither
workaround requires `Sendable` benchmark values or callbacks.

Each output is observed and released within its timed repetition rather than
collected into an output array. Output destruction therefore belongs to the
timed boundary. Production compiler probes and runtime lifecycle checks cover
representative scalar, collection, ownership-sensitive and suspending
workloads; consumer-specific work still requires validation.

## Measurement and comparisons

An observation stores a batch's operation count and total monotonic elapsed
time. Varying the count lets regression distinguish constant batch overhead
from cost that grows with the number of operations. Untimed warmup precedes
bounded calibration; sampling then uses balanced, deterministically shuffled
repetition levels so operation count is not tied to one position in the run.
Recording the effective settings, seeds and actual order makes that collection
plan inspectable.

The initial absolute estimator is an OLS slope with intercept, with a
nonparametric pairs-bootstrap interval over complete batch observations.
Descriptive batch-average statistics and fit diagnostics complement the slope.
Batch-average ns/op is throughput evidence, not an individual-invocation
latency distribution. Neither a high R² nor a narrow interval establishes
preserved work, equivalent kernels or an undisturbed environment.

Groups organize names, while comparisons change how measurements are scheduled.
A `BenchmarkComparison` holds its baseline and contenders directly; including
it in a `BenchmarkSuite` requests matched rounds with shuffled member order.
This collects nearby measurements for a within-round ratio. Partial selections
in library runners run independently. The timing command selects whole
comparisons and collects each as one unit. Comparison member-order seeds are
separate from the multiplier and
bootstrap seeds. All comparison fixtures coexist through their rounds;
independent fixtures are released after each case. Paired estimates use median
within-round ratios and the interval for that estimator, not a ratio of
independently fitted slopes. Occurrence IDs and complete recorded rounds
establish mechanical pairing; callers own whether comparing the declared
operations is meaningful. Names may repeat and never identify results. Each
placement gets independent setup and cleanup. The [timing command's
orchestration](MEASUREMENT.md#standalone-timing-workers) provides fresh workers.

Timing collects calibrated batches; memory uses explicit fixed operation counts. A future individual-operation
collector would have a distinct observation/statistical contract; repeated
observations with count one cannot identify an OLS slope. Do not synthesize
future collection/import APIs before a concrete integration requires them.

## Optimizer preservation

Users return outputs without artificial global effects. The harness owns input
opacity and output observation. Candidate mechanisms must be checked for dead
code elimination, folding/hoisting of repeated pure operations, boxing, pointer
materialization, dispatch and ownership costs. Per-operation observation cost
is not removed by a regression intercept.

The [optimizer experiment report](OPTIMIZER.md) selects a generic opaque input
load plus borrowed output pointer observation using inline Clang helpers. This
preserves representative repeated work without existential output containers;
stack materialization, ownership and per-operation costs remain relevant.
Immutable captures outside the declared input are not made opaque.

Erase registered execution at the batch boundary while keeping input/output
types concrete. The experiments find that an ordinary stored operation closure
still incurs per-operation dispatch. The implemented API provides both closure
definitions and a concrete-operation overload for direct and registered
execution. Production integration checks are recorded in the report. Do not
claim general registered/direct equivalence or infer preservation of
uninspected consumer kernels.

## Failure and persistence

Setup, operation or teardown throws abort the suite immediately. Library
execution throws to its caller with benchmark/phase context; the CLI exits
nonzero. An incomplete batch is never a successful timing observation.
Cooperative cancellation also stops execution. No partial-results or
continue-after-failure API is required initially.

Publish final JSON only after successful execution and refuse overwrite by
default. Records identify schema version, observation kind, units, estimator,
configuration and source/toolchain/environment provenance. Initially readers
accept only the current schema and reject unsupported versions explicitly.

Consumer tests own numerical correctness. The runner's smoke path executes a
small fixed amount of work without requiring regression analysis; consumer
tests can use it for integration checks. It does not turn test-runner timings
into curated performance evidence. Library tests independently check
statistics, scheduling, failure semantics and work preservation.

## Ownership

Criterion owns reusable measurement and statistical analysis. Consumers own
application topology, benchmark definitions and numerical correctness.

Definition/lifecycle usage is explained in the public DocC article [Definitions
and lifecycle](../Sources/Criterion/Criterion.docc/DefinitionsAndLifecycle.md).
The host lifecycle registers successful setup before checking cancellation
again, so the prepared resource remains reachable for cleanup on all post-setup
exits.

## HTML report composition

`CriterionReporting` composes validated timing and memory documents into a single
offline HTML file. Sources retain their exact downloadable bytes and independent
identity; explicit named groups control presentation only. Each document owns its
tables and diagnostics. The existing Vega-Lite specifications supply interactive
charts, with one pinned runtime bundle per report and rendering deferred until a
chart is visible.

The explicit cross-run comparison mode uses the same analysis as
`criterion-compare`. Timing and memory share name matching and provenance
checks. The Criterion statistics module owns timing resampling and slope
fitting. Memory comparison derives integer deltas from compatible worker
observations. HTML embeds the original evidence and can chart timing ratios.
See [result methods](RESULTS.md#comparing-saved-timing-runs).

Memory evidence and configuration types live in Criterion independently of the
collection backend. CriterionMemory provides compatibility aliases and owns
instrumented collection. The report executable therefore cannot pull in the
allocator interposer through its evidence reader. See the
[composition guide](../Sources/CriterionReporting/CriterionReporting.docc/ComposingReports.md)
for public usage and [plotting setup](PLOTTING.md) for renderer validation.
