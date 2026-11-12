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

import CProbe

/// These are experiment APIs, deliberately outside the package's public targets.
@inlinable
@inline(__always)
public func observe(_ value: borrowing some Any) {
    withUnsafePointer(to: value) { criterion_probe_observe($0) }
}

/// Match the source harness's generic (not existential) noninlined sink.
@inline(never)
public func sourceObserve(_ value: borrowing some Any) {
    withUnsafePointer(to: value) { criterion_probe_external_observe($0) }
}

@inlinable
@inline(__always)
public func runBatch<Input>(
    _ input: Input,
    count: Int,
    operation: (Input) -> some Any
) {
    withUnsafePointer(to: input) { storage in
        for _ in 0 ..< count {
            let pointer = criterion_probe_input(storage).assumingMemoryBound(to: Input.self)
            let output = operation(pointer.pointee)
            observe(output)
        }
    }
}

/// Erase the entire batch, rather than the operation called on each iteration.
public struct RegisteredCase {
    public let batch: (Int) -> Void

    @inlinable
    public init(batch: @escaping (Int) -> Void) {
        self.batch = batch
    }

    @inlinable
    @inline(__always)
    public init<Input>(_ input: Input, operation: @escaping (Input) -> some Any) {
        batch = { count in runBatch(input, count: count, operation: operation) }
    }
}

public protocol Workload {
    associatedtype Input
    associatedtype Output
    func callAsFunction(_ input: Input) -> Output
}

public extension RegisteredCase {
    @inlinable
    init<W: Workload>(_ input: W.Input, workload: W) {
        batch = { count in runBatch(input, count: count, operation: workload.callAsFunction) }
    }
}

/// Deliberately bad control: erase each input/output and dispatch each operation.
public struct ErasedOperation {
    public let input: Any
    public let operation: (Any) -> Any

    @inlinable
    public init<Input>(_ input: Input, operation: @escaping (Input) -> some Any) {
        self.input = input
        self.operation = { operation($0 as! Input) }
    }

    @inline(never)
    public func run(_ count: Int) {
        // Passing (Any) -> Any to the generic runBatch crashes Swift 6.3.3
        // during SILGen reabstraction. Keep this negative control explicit.
        for _ in 0 ..< count {
            let output = operation(input)
            observe(output)
        }
    }
}

/// SE-0461's caller-isolation default, with an explicit isolated parameter so
/// non-Sendable inputs can remain on the caller's actor. No Task per operation.
@inlinable
public func runAsyncBatch<Input>(
    _ input: Input,
    count: Int,
    isolation _: isolated (any Actor)? = #isolation,
    operation: nonisolated(nonsending) (Input) async throws -> some Any
) async rethrows {
    for _ in 0 ..< count {
        // A pointer must never be carried across a suspension. Load the value
        // during the synchronous borrow, then pass the owned value to await.
        let opaque = withUnsafePointer(to: input) {
            criterion_probe_input($0).assumingMemoryBound(to: Input.self).pointee
        }
        let output = try await operation(opaque)
        observe(output)
    }
}

public struct AsyncRegisteredCase {
    public let batch: nonisolated(nonsending) (Int) async throws -> Void

    @inlinable
    public init<Input>(
        _ input: Input,
        operation: nonisolated(nonsending) @escaping (Input) async throws -> some Any
    ) {
        batch = { count in try await runAsyncBatch(input, count: count, operation: operation) }
    }
}
