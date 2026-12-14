# ``Criterion``

Measure repeated operations and analyze calibrated batch timings.

## Overview

Define the work in a ``Benchmark``, then use ``BenchmarkRunner`` to measure it
from Swift. Criterion chooses how many times to repeat the operation, records
the elapsed time of each batch, and estimates the time per operation. You can
run synchronous and asynchronous benchmarks, compare implementations in
matched rounds, and save results as JSON.

Start with <doc:GettingStarted>. Use the `CriterionCLI` product when you want a
standalone benchmark executable with timing and memory collection.

## Topics

### Learn the basics

- <doc:GettingStarted>

### Define and run work

- <doc:SharingDefinitions>
- <doc:ComparingBenchmarks>
- <doc:AsyncBenchmarks>
- ``Benchmark``
- ``BenchmarkWorkload``
- ``BenchmarkOperation``
- ``AsyncBenchmarkOperation``
- ``BenchmarkExecution``
- ``BenchmarkGroup``
- ``BenchmarkRunner``
- ``BenchmarkProgressEvent``
- ``BenchmarkConfiguration``

### Read timing results

- ``BenchmarkResult``
- ``BenchmarkThreadRole``
- ``BenchmarkEstimate``
- ``CalibrationRecord``
- ``CalibrationTermination``
- ``BatchObservation``
- ``TimingDiagnostics``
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

### Read and write result files

- <doc:PersistingResults>
- ``BenchmarkResultFile``
- ``BenchmarkResultBundle``
- ``BenchmarkDocument``
- ``BenchmarkDocumentError``
- ``BenchmarkPublicationError``
- ``BenchmarkRunIdentity``
- ``BenchmarkMethod``
- ``BenchmarkProvenance``
- ``BenchmarkEvidence``
- ``BenchmarkSource``
- ``BenchmarkSuiteResult``
- ``BenchmarkRecord``
- ``BenchmarkExecutionReference``
- ``BenchmarkComparisonRecord``
- ``BenchmarkComparisonOrdering``
- ``BenchmarkComparisonRound``
- ``BenchmarkComparisonEstimate``
- ``MatchedRatioDiagnostics``
- ``BenchmarkRepeatedUnit``
- ``BenchmarkWorkerSummary``

### Register suites and comparisons

- ``BenchmarkSuite``
- ``BenchmarkComparison``

### Fixture lifecycle

- <doc:DefinitionsAndLifecycle>
- ``BenchmarkCleanupError``

### Read memory results

- ``MemoryDocument``
- ``MemoryBenchmarkDescriptor``
- ``MemoryBenchmarkRecord``
- ``MemoryRunFailure``
- ``MemoryBenchmarkError``
- ``MemoryConfiguration``
- ``MemoryAllocationResult``
- ``MemoryResidentWorker``
- ``MemoryResidentWindow``
- ``MemoryResidentWindowEvidence``
- ``MemoryHeap``
- ``MemoryHeapEvidence``
