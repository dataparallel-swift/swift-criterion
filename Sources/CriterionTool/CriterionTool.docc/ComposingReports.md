# Compose an HTML report

Turn saved timing and memory evidence into one portable, interactive HTML file.

Timing reports mark benchmarks whose batch times shifted or whose estimate
is sensitive to one batch. Expand **Within-worker diagnostics** on a benchmark
card to see the measurements and interval width. Matched comparisons can flag
a change in the ratio across rounds independently of the member timings.

## Generate a report

Build the `criterion` executable with `swift build -c release --product criterion`.
Charts require a stable `vl-convert` 1.9.x release. Download the tested
[vl-convert 1.9.0](https://github.com/vega/vl-convert/releases/tag/v1.9.0) for your
platform or run `scripts/install-vl-convert.sh` from a Criterion checkout.
The command uses the first `vl-convert` on `PATH`. Pass `--renderer` to select
a particular executable.

```sh
criterion report timing.json memory.json -o report.html \
  --renderer /path/to/vl-convert --title "Array benchmarks"
```

Use `-o` as shorthand for `--output`. The output's parent directory must exist.
Publication creates a new file by default. Pass `-f` (`--force`) to atomically
replace an existing regular file after the report is ready. Use `--help` for
options and examples for each report mode. The last value wins for a repeated
single-value option, such as `--output`. Invalid JSON, unsupported schemas,
inconsistent evidence or rendering failures return nonzero without publishing a
partial report. No benchmarks execute during generation.

Open `report.html` directly in a browser. It includes its data and JavaScript;
viewing requires neither network access nor `vl-convert`. Charts render as they
scroll into view or when their section expands; hover over points or lines for
values. Source JSON and editable Vega-Lite specifications have download links;
source downloads preserve the exact input bytes, and specifications download
unchanged from `criterion plot`'s form. The page follows the system light or dark
appearance. Without JavaScript, tables, provenance and source downloads remain
available.

Repeated timing runs open with one worker summary per benchmark and matched
comparison. Expand the within-process section to inspect a worker's samples,
fit, interval and plots. `criterion plot` exports these diagnostics separately
for every worker pass.

Reports with only memory, process diagnostics or unsupported timing skip the
converter. Rendering uses the same enlarged hover targets and specifications as
<doc:PlottingResults>.

## Save timing and memory in one JSON file

The benchmark executable's default run saves both kinds with
`--output run.json`. To assemble separately collected results, use jq:

```sh
jq -n --slurpfile timing timing.json --slurpfile memory memory.json \
  '{kind: "criterion-bundle", schemaVersion: 1, timing: $timing[0], memory: $memory[0]}' \
  > run.json
criterion report run.json -o report.html --renderer /path/to/vl-convert
```

The bundle contains both result documents in full. Each keeps its own run ID,
provenance and collection settings. The report shows each in a separate
section and offers the original bundle as one download. To extract standalone
files again, use `jq '.timing' run.json` or `jq '.memory' run.json`.

## Organize multiple programs or experiments

Positional input files form one group. To define several groups, create a
schema-1 manifest:

```json
{
  "schemaVersion": 1,
  "groups": [
    {"name": "Arrays", "inputs": ["arrays/timing.json", "arrays/memory.json"]},
    {"name": "Reductions", "inputs": ["reductions/timing.json"]}
  ]
}
```

```sh
criterion report --manifest groups.json --output report.html \
  --renderer /path/to/vl-convert
```

Input paths resolve relative to the manifest and may point to standalone files
or bundles. Group and input order are preserved; repeated labels, documents and
benchmark names remain separate. Each document has its own tables, details and
provenance. Group membership is a presentation choice, not an assertion that
benchmarks correspond or that results are comparable.

Each document starts with its provenance: date, OS, architecture, processor count,
toolchain, build configuration and any stamped source revisions, with unrecorded
values flagged. A timing document then shows an overview chart and a summary
table of OLS time per operation, its 95% interval and relative half-width, and R².
Benchmark details show declared workload settings and, when available, the OLS
point estimate in ns/element or logical GB/s. Logical bandwidth uses the bytes
per operation declared by the benchmark.
Times use the largest fitting unit, with precision set by the interval. Recorded
within-run comparisons follow, as a ratio chart and a table with a plain reading
of each interval. Each benchmark has a card with its headline estimate, its
batch-average distribution and fit charts, and collapsed sections for the other
diagnostics and raw evidence. Distributions describe batch averages, not
individual invocation latency.

Memory tables show allocation traffic, per-operation traffic, whole-process peak
RSS, the RSS window baseline and increase, and available tracked-heap metrics.
Byte counts use binary units with exact values on hover. If window or
tracked-heap evidence is unavailable throughout a document, the report omits
its columns and explains the availability once above the table.
Incomplete memory runs distinguish completed, failed and unattempted
occurrences. A recovered timing run shows where collection stopped and the
completed passes per selected unit. Its charts and tables use the completed
units' individual worker measurements.
Process diagnostics tables show elapsed batch time and per-process resource
counters from separate workers. They can be composed alongside timing and memory
sources. Report composition leaves the documents independent.
Use <doc:ComparingSavedRuns> to request an explicit comparison.
