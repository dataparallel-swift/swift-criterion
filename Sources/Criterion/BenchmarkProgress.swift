// Copyright (c) 2026 The swift-criterion authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

/// Display notifications from a suite run, delivered synchronously on the caller's
/// isolation, outside all timed batches. Callbacks need not be Sendable and must
/// not throw. Their work can affect the environment of subsequent measurements.
/// Completed values are display snapshots, not validated partial documents.
public enum BenchmarkProgressEvent: Sendable {
    /// A selected independent occurrence or complete comparison is about to start.
    /// Names are labels and may repeat. No fixture has been prepared for this unit.
    case started(name: String)
    /// A whole unit finished analysis and successful teardown. Unsupported cases
    /// also complete. Comparison members are delivered together, with their ratios;
    /// no events occur between paired samples. Failure aborts without this event
    /// for the failed unit or any events for later units.
    case completed(benchmarks: [BenchmarkRecord], comparison: BenchmarkComparisonRecord?, estimates: [BenchmarkComparisonEstimate])
}

extension SuiteUnit {
    var name: String {
        switch self {
        case let .individual(entry): entry.name
        case let .comparison(plan, _): plan.name
        }
    }
}

extension SuiteEvidence {
    func completion(_ unit: SuiteUnit) -> BenchmarkProgressEvent {
        switch unit {
        case let .individual(entry):
            .completed(benchmarks: [records[entry.id]!], comparison: nil, estimates: [])
        case let .comparison(_, entries):
            .completed(
                benchmarks: entries.map { records[$0.id]! },
                comparison: comparisons.last!,
                estimates: BenchmarkComparisonEstimate.analyze(comparisons.last!, records: records)
            )
        }
    }
}

public extension BenchmarkRunner {
    /// Whether Criterion itself was compiled with the DEBUG conditional enabled.
    /// This does not establish the optimization settings of consumer modules.
    static var isDebugBuild: Bool {
        #if DEBUG
            true
        #else
            false
        #endif
    }
}
