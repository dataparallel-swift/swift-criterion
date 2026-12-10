# Gate regressions in CI

Use saved comparisons to evaluate an explicit slowdown or allocation budget.

## Collect both sides in one job

Build the baseline and candidate in release mode with the same toolchain.
Collect them sequentially on the same runner using the same workload, timing
settings and CPU constraints. Give a benchmark a stable comparison key if
its name can change.

Stamp the build compiler in the benchmark executable. Read `compilerVersion`
from the build compiler's `-print-target-info` JSON output, using the same
compiler selection as the actual build. Embed that value and pass it to
`BenchmarkCommandMetadata(toolchain: .known(compilerBuild))` when invoking
`BenchmarkCommand.main`. For a custom compiler whose version string is
shared with other builds, include a revision or a build ID.

Both sides must carry a matching explicit compiler build stamp. This also
applies to allocation workers. An automatically reported Swift release or
build number is useful in ordinary comparisons. Without an explicit stamp,
a requested gate is inconclusive.

    ./baseline-benchmarks --only-timing --worker-repetitions 10 --observe-environment -o baseline.json
    ./candidate-benchmarks --only-timing --worker-repetitions 10 --observe-environment -o candidate.json

Start by recording verdicts on the intended runner. Compare unchanged builds
and deliberate changes at a size that matters to the workload. Use those runs
to judge the budget, worker count and rate of inconclusive verdicts across the
whole suite. The interval describes variation across workers in these two
collections. Machines, collection sessions and rebuilt binary layouts can
also change timings.

## Evaluate a timing budget

    status=0
    criterion compare baseline.json candidate.json --max-slowdown-percent 5 --json > verdict.json || status=$?

A 5% budget allows up to 1.05 times the baseline time per operation. The gate
reports candidate time divided by baseline time. The ordinary comparison
table also shows speedup in the reciprocal direction. Timing requires a
between-worker interval with at least ten valid workers on each side.

- **Pass** when the upper bound is at or below the budget.
- **Regression** when the lower bound is above the budget.
- **Inconclusive** when the interval straddles the budget or the required
  evidence is unavailable or incompatible.

Known differences in OS, architecture, processor model, logical processor
count or build configuration make the affected verdicts
inconclusive. Timing also checks process policy, execution mode, sample
count, warmup, calibration target and limits, and batch multipliers. If both
inputs record them, the sampled thread CPU list, cgroup cpuset and quota,
and Low Power Mode must also agree. Missing optional observations and
warnings about throttling, thermal state, unusual workers and batch
disturbances provide context. The timing estimator retains all measured
workers.

## Evaluate allocation budgets

Collect memory with the same measured operation count, warmup, allocator
backend and workload on both sides. The gate applies the provenance checks
above to the allocation workers as well. The flags express allowed increases
per measured operation as nonnegative decimals. For example, half an
additional allocation event per operation allows up to 50 additional events
over 100 operations.

    criterion compare baseline-memory.json candidate-memory.json \
        --max-extra-allocations-per-operation 0.5 \
        --max-extra-bytes-per-operation 64 --json > memory-verdict.json

The gate compares exact allocation event and requested byte totals, including
a zero baseline. Use repeated unchanged memory collections to estimate
variation before choosing allowances. The budget flags apply to these
observed allocation totals. Timing and allocation flags can be combined
when the inputs are timing and memory bundles.

## Handle verdicts and publish evidence

| Exit status | Meaning |
| --- | --- |
| `0` | Every requested metric had eligible cases and all verdict rows passed |
| `1` | Input, evidence or output error |
| `2` | At least one requested row reports a regression |
| `3` | Evidence is inconclusive and no requested row reports a regression |
| `64` | Usage error |

A required baseline case that has disappeared, an ambiguous match, or a
case unsupported on only one side is inconclusive. Cases explicitly
unsupported on both sides or present only on the candidate are skipped.
Each requested metric with no eligible cases produces an inconclusive
verdict row, even when other metrics pass.

A requested measurement kind missing on one side is inconclusive. When
both sides lack that kind, the command returns an evidence error. A
regression takes precedence over inconclusive rows. Use `--json` for the
standalone verdict document and retain both source files with it. Running
`compare` without budget flags uses the informational comparison and its
usual exit behaviour.

For a job that needs confirmation, decide that before collecting. Run both
pairs in opposite order, baseline then candidate and candidate then baseline.
Require agreement on each gated row for a decisive verdict. A disagreement
or an inconclusive pair leaves that row inconclusive. Keep both pairs and
their verdicts.

Use the same budget flags in an HTML comparison. The `compare` subcommand
reports the verdict as an exit status. The `report` subcommand returns the
outcome of writing the page.

    criterion report --compare baseline.json candidate.json \
        --max-slowdown-percent 5 -o comparison.html
