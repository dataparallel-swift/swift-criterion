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

import CCriterionSupport
import Dispatch
import Foundation

@usableFromInline
enum AsyncOperationLoop {
    /// Inherit the runtime caller executor directly. Swift 6.2 can evaluate
    /// #isolation as nil inside the nonsending callbacks that invoke this loop.
    @inlinable
    nonisolated(nonsending) static func repeatOperations<Input, Failure: Error>(
        _ input: Input,
        iterations: Int,
        operation: nonisolated(nonsending) (Input) async throws(Failure) -> some Any
    ) async throws(Failure) {
        for _ in 0 ..< iterations {
            // The identical-address C contract preserves binding/alignment.
            // Load an owned value while the synchronous borrow is active;
            // neither this pointer nor a borrow of output crosses suspension.
            let opaque = withUnsafePointer(to: input) {
                criterion_opaque_input($0).assumingMemoryBound(to: Input.self).pointee
            }
            let output = try await operation(opaque)
            withUnsafePointer(to: output) { criterion_observe($0) }
        }
    }

    @inlinable
    nonisolated(nonsending) static func timed<Input, Failure: Error>(
        _ input: Input,
        iterations: Int,
        operation: nonisolated(nonsending) (Input) async throws(Failure) -> some Any
    ) async throws -> BatchObservation {
        let start = DispatchTime.now().uptimeNanoseconds
        try await repeatOperations(input, iterations: iterations, operation: operation)
        let end = DispatchTime.now().uptimeNanoseconds
        guard end >= start else { throw BenchmarkError.clockWentBackwards }
        return try BatchObservation(iterations: iterations, elapsedNanoseconds: end - start)
    }
}

extension MeasurementEngine {
    static func collectAsync(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        comparisonKey: String? = nil,
        workload: BenchmarkWorkload? = nil,
        identity: BenchmarkRunIdentity = .init(),
        configuration: BenchmarkConfiguration,
        isolation: isolated (any Actor)? = #isolation,
        warmup: nonisolated(nonsending) (Int) async throws -> Void,
        batch: nonisolated(nonsending) (Int) async throws -> BatchObservation
    ) async throws -> BenchmarkResult {
        let calibration = try await prepareAsync(
            name,
            configuration: configuration,
            isolation: isolation,
            warmup: warmup,
            batch: batch
        )
        var collection = try MeasurementCollection(configuration: configuration, calibration: calibration)
        let firstBatch = FirstBatchObservation.current()
        for iterations in collection.iterations {
            let sample = try await performAsync(name, .measurement, isolation: isolation) {
                try await batch(iterations)
            }
            collection.samples.append(sample)
        }

        return try collection.finish(
            id: id,
            name: name,
            description: description,
            comparisonKey: comparisonKey,
            workload: workload,
            identity: identity,
            execution: .asynchronous,
            firstBatch: firstBatch
        )
    }

    static func prepareAsync(
        _ name: String,
        configuration: BenchmarkConfiguration,
        isolation: isolated (any Actor)?,
        warmup: nonisolated(nonsending) (Int) async throws -> Void,
        batch: nonisolated(nonsending) (Int) async throws -> BatchObservation
    ) async throws -> CalibrationRecord {
        if configuration.warmupIterations > 0 {
            try await performAsync(name, .warmup, isolation: isolation) {
                try await warmup(configuration.warmupIterations)
            }
        }
        return try await performAsync(name, .calibration, isolation: isolation) {
            try await calibrateAsync(configuration: configuration, isolation: isolation, batch: batch)
        }
    }

    static func calibrateAsync(
        configuration: BenchmarkConfiguration,
        isolation _: isolated (any Actor)? = #isolation,
        batch: nonisolated(nonsending) (Int) async throws -> BatchObservation
    ) async throws -> CalibrationRecord {
        var state = CalibrationState(configuration)
        while true {
            try Task.checkCancellation()
            let sample = try await batch(state.iterations)
            if let record = try state.record(sample) {
                return record
            }
        }
    }

    static func performAsync<T>(
        _ name: String,
        _ phase: BenchmarkPhase,
        isolation _: isolated (any Actor)? = #isolation,
        _ body: nonisolated(nonsending) () async throws -> T
    ) async throws -> T {
        do {
            try Task.checkCancellation()
            let result = try await body()
            try Task.checkCancellation()
            return result
        } catch {
            throw BenchmarkExecutionError(benchmark: name, phase: phase, underlying: error)
        }
    }
}
