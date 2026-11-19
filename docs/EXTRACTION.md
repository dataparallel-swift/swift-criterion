# Measurement core provenance

This contributor record describes how an earlier prototype developed into
Criterion. The prototype established calibrated batch timing, descriptive
statistics, OLS with an intercept and pairs-bootstrap slope intervals.
Criterion builds on those ideas with a reusable operation API, explicit
sampling budgets and lifecycle evidence.

The C controls implement input opacity and output observation. Their invariants
are documented beside the code. See [the optimizer experiments](OPTIMIZER.md)
for the evidence behind the design.

The SplitMix64 recurrence follows
[Sebastiano Vigna's 2015 public-domain implementation](https://prng.di.unimi.it/splitmix64.c).
Its source dedicates rights to the public domain and also grants permission
to use, copy, modify and distribute. The Swift port uses wrapping arithmetic
and rejection sampling for bounded draws. It replaces the baseline LCG/modulo
sequence; identical seeds do not reproduce the old engine's schedules or draws.

## Intentional behavior changes

- Users supply one operation and return its output. The harness performs
  repetition, input opacity and output observation/release. A concrete-operation
  overload supports specialization; no public batch override is introduced.
- Setup is deferred and reused for one selected case. Explicit warmup is outside
  timing and statistical samples; calibration retains its own ordered evidence.
- Calibration bounds both batch count and iterations. It records an unmet target
  at a limit and uses the last actually measured count. Growth ratios are bounded
  before integer conversion, with checked products for sample counts.
- Configuration and observations validate during construction and decoding.
  Mutable configuration/precondition traps no longer admit invalid fit schedules.
  Zero elapsed time is retained as evidence rather than discarded.
- Regression centers integer coordinates before conversion to Double. Fits retain
  intercept, residual sum of squares and an optional R²; constant elapsed totals
  have undefined R². Nonpositive slopes remain diagnostic fits with unavailable
  timing estimates. Descriptive analysis also works for one observation.
- Bootstrap attempts are bounded and counted. Unidentifiable draws are rejected,
  nonpositive identifiable draws remain eligible, and incomplete intervals are
  explicitly unavailable. No partial interval is published after budget exhaustion.
- Errors and cooperative cancellation abort the suite with benchmark/phase context;
  an incomplete batch produces no sample. Ordinary groups organize sequential
  cases. Newly written suite collection adds explicit shuffled matched rounds
  and validated versioned evidence, without adopting source topology fields.
- Typed operation failures remain generic through repetition. Only failed host
  batches widen to `any Error`; setup and suite reporting retain untyped errors.

Native async execution is newly written. Its calibration state, multiplier/count
policy and analysis finalizer are shared with the extracted sync engine; the
kernel loop and callback awaiting are separate. `AsyncBenchmarkOperation` retains
the associated Failure model with explicit caller-inheriting isolation. Mixed
definitions and result execution kind extend the initial core rather than import
the source engine's application-specific phases or comparison conventions.

The definition API now accepts value-based comparisons and assigns occurrence IDs
instead of using names as identities. These changes and the new throwing sync/async
teardown lifecycle are native to this package. Contract labels are no longer required;
callers own semantic comparison validity. Result documents record the revised evidence.

## Memory backend provenance

The macOS allocation callback in `Sources/CCriterionMemory/CCriterionMemory.c`
comes from `swift-tracy` at `9ec3c14ddcf85d0f0b72474bd0b1fabafbc63abc`,
`Sources/tracy-cbits/tracy-interpose-osx.c`, licensed under Apache-2.0. The backend has no
Tracy runtime dependency.

The adapted implementation is changed substantially: counters and scope changes
are serialized; Linux uses a growable pointer ledger rather than subtracting all
frees from a process-wide balance; heap exit deltas retain their sign; capacity
and arithmetic failures invalidate evidence; an existing Darwin logger is
refused. The macOS callback counts successful allocation notifications without
Tracy calls, a reentrancy key or freed-pointer size queries. Its live-heap metrics
are explicitly unavailable. The caller must end a scope even when work fails;
the Swift runner does so on every exit from collection.

The C fixtures are newly written and validate recorded totals as well as
allocator transparency. swift-tracy's existing transparency tests informed the
coverage checklist but were not copied. Current coverage and proposed integration
are explained in [the memory design](MEMORY.md).

### Swift memory integration

The memory runner reuses Criterion's prepared repetition closures and lifecycle
resolution through package-only interfaces. The C backend is now a memory-only
SPM dependency; timing products and ordinary tests retain no dependency on it.
RSS collection uses Linux image-local /proc/self/status VmHWM and Darwin
getrusage ru_maxrss, with explicit unit conversion.
Parent/worker orchestration, fixed-count memory evidence and command handling are
new implementation, with no additional code copied from sibling projects.

## Plotting preparation

The prototype's Gaussian bandwidth policy and ECDF interpretation informed the
`CriterionReporting` preparation code. No SVG renderer, phase/topology model,
campaign grouping or sibling executable is imported. Criterion delegates drawing
to separately installed vl-convert 1.9.0 / Vega-Lite 6.1; generated specifications
retain the source document's occurrence identity and statistical availability.
Constant distributions now have an explicitly unavailable KDE rather than an
invented positive scale. Residual/order preparation and external conversion are
new. Installation retains the upstream binary's accompanying license notices;
no renderer or font binary is vendored in this repository.
