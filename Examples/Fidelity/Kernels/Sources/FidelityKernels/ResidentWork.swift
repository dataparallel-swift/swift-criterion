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

import CFidelitySupport

func runResidentWork(_ kernel: some FidelityKernel, adapter: String, operations: Int, warmup: Int) {
    #if os(Linux)
        precondition(operations > 0 && warmup >= 0, "invalid fixed operation counts")
        let earlierPeak = fidelity_rss_high_water()
        precondition(earlierPeak > 0 && fidelity_rss_reset() == 1, "cannot reset the process RSS high-water mark")
        let baseline = fidelity_rss_high_water()
        let input = kernel.makeInput()
        residentOperations(kernel, input: input, count: warmup)
        residentOperations(kernel, input: input, count: operations)
        let peak = withExtendedLifetime(input) { fidelity_rss_high_water() }

        precondition(baseline > 0 && peak >= baseline, "invalid windowed RSS readings")
        let thread = isMainThread() ? "main" : "secondary"
        print(
            #"{"record":"resident","adapter":"\#(adapter)","kernel":"\#(kernel.name)","#
                + #""operations":\#(operations),"warmup":\#(warmup),"thread":"\#(thread)","#
                + #""baseline_bytes":\#(baseline),"window_peak_bytes":\#(peak),"#
                + #""process_peak_bytes":\#(max(peak, earlierPeak))}"#
        )
    #else
        fatalError("FIDELITY_RSS_WINDOW requires Linux")
    #endif
}

#if os(Linux)
    @inline(never)
    private func residentOperations<K: FidelityKernel>(_ kernel: K, input: K.Input, count: Int) {
        withUnsafePointer(to: input) { storage in
            for _ in 0 ..< count {
                let pointer = fidelity_opaque(storage).assumingMemoryBound(to: K.Input.self)
                let output = kernel.run(pointer.pointee)
                withUnsafePointer(to: output) { fidelity_observe($0) }
            }
        }
    }
#endif
