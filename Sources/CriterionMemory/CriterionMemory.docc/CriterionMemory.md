# ``CriterionMemory``

Collect allocation traffic and process memory evidence independently of timing.

## Overview

Link this product only into memory executables. It reuses Criterion benchmark
operations and fixture cleanup, with fixed operation counts and no timing
calibration. Current-process calls do not provide process isolation; use
CriterionCLI for fresh-process suite execution.

## Topics

### Collect evidence
- ``MemoryBenchmarkRunner``
- ``MemoryConfiguration``
- ``MemoryBenchmarkResult``
- ``MemoryAllocationResult``
- ``MemoryHeap``
- ``MemoryHeapEvidence``

### Preserve evidence
- ``MemoryDocument``
- ``MemoryBenchmarkDescriptor``
- ``MemoryBenchmarkRecord``
- ``MemoryRunFailure``
- ``MemoryBenchmarkError``

### Understand measurements
- <doc:MemoryMeasurements>
