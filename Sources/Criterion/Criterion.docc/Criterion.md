# ``Criterion``

Measure repeated operations and analyze calibrated batch timings.

## Overview

Criterion provides a synchronous library runner, deferred benchmark definitions,
calibration, deterministic sampling and statistical analysis. Your executable
chooses when to run it and what to do with the returned evidence.

Start with <doc:GettingStarted>. The current implementation collects calibrated
batches; async execution, comparison records and the executable interface are
subsequent additions.

## Topics

### Define and run work

- <doc:GettingStarted>
- ``Benchmark``
- ``BenchmarkOperation``
- ``BenchmarkGroup``
- ``BenchmarkRunner``
- ``BenchmarkConfiguration``

### Inspect evidence

- ``BenchmarkResult``
- ``CalibrationRecord``
- ``CalibrationTermination``
- ``BatchObservation``
- ``BenchmarkStatistics``
- ``TimingStatistics``
- ``DescriptiveStatistics``
- ``LinearFit``
- ``RegressionAnalysis``
- ``RegressionFailure``
- ``SlopeBootstrap``
- ``BootstrapDiagnostics``
- ``BootstrapFailure``
- ``StatisticsConfiguration``

### Handle failure

- ``BenchmarkError``
- ``BenchmarkExecutionError``
- ``BenchmarkPhase``
