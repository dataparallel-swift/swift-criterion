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

import Criterion
import CriterionCommandSupport
import Foundation

/// The deterministic description of a collection unit that parent and worker compare.
struct TimingUnitDescriptor: Codable, Equatable, Sendable {
    struct Member: Codable, Equatable, Sendable {
        let name: String
        let description: String?
        let execution: BenchmarkExecution?
        let unsupportedReason: String?
    }

    struct Comparison: Codable, Equatable, Sendable {
        let description: String?
        let seed: UInt64
    }

    let name: String
    let members: [Member]
    let comparison: Comparison?

    init(_ unit: BenchmarkCollectionUnit) {
        name = unit.name
        members = unit.definitions.map {
            Member(
                name: $0.name,
                description: $0.description,
                execution: $0.execution,
                unsupportedReason: $0.unsupportedReason
            )
        }
        if case let .comparison(comparison) = unit {
            self.comparison = .init(description: comparison.description, seed: comparison.orderSeed)
        } else {
            comparison = nil
        }
    }

    /// No member has setup or measurement, so collection needs no worker.
    var isUnsupported: Bool {
        members.allSatisfy { $0.unsupportedReason != nil }
    }
}

private struct WorkerRequest: Codable {
    let version: Int
    let manifest: [TimingUnitDescriptor]
    let unit: Int
    let configuration: BenchmarkConfiguration
    let comparisonSeed: UInt64?
    let resultURL: URL
}

private struct WorkerResult: Codable {
    let identity: BenchmarkRunIdentity
    let benchmarks: [BenchmarkRecord]
    let executionOrder: [BenchmarkExecutionReference]
    let comparisons: [BenchmarkComparisonRecord]

    init(_ suite: BenchmarkSuiteResult) {
        identity = suite.identity
        benchmarks = suite.benchmarks
        executionOrder = suite.executionOrder
        comparisons = suite.comparisons
    }

    func validate(against request: WorkerRequest) throws {
        let unit = request.manifest[request.unit]
        guard benchmarks.count == unit.members.count else {
            throw TimingWorkerError("worker result has an unexpected member count")
        }
        for (record, expected) in zip(benchmarks, unit.members) {
            let actual: TimingUnitDescriptor.Member
            switch record.outcome {
            case let .measured(result):
                guard result.configuration == request.configuration,
                      result.identity == identity
                else {
                    throw TimingWorkerError("worker measurement does not match its request or identity")
                }
                actual = .init(
                    name: record.name,
                    description: record.description,
                    execution: result.execution,
                    unsupportedReason: nil
                )
            case let .unsupported(reason):
                actual = .init(
                    name: record.name,
                    description: record.description,
                    execution: nil,
                    unsupportedReason: reason
                )
            }
            guard actual == expected else {
                throw TimingWorkerError("worker result does not match requested member \(expected.name)")
            }
        }
        if let expected = unit.comparison {
            guard comparisons.count == 1,
                  let comparison = comparisons.first,
                  comparison.name == unit.name,
                  comparison.description == expected.description,
                  comparison.baselineID == benchmarks.first?.id,
                  comparison.contenderIDs == benchmarks.dropFirst().map(\.id),
                  comparison.ordering == .shuffledRoundsV1(seed: request.comparisonSeed ?? expected.seed)
            else {
                throw TimingWorkerError("worker comparison does not match its request")
            }
        } else if !comparisons.isEmpty {
            throw TimingWorkerError("independent worker returned a comparison")
        }
    }
}

struct TimingWorkerError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) {
        self.description = description
    }
}

extension BenchmarkCommand {
    static let workerFlag = "--criterion-timing-worker"

    static func worker(
        _ suite: BenchmarkSuite,
        arguments: [String],
        isolation: isolated (any Actor)?
    ) async throws {
        WorkerProcess.resetSignals()
        guard arguments.count == 2 else { throw TimingWorkerError("invalid internal timing worker invocation") }
        let requestURL = URL(fileURLWithPath: arguments[1])
        let request = try JSONDecoder().decode(WorkerRequest.self, from: Data(contentsOf: requestURL))
        do {
            let units = suite.collectionUnits
            guard request.version == 1,
                  units.indices.contains(request.unit),
                  units.map(TimingUnitDescriptor.init) == request.manifest
            else {
                throw TimingWorkerError("parent/worker timing manifest mismatch; definitions must be deterministic")
            }
            let result = try await BenchmarkRunner.runAsync(
                BenchmarkSuite(units: [units[request.unit]]),
                configuration: request.configuration,
                comparisonSeed: request.comparisonSeed,
                isolation: isolation
            )
            try JSONEncoder().encode(WorkerResult(result)).write(to: request.resultURL, options: .withoutOverwriting)
        } catch {
            if WorkerProcess.recordFailure(error, resultURL: request.resultURL) {
                exit(1)
            }
            throw error
        }
    }

    static func collectInWorkers(
        executable: URL,
        units: [BenchmarkCollectionUnit],
        manifest: [TimingUnitDescriptor],
        selection: [Int],
        configuration: BenchmarkConfiguration,
        comparisonSeed: UInt64?,
        provenance: BenchmarkProvenance,
        progress: (BenchmarkProgressEvent) -> Void,
        isolation: isolated (any Actor)?
    ) async throws -> BenchmarkDocument {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-timing-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        var benchmarks: [BenchmarkRecord] = []
        var order: [BenchmarkExecutionReference] = []
        var comparisons: [BenchmarkComparisonRecord] = []
        for unit in selection {
            try Task.checkCancellation()
            let name = manifest[unit].name
            progress(.started(name: name))
            let request = WorkerRequest(
                version: 1,
                manifest: manifest,
                unit: unit,
                configuration: configuration,
                comparisonSeed: comparisonSeed,
                resultURL: directory.appendingPathComponent("\(unit).result.json")
            )
            do {
                let result: WorkerResult = if manifest[unit].isUnsupported {
                    try await WorkerResult(BenchmarkRunner.runAsync(
                        BenchmarkSuite(units: [units[unit]]),
                        configuration: configuration,
                        comparisonSeed: comparisonSeed,
                        isolation: isolation
                    ))
                } else {
                    try await WorkerProcess.exchange(
                        request,
                        as: WorkerResult.self,
                        executable: executable,
                        flag: workerFlag,
                        requestURL: directory.appendingPathComponent("\(unit).request.json"),
                        resultURL: request.resultURL
                    )
                }
                try result.validate(against: request)

                // Validate each unit before display; the final document checks identities across units.
                let document = try BenchmarkDocument(
                    provenance: provenance,
                    processPolicy: .freshWorkers,
                    benchmarks: result.benchmarks,
                    executionOrder: result.executionOrder,
                    comparisons: result.comparisons
                )
                try Task.checkCancellation()
                benchmarks += document.benchmarks
                order += document.executionOrder
                comparisons += document.comparisons
                progress(.completed(
                    benchmarks: document.benchmarks,
                    comparison: document.comparisons.first,
                    estimates: document.comparisonEstimates
                ))
            } catch is CancellationError, WorkerProcess.Error.interrupted {
                throw CancellationError()
            } catch {
                throw TimingWorkerError("\(name) [collection unit \(unit + 1)]: \(error)")
            }
        }
        let document = try BenchmarkDocument(
            provenance: provenance,
            processPolicy: .freshWorkers,
            benchmarks: benchmarks,
            executionOrder: order,
            comparisons: comparisons
        )
        try Task.checkCancellation()
        return document
    }
}
