# Persist benchmark results

Save a completed library run with explicit workload and provenance information.

## Create a document

Run the selected suite first. Use its shared identity when recording provenance,
and describe the work represented by one operation:

```swift
import Criterion
import Foundation

let benchmarks = [Benchmark("sum", setup: { Array(0..<1000) }) {
    $0.reduce(0, +)
}]
let results = try BenchmarkRunner.run(benchmarks)
let provenance = try BenchmarkProvenance(
    identity: results[0].identity,
    operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
    architecture: "arm64",
    logicalProcessorCount: ProcessInfo.processInfo.processorCount,
    toolchain: .unavailable(reason: "not supplied by this executable"),
    buildConfiguration: .known("release"),
    sources: [BenchmarkSource(identifier: "criterion",
                              revision: .unavailable(reason: "not stamped at build time"),
                              dirty: nil)],
    commandLine: CommandLine.arguments
)
let contract = try BenchmarkContract(
    workloadID: "sum-int-1000/v1", operation: "sum one array of 1000 integers",
    execution: .synchronous, mutationScope: .immutable
)
let records = try results.map { try BenchmarkCaseRecord(result: $0, contract: contract) }
let document = try BenchmarkDocument.sequential(provenance: provenance, cases: records)
let destination = URL(fileURLWithPath: "results.json")
try document.write(to: destination)
let restored = try BenchmarkDocument.read(from: destination)
```

Supply the actual architecture, compiler, flags and revisions from your build
system when available. Only include environment values you intend to publish.
For mixed suites, provide each case's actual execution mode and workload contract.

``BenchmarkDocument/write(to:)`` refuses an existing file. Choose a fresh path for
each run. Setup or operation errors throw before a completed document is created;
handle them in your executable or test. Unsupported backends can be represented
with ``BenchmarkCaseRecord/init(unsupported:contract:reason:)``.

## Interpret restored evidence

Raw samples, calibration and unavailable estimates survive a round trip. Read
contracts in the API reference for validation and failure details. Decoding
recomputes statistical analysis, including bootstrap intervals.

Sequential documents contain no paired comparisons. The explicit
``BenchmarkComparison`` and ``BenchmarkComparisonRound`` records are for collectors
that record actual complete rounds and their execution order.
Register a ``BenchmarkSuite`` with ``BenchmarkComparisonPlan`` entries to have
the library collect those rounds; a ``BenchmarkSuiteResult`` supplies the complete
timeline for its document. Copying independent
result arrays into those records does not establish trustworthy pairing. A
comparison reports median within-round ratios, whereas absolute timing uses an
OLS slope. Organizational groups alone never authorize a speedup estimate.
