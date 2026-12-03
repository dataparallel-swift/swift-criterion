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

private struct WorkerRequest: Codable {
    let version: Int
    let manifest: [TimingUnitDescriptor]
    let unit: Int
    let member: Int?
    let configuration: BenchmarkConfiguration
    let comparisonSeed: UInt64?
    let observeEnvironment: Bool
    let resultURL: URL
}

private struct WorkerResult: Codable {
    let identity: BenchmarkRunIdentity
    let benchmarks: [BenchmarkRecord]
    let executionOrder: [BenchmarkExecutionReference]
    let comparisons: [BenchmarkComparisonRecord]
    let environment: TimingEnvironment?

    init(_ suite: BenchmarkSuiteResult, environment: TimingEnvironment?) {
        identity = suite.identity
        benchmarks = suite.benchmarks
        executionOrder = suite.executionOrder
        comparisons = suite.comparisons
        self.environment = environment
    }

    func validate(against request: WorkerRequest) throws {
        guard request.observeEnvironment == (environment != nil),
              environment == nil || environment?.identity == identity
        else { throw TimingWorkerError("worker environment observation does not match request or identity") }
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
            guard expected.matches(record) else {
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
                  comparison.ordering == (request.comparisonSeed.map(BenchmarkComparisonOrdering.shuffledRoundsV1)
                      ?? expected.ordering)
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

struct TimingCollectionFailed: Error {
    let recovery: BenchmarkTimingRecovery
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
            let before = request.observeEnvironment ? TimingEnvironmentProbe.snapshot() : nil
            let result = try await BenchmarkRunner.runAsync(
                selection,
                configuration: request.configuration,
                comparisonSeed: request.comparisonSeed,
                isolation: isolation
            )
            let environment = before.map {
                TimingEnvironment(identity: result.identity, before: $0, after: TimingEnvironmentProbe.snapshot())
            }
            try JSONEncoder().encode(WorkerResult(result, environment: environment))
                .write(to: request.resultURL, options: .withoutOverwriting)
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
        observeEnvironment: Bool,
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

        let orderingOverride = comparisonSeed.map(BenchmarkComparisonOrdering.shuffledRoundsV1)
        func location(_ visit: TimingUnitVisit, member: Int? = nil) -> String {
            let name = manifest[visit.unit - 1].name
            let member = member.map { ", member \($0 + 1)" } ?? ""
            let pass = repetitions > 1 ? ", pass \(visit.pass)/\(repetitions)" : ""
            return "\(name) [collection unit \(visit.unit)\(member)\(pass)]"
        }

        func validateExecutable(at visit: TimingUnitVisit) throws {
            do {
                try executable.validate()
            } catch {
                throw TimingWorkerError("\(location(visit)): \(error)")
            }
        }

        func collectUnit(_ visit: TimingUnitVisit) async throws -> BenchmarkDocument {
            try Task.checkCancellation()
            let unit = visit.unit - 1
            let pass = visit.pass
            let descriptor = manifest[unit]
            progress(.started(name: repetitions > 1 ? "\(descriptor.name) [pass \(pass)/\(repetitions)]" : descriptor.name))

            func launch(member: Int? = nil) async throws -> WorkerResult {
                let stem = member.map { "\(unit).\($0)" } ?? "\(unit)"
                let path = repetitions > 1 ? "\(pass - 1).\(stem)" : stem
                let request = WorkerRequest(
                    version: 1,
                    manifest: manifest,
                    unit: unit,
                    member: member,
                    configuration: configuration,
                    comparisonSeed: comparisonSeed,
                    observeEnvironment: observeEnvironment,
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
                var environment: [TimingEnvironment] = []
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
                            if let observation = result.environment { environment.append(observation) }
                        }
                    }
                    if let comparison = descriptor.comparison {
                        groups.append(.init(
                            name: descriptor.name,
                            description: comparison.description,
                            baselineID: records[0].id,
                            contenderIDs: records.dropFirst().map(\.id),
                            rounds: [],
                            ordering: orderingOverride ?? comparison.ordering
                        ))
                    }
                } else {
                    let result = try await launch()
                    records = result.benchmarks
                    timeline = result.executionOrder
                    groups = result.comparisons
                    if let observation = result.environment { environment.append(observation) }
                }

                // Validate each unit before display; the final document checks identities across units.
                let document = try BenchmarkDocument(
                    provenance: provenance,
                    processPolicy: .freshWorkers,
                    benchmarks: records,
                    executionOrder: timeline,
                    comparisons: groups,
                    timingEnvironment: observeEnvironment ? environment : nil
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
            } catch let error as WorkerProcess.ExecutableChanged {
                throw error
            } catch {
                throw TimingWorkerError("\(location(visit, member: launching)): \(error)")
            }
        }

        let selected = selection.map { $0 + 1 }
        var schedule = TimingWorkerSchedule(
            selection: selected, repetitions: repetitions, scheduleSeed: configuration.scheduleSeed
        )
        var completed: [(visit: TimingUnitVisit, document: BenchmarkDocument)] = []
        func buildRecovery(
            failure: BenchmarkTimingRecovery.Failure?,
            interruption: BenchmarkTimingRecovery.Interruption?
        ) throws -> BenchmarkTimingRecovery {
            let collected = completed.map(\.document)
            let evidence = try BenchmarkDocument(
                provenance: provenance,
                processPolicy: .freshWorkers,
                benchmarks: collected.flatMap(\.benchmarks),
                executionOrder: collected.flatMap(\.executionOrder),
                comparisons: collected.flatMap(\.comparisons),
                timingEnvironment: observeEnvironment ? collected.flatMap { $0.timingEnvironment ?? [] } : nil
            )
            return try BenchmarkTimingRecovery(
                selected: selected.map { .init(unit: $0, descriptor: manifest[$0 - 1]) },
                workerRepetitions: repetitions,
                configuration: configuration,
                comparisonOrderingOverride: orderingOverride,
                completed: completed.map { .init(visit: $0.visit, members: $0.document.benchmarks.map(\.id)) },
                failure: failure,
                interruption: interruption,
                evidence: evidence
            )
        }

        func stop(
            at visit: TimingUnitVisit,
            failure: BenchmarkTimingRecovery.Failure? = nil,
            interruption: BenchmarkTimingRecovery.Interruption? = nil
        ) throws -> Never {
            try validateExecutable(at: visit)
            let recovery = Swift.Result { try buildRecovery(failure: failure, interruption: interruption) }
            try validateExecutable(at: visit)
            if interruption == nil {
                try Task.checkCancellation()
            }
            switch recovery {
            case let .success(document):
                throw TimingCollectionFailed(recovery: document)
            case let .failure(assemblyError):
                let message = failure?.message ?? "interrupted"
                throw TimingWorkerError("\(message)\nerror: timing recovery could not be assembled: \(assemblyError)")
            }
        }

        var next = schedule.next()
        do {
            while let visit = next {
                do {
                    let document = try await collectUnit(visit)
                    completed.append((visit, document))
                    next = schedule.next()
                } catch let error as TimingWorkerError where !completed.isEmpty {
                    try stop(at: visit, failure: .init(visit: visit, message: error.description))
                }
            }
            try Task.checkCancellation()
            let byUnit = Dictionary(grouping: completed, by: \.visit.unit)
            let units = selected.map { byUnit[$0]!.map(\.document) }
            let collected = units.flatMap { $0 }
            let document = try BenchmarkDocument(
                provenance: provenance,
                processPolicy: .freshWorkers,
                benchmarks: collected.flatMap(\.benchmarks),
                executionOrder: completed.flatMap(\.document.executionOrder),
                comparisons: collected.flatMap(\.comparisons),
                repeatedUnits: repetitions > 1
                    ? units.map { .init(repetitions: $0.map { $0.benchmarks.map(\.id) }) } : nil,
                timingEnvironment: observeEnvironment ? completed.flatMap { $0.document.timingEnvironment ?? [] } : nil
            )
            try executable.validate()
            try Task.checkCancellation()
            return document
        } catch is CancellationError {
            guard let last = completed.last else { throw CancellationError() }
            try stop(at: next ?? last.visit, interruption: .init(nextVisit: next))
        } catch let error as WorkerProcess.ExecutableChanged {
            let visit = next ?? completed.last!.visit
            throw TimingWorkerError("\(location(visit)): \(error)")
        }
    }
}
