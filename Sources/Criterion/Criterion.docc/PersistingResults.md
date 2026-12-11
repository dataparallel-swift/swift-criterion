# Persist benchmark results

Read saved timing and memory evidence, or attach provenance and publish a
versioned timing document from a library run.

## Read a saved result

Use ``BenchmarkResultFile`` when you have a file from `--output` and the
collection mode can vary. The default CLI run saves a bundle. Runs with
`--only-timing` or `--only-memory` save a standalone document.

```swift
import Criterion
import Foundation

let url = URL(fileURLWithPath: "run.json")
switch try BenchmarkResultFile.read(from: url) {
case .timing(let timing):
    print(timing.benchmarks.map(\.name))
case .memory(let memory):
    print(memory.records.map(\.descriptor.name))
case .bundle(let bundle):
    print(bundle.timing.benchmarks.map(\.name))
    print(bundle.memory.records.map(\.descriptor.name))
}
```

Use ``BenchmarkResultFile/decode(_:)`` if you already have the JSON as
`Data`. When the format is known, ``BenchmarkDocument``,
``MemoryDocument``, and ``BenchmarkResultBundle`` each provide the same
`read(from:)` and `decode(_:)` entry points.

Recovered memory evidence, whether standalone or bundled with complete timing,
can have ``MemoryDocument/status`` set to `.incomplete`. Its records retain
the completed prefix of the selection. Use `criterion report` to inspect
incomplete timing envelopes or process diagnostics. For diagnostic automation,
consume the JSON emitted by `--diagnostics`.

## Run and save a suite

Ordinary measurement accepts arrays. Use a suite when you want its complete
unsupported/comparison records and timeline:

```swift
import Criterion
import Foundation

let sum = Benchmark("sum", description: "Sum one array of 1000 integers",
                    setup: { Array(0..<1000) }) { $0.reduce(0, +) }
let suite = try BenchmarkSuite(benchmarks: [sum])
let result = try BenchmarkRunner.run(suite)
let provenance = try BenchmarkProvenance(
    identity: result.identity,
    operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
    architecture: "arm64",
    logicalProcessorCount: ProcessInfo.processInfo.processorCount,
    processorModel: .unavailable(reason: "not recorded by this example"),
    toolchain: .unavailable(reason: "not stamped by executable"),
    buildConfiguration: .known("release"),
    sources: [BenchmarkSource(identifier: "criterion",
                              revision: .unavailable(reason: "not stamped at build time"), dirty: nil)],
    commandLine: CommandLine.arguments
)
let document = try result.document(provenance: provenance)
try document.write(to: URL(fileURLWithPath: "results.json"))
```

Supply actual build/source evidence when available. Publish only intentional
environment entries. CLI execution constructs this envelope automatically.
For regression gates, supply a known build compiler identifier as `toolchain`
and set `toolchainSource: .buildStamp`.

``BenchmarkDocument/write(to:overwrite:)`` refuses an existing destination by
default. Pass `overwrite: true` to atomically replace a regular file after encoding;
symlinks and directories are rejected. Preflight never changes the old file, and
failed publication preserves it. For CLI collection, use `--force` alongside
`--output`. The timing reader replays the analysis to
validate the evidence and retains the stored diagnostics.
Readers reject other schema versions explicitly; no implicit migration or name-based
pairing occurs. Seeds and raw nanosecond values are decimal JSON strings, preserving
their full `UInt64` range through JSON tools. Counts and indices are numeric safe
integers; statistical estimates remain floating point. Public Swift properties
remain numeric. Outcomes and estimates use explicit status tags and named fields.

## Inspect evidence

``BenchmarkResult`` contains one measured occurrence. ``BenchmarkRecord`` also
represents unsupported occurrences. ``BenchmarkSuiteResult`` retains their actual
batch timeline and ``BenchmarkComparisonRecord`` evidence; adding provenance
produces ``BenchmarkDocument``. Callers do not need to assemble these records for
normal execution. Occurrence IDs identify individual executions. An optional
comparison key identifies the case across saved runs. When supplied, the key and
declared workload are retained in timing records and memory descriptors, including
unsupported cases. See <doc:DefinitionsAndLifecycle> for an example.

When a standalone timing command collects multiple fresh workers per
placement, ``BenchmarkDocument/repeatedUnits`` groups their occurrence IDs
by pass. ``BenchmarkDocument/workerSummaries`` contains the derived
between-process estimates. Read each occurrence's result for its individual
fit, samples and process identity.

An explicitly declared ``BenchmarkComparison`` collects matched rounds when all
members are selected. Ordinary groups and sequential arrays never imply pairing.
The comparison estimator is a median of within-round ratios; absolute timing uses
an OLS slope. One operation includes a complete invocation and any fixed loop
inside it. Workload counts support derived rates while the saved timing evidence
remains per operation.
