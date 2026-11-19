# ``CriterionReporting``

Generate editable diagnostic plots from saved timing evidence.

## Overview

`CriterionReporting` prepares self-contained Vega-Lite specifications. It never
executes a benchmark or links allocator instrumentation. ``VLConvertRenderer``
optionally converts a specification into SVG or bundled per-plot HTML using an
external executable. HTML report composition across plots or runs is separate.

## Topics

### Export plots

- <doc:PlottingResults>
- ``BenchmarkPlots``
- ``BenchmarkPlot``
- ``BenchmarkPlotKind``

### Render specifications

- ``VLConvertRenderer``
- ``BenchmarkPlotError``
