# Criterion command-line tool

Export timing diagnostics, compose offline reports, and compare saved runs.

@Metadata {
    @TechnologyRoot
}

## Overview

Build the `criterion` executable with `swift build -c release --product criterion`.
Use `criterion --help` for available subcommands or `criterion help report` for
a subcommand's arguments and options.

The tool reads saved JSON. Plot specifications need no renderer. SVG and
interactive HTML charts use the pinned external converter.

## Topics

- <doc:PlottingResults>
- <doc:ComposingReports>
- <doc:ComparingSavedRuns>
- <doc:GatingRegressions>
