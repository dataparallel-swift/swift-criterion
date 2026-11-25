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

/// Builds particle neighbor lists, trading allocation against recomputation.
///
/// Each particle tests a fixed set of candidates with a deterministic hash
/// whose cost grows with `cost`. The nested layout appends accepted
/// neighbors to one growing array per particle, so it allocates several times
/// per particle. The compressed layout runs the tests twice, once to count and
/// once to fill two flat arrays, so it allocates twice in total. Sweeping
/// `cost` moves the point at which recomputing beats allocating; a harness
/// that changes allocation cost moves that crossover.
public struct NeighborLists: FidelityKernel {
    public enum Layout: String, Sendable {
        case nested
        case compressed
    }

    public static let costs = [
        0,
        1,
        2,
        3,
        4,
    ]
    public static let particleCount = 4096
    public static let candidatesPerParticle = 16

    public let cost: Int
    public let layout: Layout

    public init(cost: Int, layout: Layout) {
        self.cost = cost
        self.layout = layout
    }

    public var name: String {
        "neighbors/\(layout.rawValue)-cost-\(cost)"
    }

    public var fixedOperations: Int {
        200
    }

    public func makeInput() -> Int {
        Self.particleCount
    }

    @inline(never)
    public func run(_ count: Int) -> Int {
        switch layout {
        case .nested: nested(count)
        case .compressed: compressed(count)
        }
    }

    public func digest(_ output: Int) -> UInt64 {
        UInt64(truncatingIfNeeded: output)
    }

    private func nested(_ count: Int) -> Int {
        var lists: [[Int32]] = []
        lists.reserveCapacity(count)
        for particle in 0 ..< count {
            var list: [Int32] = []
            for slot in 0 ..< Self.candidatesPerParticle {
                let candidate = neighborCandidate(particle, slot, count)
                if isNeighbor(particle, candidate, cost) {
                    list.append(Int32(candidate))
                }
            }
            lists.append(list)
        }

        var checksum = 0
        for (particle, list) in lists.enumerated() {
            checksum &+= particle &* list.count
            for neighbor in list {
                checksum &+= Int(neighbor)
            }
        }
        return checksum
    }

    private func compressed(_ count: Int) -> Int {
        var offsets = [Int32](repeating: 0, count: count + 1)
        for particle in 0 ..< count {
            var accepted: Int32 = 0
            for slot in 0 ..< Self.candidatesPerParticle
                where isNeighbor(particle, neighborCandidate(particle, slot, count), cost)
            {
                accepted += 1
            }
            offsets[particle + 1] = offsets[particle] + accepted
        }
        var neighbors = [Int32](repeating: 0, count: Int(offsets[count]))
        for particle in 0 ..< count {
            var next = Int(offsets[particle])
            for slot in 0 ..< Self.candidatesPerParticle {
                let candidate = neighborCandidate(particle, slot, count)
                if isNeighbor(particle, candidate, cost) {
                    neighbors[next] = Int32(candidate)
                    next += 1
                }
            }
        }

        var checksum = 0
        for particle in 0 ..< count {
            let start = Int(offsets[particle])
            let end = Int(offsets[particle + 1])
            checksum &+= particle &* (end - start)
            for index in start ..< end {
                checksum &+= Int(neighbors[index])
            }
        }
        return checksum
    }
}

@inline(__always)
func neighborCandidate(_ particle: Int, _ slot: Int, _ count: Int) -> Int {
    (particle &* 2_654_435_761 &+ slot &* 40503 &+ 17) & (count - 1)
}

/// Accepts about half of the candidates after `rounds` dependent mixing steps.
@inline(__always)
func isNeighbor(_ particle: Int, _ candidate: Int, _ rounds: Int) -> Bool {
    var state = UInt64(truncatingIfNeeded: particle &* 31 &+ candidate)
    for _ in 0 ..< rounds {
        state &+= 0x9E37_79B9_7F4A_7C15
        state = (state ^ (state >> 30)) &* 0xBF58_476D_1CE4_E5B9
        state = (state ^ (state >> 27)) &* 0x94D0_49BB_1331_11EB
        state ^= state >> 31
    }
    return state & 1 == 0
}
