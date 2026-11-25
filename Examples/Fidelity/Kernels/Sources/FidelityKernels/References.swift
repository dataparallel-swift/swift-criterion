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

/// Walks a preallocated linked list of class instances.
///
/// The operation allocates nothing; its cost is pointer chasing plus whatever
/// reference counting the optimizer leaves on each hop, which isolates the
/// price of an interposed Swift runtime from allocator effects.
public struct ReferenceTraversal: FidelityKernel {
    public let count: Int

    public init(count: Int) {
        self.count = count
    }

    public var name: String {
        "arc/list-\(count)"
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

    public func makeInput() -> ListNode {
        var head = ListNode(value: 0, next: nil)
        for value in 1 ..< count {
            head = ListNode(value: value, next: head)
        }
        return head
    }

    @inline(never)
    public func run(_ head: ListNode) -> Int {
        var sum = 0
        var node: ListNode? = head
        while let current = node {
            sum &+= current.value
            node = current.next
        }
        return sum
    }

    public func digest(_ output: Int) -> UInt64 {
        UInt64(truncatingIfNeeded: output)
    }
}

public final class ListNode {
    let value: Int
    var next: ListNode?

    init(value: Int, next: ListNode?) {
        self.value = value
        self.next = next
    }

    /// Release iteratively so long lists do not overflow a secondary thread's stack.
    deinit {
        var node = next.take()
        while let current = node {
            node = current.next.take()
        }
    }
}
