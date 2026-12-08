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

import CCriterionSupport

package struct ProcessResidentMemory: Codable, Sendable {
    package let bytes: UInt64
    package let source: String
    package let window: MemoryResidentWindowEvidence

    package struct Window {
        private let entry: criterion_rss_window

        package init() {
            entry = criterion_rss_window_start()
        }

        package func finish() throws -> ProcessResidentMemory {
            var window = entry
            var processPeak: UInt64 = 0
            var windowPeak: UInt64 = 0
            try memoryRequire(
                criterion_rss_window_finish(&window, &processPeak, &windowPeak) == 1,
                "cannot read process peak RSS"
            )
            let evidence: MemoryResidentWindowEvidence = switch window.status {
            case CRITERION_RSS_WINDOW_AVAILABLE:
                try .available(.init(baselineBytes: window.baseline_bytes, peakBytes: windowPeak, method: .linuxVmHWM))
            case CRITERION_RSS_WINDOW_UNSUPPORTED:
                .unavailable(reason: "platform does not expose a resettable RSS high-water mark")
            case CRITERION_RSS_WINDOW_INITIAL_READ_FAILED:
                .unavailable(reason: "cannot read peak RSS before the window")
            case CRITERION_RSS_WINDOW_RESET_FAILED:
                .unavailable(reason: "cannot reset peak RSS using /proc/self/clear_refs")
            case CRITERION_RSS_WINDOW_BASELINE_READ_FAILED:
                .unavailable(reason: "cannot read RSS baseline after reset")
            case CRITERION_RSS_WINDOW_PEAK_BELOW_BASELINE:
                .unavailable(reason: "RSS window peak fell below its entry baseline")
            default:
                throw MemoryBenchmarkError("unknown RSS window status")
            }
            return ProcessResidentMemory(
                bytes: processPeak,
                source: String(cString: criterion_process_rss_source()),
                window: evidence
            )
        }
    }
}
