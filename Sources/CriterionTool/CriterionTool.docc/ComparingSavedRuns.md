# Compare saved runs

Use saved timing and memory results to compare revisions or compiler versions.

## Collect a baseline and candidate

Build the benchmark executable in release mode on each revision. Run the same
workload on the same machine and save the outputs separately. This example
collects timing.

```sh
./baseline-benchmarks --only-timing --worker-repetitions 10 --output baseline.json
./candidate-benchmarks --only-timing --worker-repetitions 10 --output candidate.json
```

Keep the comparison key stable across revisions for each benchmark that declares
one. Otherwise, keep the qualified name stable. Each key or unkeyed name must
identify one placement per run. Worker repetitions belong to that placement.
Adding a key to an existing definition requires a
new keyed baseline to compare it. If the suite runs a keyed definition both
independently and in a comparison group, give each declaration a distinct key
to compare those occurrences across runs.

## Read the comparison

From the Swift Criterion checkout, run:

```sh
swift run -c release criterion compare baseline.json candidate.json
swift run -c release criterion report --compare baseline.json candidate.json \
  --output comparison.html
```

The terminal command needs only the two files. Run `criterion compare --help`
to see its usage. Put `--` before the two paths if either starts with a dash.
The HTML report includes download links to both files. When a ratio chart is
possible, it uses the renderer configured as described in <doc:ComposingReports>.
If the renderer discovered on `PATH` is missing or incompatible, the command
saves the tables and warns on stderr and in the report. Download both inputs
from the report to regenerate it with charts. An unusable explicit `--renderer`
path is an error. Timing comparison requires two complete collections. To
inspect recovered timing evidence, use `criterion report` without `--compare`.

A speedup of `1.25×` means the baseline took 1.25 times as long per operation
as the candidate. For each repeated run, the point estimate uses the median
worker slope. When both sides have at least ten workers with valid estimates,
the approximate 95% interval resamples workers independently on each side.
Two single-pass runs use the batch-level interval conditional on those two
observations. With too few workers on either side of a repeated comparison,
the table shows the point estimate and explains why the interval is unavailable.

The worker interval is conditional on the machine conditions and binary
layouts of the two collections. An interval excluding `1×` can occur with
unchanged code. For a small difference, repeat both collections to see
whether it persists and judge its size against what matters for the workload.

Operating system, hardware, build and compiler differences appear as warnings.
Conditions and warnings shared across each run's workers appear once in the
run-level notices. Matched timing rows show worker-specific differences and
warnings. Separate within-worker notices show the number of affected and
assessable timing estimates for the baseline and candidate. A warning calls
for inspection of that side's raw batches. It does not change the unpaired
ratio or its interval.
A compiler upgrade can be the difference you intend to measure. For a
comparison across revisions with a fixed compiler, check that the toolchain
and build provenance agree.

Rows show cases that were added, removed, unsupported or ambiguous. If declared
workload counts or settings differ, the comparison shows the differing fields
and the measurements from both runs. Speedups and memory deltas require equal
workload declarations or two cases without a declaration. When only one run has
a declaration, collect the other using the same metadata to establish compatibility.
Check that your declarations describe what each benchmark actually measures.

If you can collect both implementations in one suite, the
[matched-round guide](../../Criterion/Criterion.docc/ComparingBenchmarks.md)
describes how to interleave their measurements.

Use <doc:GatingRegressions> to evaluate explicit budgets in CI.

## Compare memory evidence

Pass the saved memory JSON files to the same commands in baseline-first order.

```sh
criterion compare baseline-memory.json candidate-memory.json
criterion report --compare baseline-memory.json candidate-memory.json -o memory-comparison.html
```

Each row reports exact observed counts or bytes and the change from baseline to
candidate. Each side pairs an allocation worker with a separate RSS worker.
Peak RSS includes startup, setup and warmup of the RSS worker. Changes require
matching operation counts, warmup and execution mode. Allocation and heap
changes require matching allocator backends. RSS changes require matching RSS
sources. The comparison also shows peak RSS increases where recorded. It
calculates an increase delta when both workers recorded the same window method
and measured compatible workloads. Heap metrics appear where the collector
recorded them. A limitation shared by a run's measured cases appears once
above the results. Case-specific limitations appear with their benchmarks.
Completed cases from an incomplete run appear alongside failed and unattempted
cases.

## Compare bundles

Assemble a bundle for each revision as shown in <doc:ComposingReports>, then run:

```sh
criterion compare baseline.json candidate.json
criterion report --compare baseline.json candidate.json -o comparison.html
```

The comparison presents timing and memory separately with their own provenance
warnings. You can also compare a bundle against a standalone file. The tools
compare the shared measurement kind and tell you which side lacks the other
kind. Two inputs with no shared kind produce an error.
