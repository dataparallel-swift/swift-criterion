# ``CriterionTimingCLI``

Build a standalone timing executable from shared benchmark definitions.

## Overview

Start with <doc:StandaloneExecutable>. `Criterion` owns operations, timing,
scheduling, statistics and result generation. CriterionTimingCLI adds argument parsing,
selection, concise text output and optional JSON publication. SwiftPM builds an
ordinary executable; no command plugin is required.

## Topics

### Build and run an executable

- <doc:StandaloneExecutable>

### Control execution and publication

- <doc:UsingCommand>
- ``BenchmarkCommand``
- ``BenchmarkCommandMetadata``
- ``BenchmarkCommandResult``
- ``BenchmarkCommandError``
