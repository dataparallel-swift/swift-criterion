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

/// SplitMix64 with rejection sampling: modulo alone biases bounded draws, and
/// the low bits of the source engine's LCG cycle poorly for power-of-two bounds.
/// Recurrence: Sebastiano Vigna (2015), public domain,
/// https://prng.di.unimi.it/splitmix64.c (see docs/EXTRACTION.md).
package struct BenchmarkRandom {
    var state: UInt64

    package init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func index(upperBound: Int) -> Int {
        let bound = UInt64(upperBound)
        let threshold = (0 &- bound) % bound
        var value = next()
        while value < threshold {
            value = next()
        }
        return Int(value % bound)
    }

    package mutating func shuffle(_ values: inout [some Any]) {
        guard values.count > 1 else { return }
        for index in stride(from: values.count - 1, through: 1, by: -1) {
            values.swapAt(index, self.index(upperBound: index + 1))
        }
    }
}
