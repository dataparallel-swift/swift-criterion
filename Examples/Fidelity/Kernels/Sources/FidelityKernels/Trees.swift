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

/// Builds a complete binary tree, sums it, and drops it.
///
/// The object variant allocates one class instance per node and releases the
/// graph when the operation returns; the arena variant stores nodes in one
/// array with integer child indices. Both visit nodes in the same order and
/// return the same sum.
public struct BinaryTree: FidelityKernel {
    public enum Storage: String, Sendable {
        case objects
        case arena
    }

    public let depth: Int
    public let storage: Storage

    public init(depth: Int, storage: Storage) {
        self.depth = depth
        self.storage = storage
    }

    public var nodeCount: Int {
        (1 << depth) - 1
    }

    public var name: String {
        "tree/\(storage.rawValue)-\(depth)"
    }

    public var fixedOperations: Int {
        let scale = 1 << max(0, depth - 14)
        switch storage {
        case .objects: return max(10, 200 / scale)
        case .arena: return max(20, 1000 / scale)
        }
    }

    public var expectedAllocations: Int? {
        switch storage {
        case .objects: nodeCount
        case .arena: 1
        }
    }

    public var expectedRequestedBytes: Int? {
        switch storage {
        // Object header (16 bytes) plus value and two optional references.
        case .objects: nodeCount * 40
        // Array storage header (32 bytes) plus 16-byte arena nodes.
        case .arena: 32 + nodeCount * MemoryLayout<ArenaNode>.stride
        }
    }

    public func makeInput() -> Int {
        depth
    }

    @inline(never)
    public func run(_ depth: Int) -> Int {
        switch storage {
        case .objects:
            let root = TreeNode.build(depth: depth, value: 1)
            return root.sum()
        case .arena:
            var nodes = ContiguousArray<ArenaNode>()
            nodes.reserveCapacity(nodeCount)
            let root = ArenaNode.build(depth: depth, value: 1, into: &nodes)
            return nodes.withUnsafeBufferPointer { ArenaNode.sum(root, in: $0) }
        }
    }

    public func digest(_ output: Int) -> UInt64 {
        UInt64(truncatingIfNeeded: output)
    }
}

final class TreeNode {
    let value: Int
    let left: TreeNode?
    let right: TreeNode?

    init(value: Int, left: TreeNode?, right: TreeNode?) {
        self.value = value
        self.left = left
        self.right = right
    }

    static func build(depth: Int, value: Int) -> TreeNode {
        guard depth > 1 else { return TreeNode(value: value, left: nil, right: nil) }
        let left = build(depth: depth - 1, value: 2 * value)
        let right = build(depth: depth - 1, value: 2 * value + 1)
        return TreeNode(value: value, left: left, right: right)
    }

    func sum() -> Int {
        value &+ (left?.sum() ?? 0) &+ (right?.sum() ?? 0)
    }
}

struct ArenaNode {
    var value: Int
    var left: Int32
    var right: Int32

    static func build(depth: Int, value: Int, into nodes: inout ContiguousArray<ArenaNode>) -> Int32 {
        guard depth > 1 else {
            nodes.append(ArenaNode(value: value, left: -1, right: -1))
            return Int32(nodes.count - 1)
        }
        let left = build(depth: depth - 1, value: 2 * value, into: &nodes)
        let right = build(depth: depth - 1, value: 2 * value + 1, into: &nodes)
        nodes.append(ArenaNode(value: value, left: left, right: right))
        return Int32(nodes.count - 1)
    }

    static func sum(_ index: Int32, in nodes: UnsafeBufferPointer<ArenaNode>) -> Int {
        guard index >= 0 else { return 0 }
        let node = nodes[Int(index)]
        return node.value &+ sum(node.left, in: nodes) &+ sum(node.right, in: nodes)
    }
}
