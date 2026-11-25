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

@testable import FidelityKernels
import Testing

@Test func kernelNamesAreUnique() {
    let names = fidelityKernelNames()
    #expect(Set(names).count == names.count)
    for comparison in fidelityComparisons {
        #expect(names.contains(comparison.baseline))
        #expect(names.contains(comparison.contender))
    }
}

@Test func dotProductMatchesClosedArithmetic() {
    let kernel = DotProduct(count: 8192)
    let input = kernel.makeInput()
    let expected = zip(input.x, input.y).reduce(0.0) { $0 + $1.0 * $1.1 }
    #expect(kernel.run(input) == expected)
}

@Test(arguments: [64, 256])
func heatVariantsAreBitIdentical(size: Int) {
    let reused = HeatStencil(size: size, buffers: .reused)
    let allocated = HeatStencil(size: size, buffers: .allocated)
    let field = reused.makeInput()
    let answer = reused.run(field)
    #expect(answer.bitPattern == allocated.run(field).bitPattern)
    // A second run on the same input must not depend on the previous one.
    #expect(answer.bitPattern == reused.run(field).bitPattern)
    #expect(answer > Double(size))
}

@Test(arguments: [14, 18])
func treeVariantsAgreeWithClosedForm(depth: Int) {
    let nodes = (1 << depth) - 1
    let expected = nodes * (nodes + 1) / 2
    #expect(BinaryTree(depth: depth, storage: .objects).run(depth) == expected)
    #expect(BinaryTree(depth: depth, storage: .arena).run(depth) == expected)
}

@Test(arguments: NeighborLists.costs)
func neighborLayoutsAgree(cost: Int) {
    let nested = NeighborLists(cost: cost, layout: .nested)
    let compressed = NeighborLists(cost: cost, layout: .compressed)
    let count = nested.makeInput()
    let answer = nested.run(count)
    #expect(answer == compressed.run(count))
    #expect(answer != 0)
}

@Test func churnObservesEveryBlock() {
    for byteCount in AllocationChurn.byteCounts {
        for live in AllocationChurn.liveCounts {
            let kernel = AllocationChurn(byteCount: byteCount, live: live)
            let slots = kernel.makeInput()
            let marks = (0 ..< AllocationChurn.allocationsPerOperation).reduce(0) { total, allocation in
                let mark = Int(UInt8(truncatingIfNeeded: allocation))
                return total + mark + Int(UInt8(truncatingIfNeeded: mark + 1))
            }
            #expect(kernel.run(slots) == marks)
            #expect(kernel.run(slots) == marks)
        }
    }
}

@Test func traversalSumsEveryNode() {
    let kernel = ReferenceTraversal(count: 4096)
    #expect(kernel.run(kernel.makeInput()) == 4095 * 4096 / 2)
}
