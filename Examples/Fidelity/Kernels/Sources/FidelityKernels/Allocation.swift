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

/// Allocation stress with a known request size and lifetime.
///
/// Each operation makes `allocationsPerOperation` raw allocations of exactly
/// `byteCount` bytes with 16-byte alignment. On Linux the Swift runtime serves
/// default-aligned raw allocations with `posix_memalign`, not `malloc`, so
/// allocator interposers that prefix a header to `malloc` blocks do not here.
/// Up to `live` blocks stay allocated in a ring; each new allocation replaces
/// the oldest. The first and last byte of every block are written and read, so
/// the requests cannot be removed and touched pages count toward RSS. Every
/// block is freed before the operation returns.
public struct AllocationChurn: FidelityKernel {
    public static let byteCounts = [
        64,
        1000,
        1024,
        65536,
    ]
    public static let liveCounts = [
        1,
        256,
    ]
    public static let allocationsPerOperation = 1000

    public let byteCount: Int
    public let live: Int

    public init(byteCount: Int, live: Int) {
        self.byteCount = byteCount
        self.live = live
    }

    public var name: String {
        "alloc/bytes-\(byteCount)-live-\(live)"
    }

    public var fixedOperations: Int {
        byteCount >= 65536 ? 500 : 2000
    }

    public var expectedAllocations: Int? {
        Self.allocationsPerOperation
    }

    public var expectedRequestedBytes: Int? {
        Self.allocationsPerOperation * byteCount
    }

    public func makeInput() -> ChurnSlots {
        ChurnSlots(count: live)
    }

    @inline(never)
    public func run(_ slots: ChurnSlots) -> Int {
        var observed = 0
        for allocation in 0 ..< Self.allocationsPerOperation {
            let slot = allocation % live
            if let previous = slots.pointers[slot] {
                observed &+= Int(previous.load(as: UInt8.self))
                observed &+= Int(previous.load(fromByteOffset: byteCount - 1, as: UInt8.self))
                previous.deallocate()
            }
            let block = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
            let mark = UInt8(truncatingIfNeeded: allocation)
            block.storeBytes(of: mark, as: UInt8.self)
            block.storeBytes(of: mark &+ 1, toByteOffset: byteCount - 1, as: UInt8.self)
            slots.pointers[slot] = block
        }
        for slot in 0 ..< live {
            if let block = slots.pointers[slot] {
                observed &+= Int(block.load(as: UInt8.self))
                observed &+= Int(block.load(fromByteOffset: byteCount - 1, as: UInt8.self))
                block.deallocate()
                slots.pointers[slot] = nil
            }
        }
        return observed
    }

    public func digest(_ output: Int) -> UInt64 {
        UInt64(truncatingIfNeeded: output)
    }
}

/// Ring storage for live churn blocks, allocated during setup so the operation
/// makes no allocations besides the measured requests.
public final class ChurnSlots {
    let pointers: UnsafeMutableBufferPointer<UnsafeMutableRawPointer?>

    init(count: Int) {
        pointers = .allocate(capacity: count)
        pointers.initialize(repeating: nil)
    }

    deinit {
        for block in pointers {
            block?.deallocate()
        }
        pointers.deallocate()
    }
}
