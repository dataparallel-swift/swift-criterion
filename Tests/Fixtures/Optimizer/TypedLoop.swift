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

/// Compiled alongside Criterion's actual sources to inspect the internal typed
/// repetition helper independently of the host timer/error-context boundary.
public enum LoopFailure: Error { case rejected(UInt64) }

@_silgen_name("core_typed_repeat")
public func coreTypedRepeat(_ input: UInt64, _ iterations: Int) throws(LoopFailure) {
    try OperationLoop.repeatOperations(input, iterations: iterations) { (value: UInt64) throws(LoopFailure) -> UInt64 in
        if value & (1 << 63) != 0 {
            throw .rejected(value)
        }
        let mixed = value &* 0x9E37_79B9_7F4A_7C15
        return mixed ^ (mixed >> 17)
    }
}

@_silgen_name("native_typed_repeat")
public nonisolated(nonsending) func nativeTypedRepeat(_ input: UInt64, _ iterations: Int) async throws(LoopFailure) {
    try await AsyncOperationLoop.repeatOperations(
        input,
        iterations: iterations
    ) { (value: UInt64) async throws(LoopFailure) -> UInt64 in
        await Task.yield()
        if value & (1 << 63) != 0 {
            throw .rejected(value)
        }
        let mixed = value &* 0x9E37_79B9_7F4A_7C15
        return mixed ^ (mixed >> 17)
    }
}
