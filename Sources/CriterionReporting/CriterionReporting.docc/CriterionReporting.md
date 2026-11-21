# ``CriterionReporting``

Generate diagnostic plots and interactive reports from saved benchmark evidence.

## Overview

`CriterionReporting` prepares self-contained Vega-Lite specifications. It never
executes a benchmark or links allocator instrumentation. ``VLConvertRenderer``
optionally converts a specification into SVG or bundled per-plot HTML using an
external executable. ``BenchmarkReport`` composes timing and memory documents
into offline interactive HTML. Request an explicit run comparison to
match benchmarks across two saved runs.

## Topics

### Export plots

- <doc:PlottingResults>
- ``BenchmarkPlots``
- ``BenchmarkPlot``
- ``BenchmarkPlotKind``

### Render specifications

- ``VLConvertRenderer``
- ``BenchmarkPlotError``

### Compose reports

- <doc:ComposingReports>
- ``BenchmarkReport``
- ``BenchmarkReportSource``
- ``BenchmarkReportGroup``

### Compare saved runs

- <doc:ComparingSavedRuns>
- ``BenchmarkRunComparison``
