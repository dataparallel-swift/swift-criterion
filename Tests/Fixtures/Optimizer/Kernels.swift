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

import CProbe
import ProbeSupport

@inline(__always)
func scalar(_ input: Double) -> Double {
    input.squareRoot() + 1
}

@inline(__always)
func integerScalar(_ input: UInt64) -> UInt64 {
    let mixed = input &* 0x9E37_79B9_7F4A_7C15
    return (mixed >> 17) ^ mixed
}

@_silgen_name("probe_integer_eliminated")
public func integerEliminated(_ input: UInt64, _ count: Int) {
    for _ in 0 ..< count {
        _ = integerScalar(input)
    }
}

@_silgen_name("probe_integer_output_only")
public func integerOutputOnly(_ input: UInt64, _ count: Int) {
    for _ in 0 ..< count {
        observe(integerScalar(input))
    }
}

@_silgen_name("probe_integer_input_output")
public func integerInputOutput(_ input: UInt64, _ count: Int) {
    runBatch(input, count: count, operation: integerScalar)
}

@_silgen_name("probe_captured_input")
public func capturedInput(_ input: UInt64, _ count: Int) {
    // Opacity of Void cannot obscure an unrelated immutable closure capture.
    runBatch((), count: count) { _ in integerScalar(input) }
}

@_silgen_name("probe_register_barrier")
public func registerBarrier(_ input: Double, _ count: Int) {
    for _ in 0 ..< count {
        let opaque = Double(bitPattern: criterion_probe_word_input(input.bitPattern))
        criterion_probe_word_observe(scalar(opaque).bitPattern)
    }
}

@_silgen_name("probe_mechanism_only")
public func mechanismOnly(_ input: UInt64, _ count: Int) {
    runBatch(input, count: count) { $0 }
}

@_silgen_name("probe_eliminated")
public func eliminated(_ input: Double, _ count: Int) {
    for _ in 0 ..< count {
        _ = scalar(input)
    }
}

@_silgen_name("probe_source_sink")
public func sourceSink(_ input: Double, _ count: Int) {
    for _ in 0 ..< count {
        sourceObserve(scalar(input))
    }
}

@_silgen_name("probe_output_only")
public func outputOnly(_ input: Double, _ count: Int) {
    for _ in 0 ..< count {
        observe(scalar(input))
    }
}

@_silgen_name("probe_input_output")
public func inputOutput(_ input: Double, _ count: Int) {
    runBatch(input, count: count, operation: scalar)
}

@_silgen_name("probe_constant")
public func constant(_ count: Int) {
    runBatch(49.0, count: count, operation: scalar)
}

@_silgen_name("probe_collection")
public func collection(_ input: [UInt64], _ count: Int) {
    runBatch(input, count: count) { $0.map { $0 &* 3 &+ 1 } }
}

final class Payload {
    let values: [UInt64]

    init(_ values: [UInt64]) {
        self.values = values
    }
}

@_silgen_name("probe_ownership")
public func ownership(_ input: [UInt64], _ count: Int) {
    runBatch(input, count: count) { Payload($0.map { $0 &* 3 &+ 1 }) }
}

@_silgen_name("probe_cow")
public func cow(_ input: [UInt64], _ count: Int) {
    runBatch(input, count: count) { values in
        var copy = values
        copy.append(42)
        return copy
    }
}

@_silgen_name("probe_registered")
public func registered(_ input: Double) -> RegisteredCase {
    RegisteredCase(input, operation: scalar)
}

@_silgen_name("probe_callsite_registered")
public func callsiteRegistered(_ input: Double) -> RegisteredCase {
    RegisteredCase(batch: { count in runBatch(input, count: count, operation: scalar) })
}

struct ScalarWorkload: Workload {
    func callAsFunction(_ input: Double) -> Double {
        scalar(input)
    }
}

@_silgen_name("probe_protocol_registered")
public func protocolRegistered(_ input: Double) -> RegisteredCase {
    RegisteredCase(input, workload: ScalarWorkload())
}

@_silgen_name("probe_group")
public func group(_ cases: [RegisteredCase], _ count: Int) {
    for item in cases {
        item.batch(count)
    }
}

@_silgen_name("probe_erased")
public func erased(_ input: Double) -> ErasedOperation {
    ErasedOperation(input, operation: scalar)
}

@_silgen_name("probe_async")
public func asyncScalar(_ input: Double, _ count: Int) async {
    await runAsyncBatch(input, count: count) { scalar($0) }
}

@_silgen_name("probe_async_suspending")
public func asyncSuspending(_ input: Double, _ count: Int) async {
    await runAsyncBatch(input, count: count) { value in
        await Task.yield()
        return scalar(value)
    }
}
