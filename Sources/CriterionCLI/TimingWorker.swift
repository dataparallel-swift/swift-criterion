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
import Foundation

/// The deterministic description of a collection unit that parent and worker compare.
struct TimingUnitDescriptor: Codable, Equatable, Sendable {
    struct Member: Codable, Equatable, Sendable {
        let name: String
        let description: String?
        let comparisonKey: String?
        let workload: BenchmarkWorkload?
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
                comparisonKey: $0.comparisonKey,
                workload: $0.workload,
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

    var hasUnsupportedMember: Bool {
        members.contains { $0.unsupportedReason != nil }
    }
}

private struct WorkerRequest: Codable {
    let version: Int
    let manifest: [TimingUnitDescriptor]
    let unit: Int
    let member: Int?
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
        let members = request.member.map { [unit.members[$0]] } ?? unit.members
        guard benchmarks.count == members.count else {
            throw TimingWorkerError("worker result has an unexpected member count")
        }
        for (record, expected) in zip(benchmarks, members) {
            guard let result = record.result,
                  result.configuration == request.configuration,
                  result.identity == identity
            else {
                throw TimingWorkerError("worker measurement does not match its request or identity")
            }
            guard record.name == expected.name,
                  record.description == expected.description,
                  record.comparisonKey == expected.comparisonKey,
                  record.workload == expected.workload,
                  result.execution == expected.execution
            else {
                throw TimingWorkerError("worker result does not match requested member \(expected.name)")
            }
        }
        if request.member == nil, let expected = unit.comparison {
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

extension TimingCommand {
    static let workerFlag = "--criterion-timing-worker"

    static func worker(
        _ makeSuite: () throws -> BenchmarkSuite,
        arguments: [String],
        isolation: isolated (any Actor)?
    ) async throws {
        WorkerProcess.resetSignals()
        guard arguments.count == 2 else { throw TimingWorkerError("invalid internal timing worker invocation") }
        let requestURL = URL(fileURLWithPath: arguments[1])
        let request = try JSONDecoder().decode(WorkerRequest.self, from: Data(contentsOf: requestURL))
        do {
            let units = try makeSuite().collectionUnits
            guard request.version == 1,
                  units.indices.contains(request.unit),
                  units.map(TimingUnitDescriptor.init) == request.manifest
            else {
                throw TimingWorkerError("parent/worker timing manifest mismatch; definitions must be deterministic")
            }
            let unit = request.manifest[request.unit]
            let selection: BenchmarkSuite
            if let member = request.member {
                let definitions = units[request.unit].definitions
                guard unit.comparison != nil,
                      unit.hasUnsupportedMember,
                      definitions.indices.contains(member),
                      definitions[member].unsupportedReason == nil
                else {
                    throw TimingWorkerError("invalid timing worker member selection")
                }
                selection = try BenchmarkSuite(benchmarks: [definitions[member]])
            } else {
                guard !unit.hasUnsupportedMember else {
                    throw TimingWorkerError("invalid timing worker unit selection")
                }
                selection = try BenchmarkSuite(units: [units[request.unit]])
            }
            let result = try await BenchmarkRunner.runAsync(
                selection,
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
        executable: WorkerProcess.Executable,
        manifest: [TimingUnitDescriptor],
        selection: [Int],
        repetitions: Int,
        configuration: BenchmarkConfiguration,
        comparisonSeed: UInt64?,
        provenance: BenchmarkProvenance,
        progress: (BenchmarkProgressEvent) -> Void,
        isolation _: isolated (any Actor)?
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

        func collectUnit(_ unit: Int, pass: Int) async throws -> BenchmarkDocument {
            try Task.checkCancellation()
            let descriptor = manifest[unit]
            let repetition = repetitions > 1 ? ", pass \(pass + 1)/\(repetitions)" : ""
            progress(.started(name: repetitions > 1 ? "\(descriptor.name) [pass \(pass + 1)/\(repetitions)]" : descriptor.name))

            func launch(member: Int? = nil) async throws -> WorkerResult {
                let stem = member.map { "\(unit).\($0)" } ?? "\(unit)"
                let path = repetitions > 1 ? "\(pass).\(stem)" : stem
                let request = WorkerRequest(
                    version: 1,
                    manifest: manifest,
                    unit: unit,
                    member: member,
                    configuration: configuration,
                    comparisonSeed: comparisonSeed,
                    resultURL: directory.appendingPathComponent("\(path).result.json")
                )
                let result = try await WorkerProcess.exchange(
                    request,
                    as: WorkerResult.self,
                    executable: executable,
                    flag: workerFlag,
                    requestURL: directory.appendingPathComponent("\(path).request.json"),
                    resultURL: request.resultURL
                )
                try result.validate(against: request)
                return result
            }

            // Names the member whose worker failed when a unit launches several.
            var launching: Int?
            do {
                var records: [BenchmarkRecord] = []
                var timeline: [BenchmarkExecutionReference] = []
                var groups: [BenchmarkComparisonRecord] = []
                if descriptor.hasUnsupportedMember {
                    for (index, member) in descriptor.members.enumerated() {
                        if let reason = member.unsupportedReason {
                            try records.append(.init(
                                unsupported: member.name,
                                description: member.description,
                                comparisonKey: member.comparisonKey,
                                workload: member.workload,
                                reason: reason
                            ))
                        } else {
                            launching = index
                            let result = try await launch(member: index)
                            launching = nil
                            records += result.benchmarks
                            timeline += result.executionOrder
                        }
                    }
                    if let comparison = descriptor.comparison {
                        groups.append(.init(
                            name: descriptor.name,
                            description: comparison.description,
                            baselineID: records[0].id,
                            contenderIDs: records.dropFirst().map(\.id),
                            rounds: [],
                            ordering: .shuffledRoundsV1(seed: comparisonSeed ?? comparison.seed)
                        ))
                    }
                } else {
                    let result = try await launch()
                    records = result.benchmarks
                    timeline = result.executionOrder
                    groups = result.comparisons
                }

                // Validate each unit before display; the final document checks identities across units.
                let document = try BenchmarkDocument(
                    provenance: provenance,
                    processPolicy: .freshWorkers,
                    benchmarks: records,
                    executionOrder: timeline,
                    comparisons: groups
                )
                try Task.checkCancellation()
                if repetitions == 1 {
                    progress(.completed(
                        benchmarks: document.benchmarks,
                        comparison: document.comparisons.first,
                        estimates: document.comparisonEstimates
                    ))
                }
                return document
            } catch is CancellationError, WorkerProcess.Error.interrupted {
                throw CancellationError()
            } catch {
                let member = launching.map { ", member \($0 + 1)" } ?? ""
                throw TimingWorkerError("\(descriptor.name) [collection unit \(unit + 1)\(member)\(repetition)]: \(error)")
            }
        }

        var units = Array(repeating: [BenchmarkDocument](), count: selection.count)
        var order: [BenchmarkExecutionReference] = []
        // Keep the worker schedule independent of draws used for batch order.
        var random = BenchmarkRandom(seed: configuration.scheduleSeed ^ 0xD4EA_82C7_F59B_3E01)
        for pass in 0 ..< repetitions {
            var positions = Array(selection.indices)
            if repetitions > 1 {
                random.shuffle(&positions)
            }
            for position in positions {
                let unit = try await collectUnit(selection[position], pass: pass)
                units[position].append(unit)
                order += unit.executionOrder
            }
        }
        let collected = units.flatMap { $0 }
        let document = try BenchmarkDocument(
            provenance: provenance,
            processPolicy: .freshWorkers,
            benchmarks: collected.flatMap(\.benchmarks),
            executionOrder: order,
            comparisons: collected.flatMap(\.comparisons),
            repeatedUnits: repetitions > 1
                ? units.map { .init(repetitions: $0.map { $0.benchmarks.map(\.id) }) } : nil
        )
        try Task.checkCancellation()
        return document
    }
}
