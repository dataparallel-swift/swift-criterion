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

/// Explicit finite-difference steps of the 2D heat equation on a square grid
/// with fixed boundary values.
///
/// Both variants call the same non-inlined step function, so they perform
/// identical arithmetic in the same order and produce bit-identical grids. The
/// reused variant ping-pongs between two buffers allocated during setup; the
/// allocated variant builds a new array for every step, as value-semantic code
/// often does.
public struct HeatStencil: FidelityKernel {
    public enum Buffers: String, Sendable {
        case reused
        case allocated
    }

    public let size: Int
    public let buffers: Buffers

    public init(size: Int, buffers: Buffers) {
        self.size = size
        self.buffers = buffers
    }

    public var steps: Int {
        size <= 64 ? 20 : 8
    }

    public var name: String {
        "heat/\(buffers.rawValue)-\(size)"
    }

    public var fixedOperations: Int {
        size <= 64 ? 1000 : 150
    }

    public var expectedAllocations: Int? {
        switch buffers {
        case .reused: 0
        case .allocated: steps
        }
    }

    public var expectedRequestedBytes: Int? {
        switch buffers {
        case .reused: 0
        // Swift's contiguous array storage header is 32 bytes on 64-bit targets.
        case .allocated: steps * (32 + size * size * MemoryLayout<Double>.stride)
        }
    }

    public func makeInput() -> HeatField {
        HeatField(size: size)
    }

    @inline(never)
    public func run(_ input: HeatField) -> Double {
        switch buffers {
        case .reused: runReused(input)
        case .allocated: runAllocated(input)
        }
    }

    public func digest(_ output: Double) -> UInt64 {
        output.bitPattern
    }

    private func runReused(_ field: HeatField) -> Double {
        field.initial.withUnsafeBufferPointer { initial in
            heatStep(from: initial, into: field.first, size: size)
            var source = field.first
            var target = field.second
            for _ in 1 ..< steps {
                heatStep(from: UnsafeBufferPointer(source), into: target, size: size)
                swap(&source, &target)
            }
            return heatChecksum(UnsafeBufferPointer(source))
        }
    }

    private func runAllocated(_ field: HeatField) -> Double {
        let count = size * size
        var current = field.initial
        for _ in 0 ..< steps {
            let previous = current
            current = [Double](unsafeUninitializedCapacity: count) { target, initialized in
                previous.withUnsafeBufferPointer { source in
                    heatStep(from: source, into: target, size: size)
                }
                initialized = count
            }
        }
        return current.withUnsafeBufferPointer(heatChecksum)
    }
}

/// The initial grid and the scratch buffers used by the reused variant.
public final class HeatField {
    public let size: Int
    public let initial: [Double]
    let first: UnsafeMutableBufferPointer<Double>
    let second: UnsafeMutableBufferPointer<Double>

    init(size: Int) {
        let count = size * size
        var initial = [Double](repeating: 0, count: count)
        for column in 0 ..< size {
            initial[column] = 1
        }
        for row in 1 ..< size {
            initial[row * size] = 0.5
        }

        self.size = size
        self.initial = initial
        self.first = .allocate(capacity: count)
        self.first.initialize(repeating: 0)
        self.second = .allocate(capacity: count)
        self.second.initialize(repeating: 0)
    }

    deinit {
        first.deallocate()
        second.deallocate()
    }
}

private let diffusivity = 0.2

@inline(never)
func heatStep(
    from source: UnsafeBufferPointer<Double>,
    into target: UnsafeMutableBufferPointer<Double>,
    size: Int
) {
    let last = (size - 1) * size
    for column in 0 ..< size {
        target[column] = source[column]
        target[last + column] = source[last + column]
    }
    for row in 1 ..< size - 1 {
        let base = row * size
        target[base] = source[base]
        target[base + size - 1] = source[base + size - 1]
        for column in 1 ..< size - 1 {
            let index = base + column
            let centre = source[index]
            let neighbours = source[index - 1] + source[index + 1] + source[index - size] + source[index + size]
            target[index] = centre + diffusivity * (neighbours - 4 * centre)
        }
    }
}

@inline(never)
func heatChecksum(_ grid: UnsafeBufferPointer<Double>) -> Double {
    var sum = 0.0
    for value in grid {
        sum += value
    }
    return sum
}
