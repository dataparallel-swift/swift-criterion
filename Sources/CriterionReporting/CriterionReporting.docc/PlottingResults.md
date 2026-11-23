# Plot saved timing results

Export diagnostic charts without rerunning benchmarks.

## Generate plots from the command line

Build `criterion-plot` from this package. Supply a current-schema timing result
or a timing/memory bundle and a destination directory (including `.` or `/tmp`).
Existing directories are accepted. Missing directories are created if their
parent exists:

```sh
criterion-plot timing.json plots --renderer /path/to/vl-convert
criterion-plot timing.json ecdf-plots --kind=ecdf --filter sum --format=spec
criterion-plot timing.json browser-plots --occurrence 1 --format html \
  --renderer /path/to/vl-convert
```

The default format is SVG. Every export also saves editable `.vl.json`
specifications, a standalone timing source document, and a manifest. For
bundles, plots and source exports use the timing member. Rendering failure
leaves specifications and completed outputs available; the manifest distinguishes
prepared, rendered and unavailable plots. The command prints its manifest path.

Every invocation assigns a fresh export UUID. Files share a prefix such as
`criterion-<exportID>-source.json`, `criterion-<exportID>-manifest.json` and
`criterion-<exportID>-1-ecdf.svg`. This export identity is separate from the
recorded run and benchmark occurrence IDs, which remain in the manifest and
specification metadata. Repeated exports can share a directory safely. All planned
filenames are checked for conflicts and final files are created exclusively;
existing unrelated files remain untouched.

Use `--help` for the generated option list. The last value wins for a repeated
single-value option, such as `--format`. Repeat `--kind` with distinct kinds to
choose views. Repeat `--filter` for literal name substrings, combined with OR.
`--occurrence` uses the one-based position in the original result document,
including unsupported records, before filtering. Repeated names remain separate
occurrences; CLI plot filenames use export UUID, position and plot kind.

`--format spec` needs no renderer. `--format html` exports one bundled HTML chart
per plot, using the same specifications as SVG; it does not assemble a report.
Transparent point targets and wide transparent line strokes make tooltips easier
to reach without enlarging the visible marks.

## Interpret the diagnostics

- `fit`: total batch time against operation count, with the recorded fitted line
  when one exists. A diagnostic nonpositive fit remains visible.
- `residuals`: total batch residuals against operation count.
- `residuals-fitted`: those residuals against fitted total batch time.
- `order`: batch-average ns/op at each batch's actual position in the suite.
  Gaps can contain other benchmarks; the axis is an index, not elapsed wall time.
- `ecdf`: the empirical distribution of equally weighted batch averages.
- `kde`: a Gaussian-smoothed view of those same averages.

Distribution plots describe batch-average throughput, not individual-invocation
latency. Different batch sizes can have different distributions even for the
same operation. No observations are removed as outliers. KDE smoothing is
exploratory: its bandwidth is recorded in point data, and its Gaussian tails
can extend below zero. Constant distributions retain an ECDF but have no KDE.
Unavailable plots and unsupported benchmarks remain explicit in the manifest.
KDE and ECDF plots mark each batch average with a tick along the x axis, and
include distinct colour/dash references for the batch-average mean and the
positive OLS estimate. They are different estimators: batch averages
include batch overhead divided by count, while OLS estimates the slope with a
free intercept. Their positions can legitimately differ. An unavailable OLS
estimate has no reference line; its diagnostic fit is not substituted. ECDFs
extend to a reference outside the observed range with cumulative fraction zero
or one. Reference lines do not imply new distribution confidence intervals.

Each available plot displays the OLS estimate and its existing interval or
unavailable reason; distributions do not introduce new confidence intervals.

## Use the library

```swift
import Criterion
import CriterionReporting
import Foundation

let document = try BenchmarkDocument.read(from: URL(fileURLWithPath: "timing.json"))
let plots = try BenchmarkPlots.make(document: document, kinds: [.ecdf, .residuals])
let renderer = try VLConvertRenderer(executable: URL(fileURLWithPath: "/path/to/vl-convert"))
for plot in plots {
    if let specification = plot.specification {
        let svg = try renderer.render(specification: specification)
        try svg.write(to: URL(fileURLWithPath: plot.filename + ".svg"))
    } else {
        print(plot.name, plot.unavailableReason ?? "unavailable")
    }
}
```

Keep source evidence alongside exported charts. Exact timing integers are kept
in the source and raw-sample tooltips; display coordinates use Double. See
``BenchmarkPlots/make(document:kinds:source:)`` for the preparation contract.
