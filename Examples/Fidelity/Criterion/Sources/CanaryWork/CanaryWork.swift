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
import Dispatch

public let scalarInput: UInt64 = 5
public let arrayInput: [UInt64] = [3, 5, 7, 11]

@inlinable
public func canaryScalar(_ input: UInt64) -> UInt64 {
    (input &* 13 &+ 17) ^ 0x5A
}

@inlinable
public func canaryArray(_ input: [UInt64]) -> [UInt64] {
    var result = input
    result[0] &+= result[2]
    result[3] ^= result[1]
    return result
}

public func verifyScalar(_ value: UInt64) {
    precondition(value == 8, "wrong scalar output")
}

public func verifyArray(_ value: [UInt64]) {
    precondition(value == [10, 5, 7, 14], "wrong array output")
    precondition(arrayInput == [3, 5, 7, 11], "input was mutated")
}

/// Matches the timing scope of an operation batch. The input can change from
/// the optimizer's perspective and the complete output is observed.
@inline(__always)
private func plainBatch<Input>(
    input: Input,
    operations: Int,
    operation: (Input) -> some Any
) -> Double {
    let start = DispatchTime.now().uptimeNanoseconds
    withUnsafePointer(to: input) { storage in
        for _ in 0 ..< operations {
            let value = fidelity_opaque(storage).assumingMemoryBound(to: Input.self).pointee
            let output = operation(value)
            withUnsafePointer(to: output) { _ = fidelity_opaque($0) }
        }
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    return Double(elapsed) / Double(operations)
}

@inline(never)
private func plainScalarBatch() -> Double {
    plainBatch(input: scalarInput, operations: 1_000_000, operation: canaryScalar)
}

@inline(never)
private func plainArrayBatch() -> Double {
    plainBatch(input: arrayInput, operations: 100_000, operation: canaryArray)
}

public enum InlineCanary: String {
    case scalar
    case array

    /// One warmup batch, then the median of five equally sized batches.
    public func plainMedian() -> Double {
        let measure: () -> Double = switch self {
        case .scalar: plainScalarBatch
        case .array: plainArrayBatch
        }
        _ = measure()
        return (0 ..< 5).map { _ in measure() }.sorted()[2]
    }
}
