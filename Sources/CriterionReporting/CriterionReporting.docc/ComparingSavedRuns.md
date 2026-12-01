# Compare saved runs

Use saved timing and memory results to compare revisions or compiler versions.

## Collect a baseline and candidate

Build the benchmark executable in release mode on each revision. Run the same
workload on the same machine and save the outputs separately. This example
collects timing.

```sh
./baseline-benchmarks --only-timing --output baseline.json
./candidate-benchmarks --only-timing --output candidate.json
```

Keep qualified benchmark names stable across revisions. A name that appears
once in each run is eligible for comparison. Check that both definitions
measure the same operation with equivalent inputs.

## Read the comparison

From the Swift Criterion checkout, run:

```sh
swift run -c release criterion-compare baseline.json candidate.json
swift run -c release criterion-report --compare baseline.json candidate.json \
  --output comparison.html
```

The terminal command needs only the two files. Run `criterion-compare --help`
to see its usage. Put `--` before the two paths if either starts with a dash.
The HTML report includes download links to both and renders a ratio chart if
the pinned `vl-convert` is available on `PATH` or supplied with `--renderer`.

A speedup of `1.25×` means the baseline took 1.25 times as long per operation
as the candidate. The interval reflects batch uncertainty in these two runs.
Operating system, hardware, build and compiler differences appear as warnings.
A compiler upgrade can be the difference you intend to measure. For a
comparison across revisions with a fixed compiler, check that the toolchain
and build provenance agree. If run-to-run conditions could explain a result,
repeat the comparison with fresh runs.

Rows also show which names were added, removed, unsupported or ambiguous.
If you can collect both implementations in one suite, the
[matched-round guide](../../Criterion/Criterion.docc/ComparingBenchmarks.md)
describes how to interleave their measurements. See
``BenchmarkRunComparison`` for the Swift API.

## Compare memory evidence

Pass the saved memory JSON files to the same commands in baseline-first order.

```sh
criterion-compare baseline-memory.json candidate-memory.json
criterion-report --compare baseline-memory.json candidate-memory.json -o memory-comparison.html
```

Each row reports exact observed counts or bytes and the change from baseline to
candidate. Each side pairs an allocation worker with a separate RSS worker.
Peak RSS includes startup, setup and warmup of the RSS worker. Changes require
matching operation counts, warmup and execution mode. Allocation and heap
changes require matching allocator backends. RSS changes require matching RSS
sources. Heap metrics
appear where the collector recorded them. Completed cases from an incomplete
run are available alongside the failed and unattempted cases.

## Compare bundles

Assemble a bundle for each revision as shown in <doc:ComposingReports>, then run:

```sh
criterion-compare baseline.json candidate.json
criterion-report --compare baseline.json candidate.json -o comparison.html
```

The comparison presents timing and memory separately with their own provenance
warnings. You can also compare a bundle against a standalone file. The tools
compare the shared measurement kind and tell you which side lacks the other
kind. Two inputs with no shared kind produce an error.
