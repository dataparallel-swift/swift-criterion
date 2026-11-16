# ``Criterion``

Measure repeated operations and analyze calibrated batch timings.

## Overview

Criterion provides synchronous and native async library runners, deferred benchmark definitions,
calibration, deterministic sampling and statistical analysis. Your executable
chooses when to run it and what to do with the returned evidence.

Start with <doc:GettingStarted>. The current implementation collects calibrated
batches with versioned result documents and explicit comparison evidence.
CriterionCLI supplies the standalone executable interface.

## Topics

### Define and run work

- <doc:GettingStarted>
- <doc:AsyncBenchmarks>
- ``Benchmark``
- ``BenchmarkOperation``
- ``AsyncBenchmarkOperation``
- ``BenchmarkExecution``
- ``BenchmarkGroup``
- ``BenchmarkRunner``
- ``BenchmarkProgressEvent``
- ``BenchmarkConfiguration``

### Inspect evidence

- ``BenchmarkResult``
- ``BenchmarkEstimate``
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

### Persist and compare evidence

- <doc:PersistingResults>
- ``BenchmarkDocument``
- ``BenchmarkDocumentError``
- ``BenchmarkPublicationError``
- ``BenchmarkRunIdentity``
- ``BenchmarkMethod``
- ``BenchmarkProvenance``
- ``BenchmarkEvidence``
- ``BenchmarkSource``
- ``BenchmarkRecord``
- ``BenchmarkExecutionReference``
- ``BenchmarkComparison``
- ``BenchmarkComparisonRound``
- ``BenchmarkComparisonEstimate``

### Register suites and comparisons

- ``BenchmarkSuite``
- ``BenchmarkSuiteResult``
- ``BenchmarkComparisonRecord``
- ``BenchmarkComparisonOrdering``

### Fixture lifecycle

- <doc:DefinitionsAndLifecycle>
- ``BenchmarkCleanupError``
