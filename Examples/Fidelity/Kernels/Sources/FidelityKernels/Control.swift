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

/// A preallocated numerical control: no allocation or reference counting in
/// the operation, so no harness should change its cost.
public struct DotProduct: FidelityKernel {
    public let count: Int

    public init(count: Int) {
        self.count = count
    }

    public var name: String {
        "control/dot-\(count)"
    }

    public var fixedOperations: Int {
        10000
    }

    public var expectedAllocations: Int? {
        0
    }

    public var expectedRequestedBytes: Int? {
        0
    }

    public func makeInput() -> (x: [Double], y: [Double]) {
        let x = (0 ..< count).map { Double($0 % 17) * 0.25 }
        let y = (0 ..< count).map { Double($0 % 13) * 0.5 - 2 }
        return (x, y)
    }

    @inline(never)
    public func run(_ input: (x: [Double], y: [Double])) -> Double {
        input.x.withUnsafeBufferPointer { x in
            input.y.withUnsafeBufferPointer { y in
                var sum = 0.0
                for index in 0 ..< x.count {
                    sum += x[index] * y[index]
                }
                return sum
            }
        }
    }

    public func digest(_ output: Double) -> UInt64 {
        output.bitPattern
    }
}
