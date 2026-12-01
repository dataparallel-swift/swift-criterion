# Compose an HTML report

Turn saved timing and memory evidence into one portable, interactive HTML file.

## Generate a report

Build the `criterion-report` executable and install the pinned converter as
explained in the [contributor setup guide](../../../../docs/PLOTTING.md).
Then run:

```sh
criterion-report timing.json memory.json -o report.html \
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
unchanged from `criterion-plot`'s form. The page follows the system light or dark
appearance. Without JavaScript, tables, provenance and source downloads remain
available.

The converter is needed during generation when timing charts are available.
Memory-only and wholly unsupported timing reports need no converter. Rendering
uses the same enlarged hover targets and specifications as <doc:PlottingResults>.

## Save timing and memory in one JSON file

The benchmark executable's default run saves both kinds with
`--output run.json`. To assemble separately collected results, use jq:

```sh
jq -n --slurpfile timing timing.json --slurpfile memory memory.json \
  '{kind: "criterion-bundle", schemaVersion: 1, timing: $timing[0], memory: $memory[0]}' \
  > run.json
criterion-report run.json -o report.html --renderer /path/to/vl-convert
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
criterion-report --manifest groups.json --output report.html \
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
Times use the largest fitting unit, with precision set by the interval. Recorded
within-run comparisons follow, as a ratio chart and a table with a plain reading
of each interval. Each benchmark has a card with its headline estimate, its
batch-average distribution and fit charts, and collapsed sections for the other
diagnostics and raw evidence. Distributions describe batch averages, not
individual invocation latency.

Memory tables show allocation traffic, per-operation traffic, whole-process peak
RSS and available tracked-heap metrics, with byte counts in binary units and exact
values on hover. Metrics unavailable for a whole document are noted once, with
their reason.
Incomplete runs distinguish completed, failed and unattempted occurrences.
No timing/memory row association, cross-run pooling or new ratios are inferred.
Use <doc:ComparingSavedRuns> to request an explicit comparison.

## Compose reports from Swift

```swift
import CriterionReporting
import Foundation

let timing = try BenchmarkReportSource(
    name: "timing.json", data: Data(contentsOf: URL(fileURLWithPath: "timing.json")))
let memory = try BenchmarkReportSource(
    name: "memory.json", data: Data(contentsOf: URL(fileURLWithPath: "memory.json")))
let group = try BenchmarkReportGroup(name: "Arrays", sources: [timing, memory])
let renderer = try VLConvertRenderer(executable: URL(fileURLWithPath: "/path/to/vl-convert"))
let html = try BenchmarkReport.html(groups: [group], renderer: renderer)
```

See ``BenchmarkReportSource``, ``BenchmarkReportGroup`` and ``BenchmarkReport``
for validation and composition contracts. Composition does not publish a file;
the caller owns publication of the returned bytes.
