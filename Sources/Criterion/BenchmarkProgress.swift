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

/// A notification that a benchmark or comparison started or completed.
///
/// The suite runner delivers callbacks synchronously on caller isolation, outside
/// all timed batches. Callbacks need not be `Sendable` and must not throw. Their
/// work can affect the environment of subsequent measurements. Completed values
/// are display snapshots, not validated partial documents.
public enum BenchmarkProgressEvent: Sendable {
    /// An independent benchmark or a complete comparison is about to start.
    ///
    /// Names are display labels and may repeat. No input has yet been prepared
    /// for this benchmark or comparison.
    case started(name: String)
    /// A benchmark or whole comparison finished analysis and successful cleanup.
    ///
    /// Unsupported definitions also complete. Comparison members and their ratios
    /// arrive together, with no notifications between matched samples. A failed
    /// benchmark or comparison does not complete; no later definitions start.
    case completed(
        benchmarks: [BenchmarkRecord],
        comparison: BenchmarkComparisonRecord?,
        estimates: [BenchmarkComparisonEstimate]
    )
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

package extension BenchmarkRunner {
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
