# ``CriterionMemoryCLI``

Run memory benchmarks in separate processes through a standalone executable.

## Overview

The parent selects definitions and runs workers sequentially. Each selected
occurrence receives a fresh executable process, including repeated names and
comparison members. Only workers run setup and allocation collection. Reports
retain individual measurements and comparison roles, without ratio analysis.

## Topics

### Run a command
- <doc:MemoryExecutable>
- ``BenchmarkCommand``
- ``BenchmarkCommandMetadata``
- ``BenchmarkCommandResult``
- ``BenchmarkCommandError``
