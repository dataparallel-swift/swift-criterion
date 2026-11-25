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

/// A deterministic workload shared by every adapter in the experiment.
///
/// Each conforming type implements `run` as a non-inlined method in this module.
/// The plain and Criterion executables therefore call the same
/// compiled operation; they differ only in how they repeat it, observe its
/// output, and what they link or preload. Outputs are scalars, so no output
/// storage outlives an operation in any adapter.
public protocol FidelityKernel {
    associatedtype Input
    associatedtype Output

    /// A stable identifier, also used as the benchmark name by each harness.
    var name: String { get }
    /// Operations for one fixed-work sample, sized for roughly 100 ms on the
    /// development container.
    var fixedOperations: Int { get }
    /// Allocations each operation makes, when known exactly from the source.
    var expectedAllocations: Int? { get }
    /// Requested bytes across those allocations, when known exactly.
    var expectedRequestedBytes: Int? { get }

    /// Builds the input reused by every operation. Called outside measurement.
    func makeInput() -> Input
    /// Performs one complete operation.
    func run(_ input: Input) -> Output
    /// A deterministic summary used to check that adapters computed the same
    /// answer and that the work was not removed.
    func digest(_ output: Output) -> UInt64
}

public extension FidelityKernel {
    var expectedAllocations: Int? {
        nil
    }

    var expectedRequestedBytes: Int? {
        nil
    }
}

/// Receives each catalogued kernel with its concrete type.
///
/// Adapters implement this so harness registration is specialized for each
/// kernel rather than going through an existential.
public protocol FidelityKernelVisitor {
    mutating func visit(_ kernel: some FidelityKernel)
}

/// Every kernel in the experiment, in a stable order.
///
/// The orchestration script selects subsets by name; adapters register all of
/// them so that selection, not compilation, decides what runs.
@inlinable
public func visitFidelityKernels(_ visitor: inout some FidelityKernelVisitor) {
    visitor.visit(DotProduct(count: 8192))

    for size in [64, 256] {
        visitor.visit(HeatStencil(size: size, buffers: .reused))
        visitor.visit(HeatStencil(size: size, buffers: .allocated))
    }

    for byteCount in AllocationChurn.byteCounts {
        for live in AllocationChurn.liveCounts {
            visitor.visit(AllocationChurn(byteCount: byteCount, live: live))
        }
    }

    for depth in [14, 18] {
        visitor.visit(BinaryTree(depth: depth, storage: .objects))
        visitor.visit(BinaryTree(depth: depth, storage: .arena))
    }
    visitor.visit(ReferenceTraversal(count: 4096))

    for cost in NeighborLists.costs {
        visitor.visit(NeighborLists(cost: cost, layout: .nested))
        visitor.visit(NeighborLists(cost: cost, layout: .compressed))
    }
}

/// Comparisons each harness declares, as (baseline, contender) kernel names.
public let fidelityComparisons: [(group: String, baseline: String, contender: String)] = [
    (group: "heat-64", baseline: "heat/reused-64", contender: "heat/allocated-64"),
    (group: "heat-256", baseline: "heat/reused-256", contender: "heat/allocated-256"),
    (group: "tree-14", baseline: "tree/arena-14", contender: "tree/objects-14"),
    (group: "tree-18", baseline: "tree/arena-18", contender: "tree/objects-18"),
] + NeighborLists.costs.map { cost in
    (
        group: "neighbors-\(cost)",
        baseline: "neighbors/nested-cost-\(cost)",
        contender: "neighbors/compressed-cost-\(cost)"
    )
}
