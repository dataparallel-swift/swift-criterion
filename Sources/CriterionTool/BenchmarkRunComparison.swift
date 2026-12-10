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

/// An unpaired comparison derived from two saved timing runs.
struct BenchmarkRunComparison: Sendable {
    /// A recorded difference or missing item of compatibility evidence.
    struct Notice: Sendable, Equatable {
        /// The field being compared.
        let field: String
        /// The baseline evidence.
        let baseline: String
        /// The candidate evidence.
        let candidate: String
        /// Whether the evidence warrants caution when interpreting the ratio.
        let isWarning: Bool
        /// A difference or missing requirement that prevents a gate verdict.
        let blocksGate: Bool

        init(field: String, baseline: String, candidate: String, isWarning: Bool, blocksGate: Bool = false) {
            self.field = field
            self.baseline = baseline
            self.candidate = candidate
            self.isWarning = isWarning
            self.blocksGate = blocksGate
        }

        /// Known values only produce a notice when they differ, so equal sides are
        /// the same unknown in both runs.
        var text: String {
            baseline == candidate ? "\(field): \(baseline) in both runs" : "\(field): \(baseline) → \(candidate)"
        }
    }

    /// One saved-run match, including cases with ambiguous or missing occurrences.
    struct Row: Sendable, Equatable {
        /// Display name or rename, with the comparison key when supplied.
        let name: String
        /// The baseline time per operation when available.
        let baselineNanoseconds: Double?
        /// The candidate time per operation when available.
        let candidateNanoseconds: Double?
        /// Baseline time divided by candidate time, when both are positive.
        let ratio: Double?
        /// Approximate 95% interval based on batches or workers as described in the row.
        let interval: ClosedRange<Double>?
        /// The reason the ratio or interval is unavailable, when applicable.
        let status: String?
        /// Workload, execution, collection and diagnostic evidence affecting the comparison.
        let notices: [Notice]
        /// Each run's own interval, which sets the display precision of its time.
        let baselineInterval: ClosedRange<Double>?
        let candidateInterval: ClosedRange<Double>?
        let workerLevel: Bool
        let gateExclusion: GateVerdict.SkipReason?
    }

    /// Rows ordered by label. Duplicate matching identities produce an ambiguous row.
    let rows: [Row]
    /// Differences and unknowns in the recorded run environments.
    let notices: [Notice]
    let missingEnvironmentObservation: Notice?
    let missingToolchainBuildStamp: MissingToolchainBuildStamp?

    /// Compares unique keys or qualified names from distinct validated timing runs.
    /// Environment differences produce notices, so intentional changes such as
    /// a compiler upgrade can be compared directly.
    /// - Throws: If both documents identify the same run or use different methods.
    init(baseline: BenchmarkDocument, candidate: BenchmarkDocument, timingGate: Bool = false) throws {
        guard baseline.method == candidate.method else {
            throw BenchmarkPlotError("timing measurement methods differ")
        }
        guard baseline.provenance.identity.runID != candidate.provenance.identity.runID else {
            throw BenchmarkPlotError(
                "baseline and candidate identify the same timing run; provide two separately collected files"
            )
        }

        let baselineEnvironment = baseline.timingEnvironment ?? []
        let candidateEnvironment = candidate.timingEnvironment ?? []
        missingEnvironmentObservation = if baselineEnvironment.isEmpty || candidateEnvironment.isEmpty {
            .init(
                field: "Timing environment",
                baseline: baselineEnvironment.isEmpty ? "unrecorded" : "recorded",
                candidate: candidateEnvironment.isEmpty ? "unrecorded" : "recorded",
                isWarning: true
            )
        } else {
            nil
        }
        let runEnvironment = Self.environmentNotices(baselineEnvironment, candidateEnvironment, sharedOnly: true)
        let sharedFields = Set(runEnvironment.map(\.field))
        let baselineByWorker = Dictionary(uniqueKeysWithValues: baselineEnvironment.map { ($0.identity, $0) })
        let candidateByWorker = Dictionary(uniqueKeysWithValues: candidateEnvironment.map { ($0.identity, $0) })
        rows = savedRunMatches(
            baseline.timingPlacements, candidate.timingPlacements, name: \.first.name, key: \.first.comparisonKey
        ).map { match in
            Self.compare(
                match.name,
                baseline: match.baseline,
                candidate: match.candidate,
                baselineEnvironment: baselineByWorker,
                candidateEnvironment: candidateByWorker,
                sharedEnvironmentFields: sharedFields,
                includeUnrecordedEnvironment: timingGate && !baselineEnvironment.isEmpty && !candidateEnvironment.isEmpty
            )
        }
        var process = Notices()
        process.difference(
            "Process policy", baseline.processPolicy.rawValue, candidate.processPolicy.rawValue, blocksGate: true
        )
        process.difference("Timing passes", baseline.workerRepetitions, candidate.workerRepetitions)
        notices = process.values + provenanceDifferences(baseline.provenance, candidate.provenance) + runEnvironment
        missingToolchainBuildStamp = MissingToolchainBuildStamp(baseline.provenance, candidate.provenance)
    }

    private static func compare(
        _ name: String,
        baseline: [BenchmarkDocument.TimingPlacement],
        candidate: [BenchmarkDocument.TimingPlacement],
        baselineEnvironment: [BenchmarkRunIdentity: TimingEnvironment],
        candidateEnvironment: [BenchmarkRunIdentity: TimingEnvironment],
        sharedEnvironmentFields: Set<String>,
        includeUnrecordedEnvironment: Bool
    ) -> Row {
        if baseline.count > 1 || candidate.count > 1 {
            return Row(
                name: name,
                baselineNanoseconds: nil,
                candidateNanoseconds: nil,
                ratio: nil,
                interval: nil,
                status: "Ambiguous (\(baseline.count) baseline, \(candidate.count) candidate occurrences)",
                notices: [],
                baselineInterval: nil,
                candidateInterval: nil,
                workerLevel: false,
                gateExclusion: baseline.isEmpty ? .candidateOnly : nil
            )
        }
        let before = baseline.first
        let after = candidate.first
        let a = before?.first.result
        let b = after?.first.result
        let baselineNS = before?.nanoseconds
        let candidateNS = after?.nanoseconds
        let workerLevel = before?.summary != nil || after?.summary != nil
        let workloadChanges = if let before, let after {
            workloadDifferences(before.first.workload, after.first.workload)
        } else {
            [Notice]()
        }
        let workerNotices = environmentNotices(
            before?.records.compactMap { $0.result.flatMap { baselineEnvironment[$0.identity] } } ?? [],
            after?.records.compactMap { $0.result.flatMap { candidateEnvironment[$0.identity] } } ?? [],
            includeUnrecorded: includeUnrecordedEnvironment && before != nil && after != nil
        ).filter { !sharedEnvironmentFields.contains($0.field) }
        let notices = workloadChanges + collectionNotices(before, after) + workerNotices
            + timingDiagnosticNotices(before, after)
        let ratio: Double?
        let interval: ClosedRange<Double>?
        let status: String?
        if !workloadChanges.isEmpty, baselineNS != nil, candidateNS != nil {
            ratio = nil
            interval = nil
            status = "Speedup withheld because workload metadata differs"
        } else if workerLevel, let before, let after, let baselineNS, let candidateNS {
            ratio = baselineNS / candidateNS
            interval = BenchmarkStatistics.workerRatioInterval(
                baseline: before.records.compactMap { $0.result?.estimate.nanosecondsPerOperation },
                candidate: after.records.compactMap { $0.result?.estimate.nanosecondsPerOperation }
            )
            let minimum = BenchmarkStatistics.minimumWorkerIntervalCount
            status = interval == nil ? "Worker interval requires at least \(minimum) workers on each side" : nil
        } else if let a, let b, let baselineNS, let candidateNS {
            ratio = baselineNS / candidateNS
            switch BenchmarkStatistics.unpairedRatioInterval(baseline: a.samples, candidate: b.samples) {
            case let .available(lower, upper):
                interval = lower ... upper
                status = nil
            case .attemptBudgetExhausted:
                interval = nil
                status = "Interval unavailable (insufficient identifiable bootstrap draws)"
            case .nonPositiveSlope:
                interval = nil
                status = "Interval unavailable (nonpositive bootstrap slope)"
            }
        } else {
            ratio = nil
            interval = nil
            status = [
                unavailable(before).map { "Baseline: \($0)" },
                unavailable(after).map { "Candidate: \($0)" },
            ].compactMap { $0 }.joined(separator: " · ")
        }

        let gateExclusion: GateVerdict.SkipReason? = if before == nil {
            .candidateOnly
        } else if before?.first.unsupportedReason != nil, after?.first.unsupportedReason != nil {
            .unsupportedOnBothSides
        } else {
            nil
        }
        return Row(
            name: name,
            baselineNanoseconds: baselineNS,
            candidateNanoseconds: candidateNS,
            ratio: ratio,
            interval: interval,
            status: status,
            notices: notices,
            baselineInterval: before?.displayInterval,
            candidateInterval: after?.displayInterval,
            workerLevel: workerLevel,
            gateExclusion: gateExclusion
        )
    }

    private static func unavailable(_ placement: BenchmarkDocument.TimingPlacement?) -> String? {
        if let passes = placement?.summary?.unavailablePasses, !passes.isEmpty {
            return "OLS unavailable in passes " + passes.map(String.init).joined(separator: ", ")
        }
        return switch placement?.first.outcome {
        case nil: "absent"
        case let .unsupported(reason): "unsupported (\(reason))"
        case let .measured(result): result.estimate.unavailableReason.map { "OLS unavailable (\($0.rawValue))" }
        }
    }

    private static func timingDiagnosticNotices(
        _ baseline: BenchmarkDocument.TimingPlacement?,
        _ candidate: BenchmarkDocument.TimingPlacement?
    ) -> [Notice] {
        let baseline = baseline?.diagnosticTallies(includingUnflagged: true) ?? []
        let candidate = candidate?.diagnosticTallies(includingUnflagged: true) ?? []
        return TimingDiagnostics.Warning.allCases.compactMap { warning in
            let before = baseline.first { $0.label == warning.label }
            let after = candidate.first { $0.label == warning.label }
            guard (before?.flagged ?? 0) > 0 || (after?.flagged ?? 0) > 0 else { return nil }
            return Notice(
                field: "Within-worker \(warning.label)",
                baseline: before?.countText ?? "unavailable",
                candidate: after?.countText ?? "unavailable",
                isWarning: true
            )
        }
    }

    private static func collectionNotices(
        _ before: BenchmarkDocument.TimingPlacement?,
        _ after: BenchmarkDocument.TimingPlacement?
    ) -> [Notice] {
        guard let before, let after else { return [] }
        var notices = Notices()
        let a = before.first
        let b = after.first
        notices.difference("Workload description", a.description ?? "unrecorded", b.description ?? "unrecorded")
        if let a = a.result, let b = b.result {
            notices.difference("Execution mode", a.execution.rawValue, b.execution.rawValue, blocksGate: true)
            notices.difference(
                "First batch OS thread", before.workerEvidence { $0.firstBatchThread.rawValue },
                after.workerEvidence { $0.firstBatchThread.rawValue }
            )
            notices.difference(
                "First batch process threads",
                before.workerEvidence { $0.firstBatchProcessThreadCount.map(String.init) },
                after.workerEvidence { $0.firstBatchProcessThreadCount.map(String.init) }
            )
            let x = a.configuration
            let y = b.configuration
            notices.difference("Sample count", x.samples, y.samples, blocksGate: true)
            notices.difference("Warmup operations", x.warmupIterations, y.warmupIterations, blocksGate: true)
            notices.difference("Calibration threshold (ns)", x.targetSampleNanoseconds, y.targetSampleNanoseconds, blocksGate: true)
            notices.difference("Calibration batch limit", x.maximumCalibrationBatches, y.maximumCalibrationBatches, blocksGate: true)
            notices.difference("Batch iteration limit", x.maximumIterationsPerBatch, y.maximumIterationsPerBatch, blocksGate: true)
            notices.difference("Batch multipliers", x.batchMultipliers, y.batchMultipliers, blocksGate: true)
        }
        let unusual = [before, after].map { placement in
            placement.summary?.unusualPasses.map(String.init).joined(separator: ", ") ?? ""
        }
        if unusual.contains(where: { !$0.isEmpty }) {
            notices.values.append(.init(
                field: "Unusual worker passes",
                baseline: unusual[0].isEmpty ? "none flagged" : unusual[0],
                candidate: unusual[1].isEmpty ? "none flagged" : unusual[1],
                isWarning: true
            ))
        }
        return notices.values
    }

    private static func environmentNotices(
        _ before: [TimingEnvironment],
        _ after: [TimingEnvironment],
        sharedOnly: Bool = false,
        includeUnrecorded: Bool = false
    ) -> [Notice] {
        guard !before.isEmpty || !after.isEmpty else { return [] }

        func settings(_ observations: [TimingEnvironment]) -> [String: Set<String>] {
            let byWorker = observations.map { observation in
                var result: [String: Set<String>] = [:]
                for snapshot in [observation.before, observation.after] {
                    for (key, value) in snapshot.comparableSettings {
                        result[key, default: []].insert(value)
                    }
                }
                return result
            }
            if sharedOnly {
                return (byWorker.first ?? [:]).filter { field, values in
                    byWorker.dropFirst().allSatisfy { $0[field] == values }
                }
            }
            return byWorker.reduce(into: [:]) { $0.merge($1) { $0.union($1) } }
        }

        func warningCounts(_ observations: [TimingEnvironment]) -> [String: Int] {
            var counts: [String: Int] = [:]
            for observation in observations {
                for field in observation.warnings {
                    counts[field, default: 0] += 1
                }
            }
            return counts
        }

        func warningStatus(observed: Int, total: Int) -> String {
            if total == 0 { return "unrecorded" }
            return observed == 0 ? "not observed" : "observed"
        }
        let a = settings(before)
        let b = settings(after)
        var notices = Notices()
        for field in Set(a.keys).union(b.keys).sorted() {
            let baseline = a[field]?.sorted().joined(separator: "; ")
            let candidate = b[field]?.sorted().joined(separator: "; ")
            if !includeUnrecorded, baseline == nil || candidate == nil { continue }
            let blocksGate = switch field {
            case "Sampled thread CPU list", "Cgroup effective CPU list", "Visible cgroup CPU quotas", "Low Power Mode": true
            default: false
            }
            notices.difference(field, baseline, candidate, blocksGate: blocksGate)
        }
        let baselineWarnings = warningCounts(before)
        let candidateWarnings = warningCounts(after)
        for field in Set(baselineWarnings.keys).union(candidateWarnings.keys).sorted() {
            let baseline = baselineWarnings[field, default: 0]
            let candidate = candidateWarnings[field, default: 0]
            // Partial coverage belongs with the affected benchmark workers.
            if sharedOnly, (baseline > 0 && baseline < before.count) || (candidate > 0 && candidate < after.count) {
                continue
            }
            notices.values.append(.init(
                field: field,
                baseline: warningStatus(observed: baseline, total: before.count),
                candidate: warningStatus(observed: candidate, total: after.count),
                isWarning: true
            ))
        }
        return notices.values
    }
}

private extension BenchmarkDocument.TimingPlacement {
    var nanoseconds: Double? {
        if let summary { return summary.median }
        return first.result?.estimate.nanosecondsPerOperation
    }

    var displayInterval: ClosedRange<Double>? {
        if let summary { return summary.interval ?? summary.range }
        if case let .available(lower, upper, _)? = first.result?.estimate.interval { return lower ... upper }
        return nil
    }

    func workerEvidence(_ value: (BenchmarkResult) -> String?) -> String? {
        let values = Set(records.compactMap(\.result).map { value($0) ?? "unrecorded" })
        return values.sorted().joined(separator: ", ")
    }
}

struct MissingToolchainBuildStamp: Sendable, Equatable {
    // A nil side already has a build stamp. Keep the saved evidence for each unstamped side.
    private let baseline: BenchmarkEvidence?
    private let candidate: BenchmarkEvidence?

    init?(_ baseline: BenchmarkProvenance, _ candidate: BenchmarkProvenance) {
        self.baseline = baseline.toolchainSource == .buildStamp ? nil : baseline.toolchain
        self.candidate = candidate.toolchainSource == .buildStamp ? nil : candidate.toolchain
        guard self.baseline != nil || self.candidate != nil else { return nil }
    }

    func reason(scope: String = "") -> String {
        let sides = if baseline != nil, candidate != nil {
            "both runs"
        } else {
            baseline != nil ? "baseline" : "candidate"
        }
        let evidenceBySide = [("Baseline", baseline), ("Candidate", candidate)]
        var reasons = ["Missing \(scope)compiler build stamp (\(sides))"]
        reasons += evidenceBySide.compactMap { side, evidence in
            if case let .unavailable(reason) = evidence {
                return "\(side) compiler identification unavailable (\(reason))"
            }
            return nil
        }
        if evidenceBySide.contains(where: { _, evidence in
            if case .known = evidence { return true }
            return false
        }) {
            reasons.append("Use CriterionCompilerStamp or supply BenchmarkCommandMetadata(toolchain:) explicitly")
        }
        return reasons.joined(separator: ". ")
    }
}

func provenanceDifferences(_ a: BenchmarkProvenance, _ b: BenchmarkProvenance) -> [BenchmarkRunComparison.Notice] {
    var notices = Notices()
    notices.difference("Operating system", a.operatingSystem, b.operatingSystem, blocksGate: true)
    notices.difference("Architecture", a.architecture, b.architecture, blocksGate: true)
    notices.difference("Logical processors", a.logicalProcessorCount, b.logicalProcessorCount, blocksGate: true)
    notices.evidence("Processor model", a.processorModel, b.processorModel, blocksGate: true)
    notices.evidence("Toolchain", a.toolchain, b.toolchain, blocksGate: true)
    notices.evidence("Build configuration", a.buildConfiguration, b.buildConfiguration, blocksGate: true)
    for key in Set(a.environment.keys).union(b.environment.keys).sorted() {
        notices.difference("Environment \(key)", a.environment[key], b.environment[key])
    }

    let aSources = Dictionary(uniqueKeysWithValues: a.sources.map { ($0.identifier, $0) })
    let bSources = Dictionary(uniqueKeysWithValues: b.sources.map { ($0.identifier, $0) })
    for id in Set(aSources.keys).union(bSources.keys).sorted() {
        notices.evidence("Source \(id)", aSources[id]?.revision, bSources[id]?.revision, isWarning: false)
        notices.difference("Dirty source \(id)", aSources[id]?.dirty, bSources[id]?.dirty, isWarning: false)
    }
    notices.difference("Command", a.commandLine, b.commandLine, isWarning: false)
    return notices.values
}

struct Notices {
    var values: [BenchmarkRunComparison.Notice] = []

    mutating func difference<T: Equatable>(
        _ field: String, _ a: T?, _ b: T?, isWarning: Bool = true, blocksGate: Bool = false
    ) {
        guard a != b else { return }
        let baseline = a.map { String(describing: $0) } ?? "unrecorded"
        let candidate = b.map { String(describing: $0) } ?? "unrecorded"
        values.append(.init(
            field: field, baseline: baseline, candidate: candidate,
            isWarning: isWarning, blocksGate: blocksGate && a != nil && b != nil
        ))
    }

    mutating func evidence(
        _ field: String, _ a: BenchmarkEvidence?, _ b: BenchmarkEvidence?,
        isWarning: Bool = true, blocksGate: Bool = false
    ) {
        if case let .known(x) = a, case let .known(y) = b {
            difference(field, x, y, isWarning: isWarning, blocksGate: blocksGate)
        } else {
            values.append(.init(field: field, baseline: evidenceText(a), candidate: evidenceText(b), isWarning: isWarning))
        }
    }

    private func evidenceText(_ evidence: BenchmarkEvidence?) -> String {
        switch evidence {
        case let .known(value): value
        case let .unavailable(reason): "unavailable (\(reason))"
        case nil: "unrecorded"
        }
    }
}

let runComparisonExplanation =
    "Unpaired comparison of two saved timing runs. Speedup is baseline time ÷ candidate time. "
        + "Above 1× means the candidate is faster. Repeated runs use median worker slopes and resample workers. "
        + "Single-worker comparisons resample batches within the two observations."

extension BenchmarkRunComparison.Row {
    var baselineText: String {
        durationText(baselineNanoseconds, interval: baselineInterval)
    }

    var candidateText: String {
        durationText(candidateNanoseconds, interval: candidateInterval)
    }

    var ratioText: String {
        ratio.map { ratioFormat.estimate($0) + "×" } ?? "—"
    }

    var intervalText: String {
        interval.map { ratioFormat($0.lowerBound) + "–" + ratioFormat($0.upperBound) + "×" } ?? "—"
    }

    var reading: String {
        if let status { return status }
        guard let interval else { return "" }
        let label = workerLevel ? "Worker interval" : "Interval"
        if interval.contains(1) { return "\(label) includes 1×" }
        return label + (interval.lowerBound > 1 ? " favours candidate" : " favours baseline")
    }

    private var ratioFormat: RatioFormat {
        interval.map { RatioFormat(lower: $0.lowerBound, upper: $0.upperBound) } ?? RatioFormat()
    }
}

/// A run's time per operation in the shared duration format, with its unit.
private func durationText(_ nanoseconds: Double?, interval: ClosedRange<Double>?) -> String {
    guard let nanoseconds else { return "—" }
    let duration = DurationFormat(nanoseconds, bounds: interval)
    return duration.estimate(nanoseconds) + " " + duration.unit
}

/// Distinct namespaces keep an explicit key from matching a display name.
private enum SavedCaseIdentity: Hashable {
    case key(String)
    case name(String)

    var sortKey: (Int, String) {
        switch self {
        case let .name(name): (0, name)
        case let .key(key): (1, key)
        }
    }
}

func savedRunMatches<T>(
    _ baseline: [T],
    _ candidate: [T],
    name: (T) -> String,
    key: (T) -> String?
) -> [(name: String, baseline: [T], candidate: [T])] {
    func identity(_ row: T) -> SavedCaseIdentity {
        key(row).map(SavedCaseIdentity.key) ?? .name(name(row))
    }
    let a = Dictionary(grouping: baseline, by: identity)
    let b = Dictionary(grouping: candidate, by: identity)
    let matches = Set(a.keys).union(b.keys).map { identity in
        let baseline = a[identity, default: []]
        let candidate = b[identity, default: []]
        let label: String
        switch identity {
        case let .name(name):
            label = name
        case let .key(key):
            let before = baseline.first.map(name)
            let after = candidate.first.map(name)
            let display = if let before, let after, before != after {
                "\(before) → \(after)"
            } else {
                before ?? after ?? key
            }
            label = "\(display) [key: \(key)]"
        }
        return (name: label, identity: identity, baseline: baseline, candidate: candidate)
    }
    return matches.sorted {
        $0.name == $1.name ? $0.identity.sortKey < $1.identity.sortKey : $0.name < $1.name
    }.map { ($0.name, $0.baseline, $0.candidate) }
}

/// Differences in declared compatibility settings, shared by timing and memory.
func workloadDifferences(
    _ baseline: BenchmarkWorkload?,
    _ candidate: BenchmarkWorkload?
) -> [BenchmarkRunComparison.Notice] {
    guard baseline != candidate else { return [] }
    var notices = Notices()
    guard let baseline, let candidate else {
        notices.difference("Workload metadata", baseline.map { _ in "recorded" }, candidate.map { _ in "recorded" })
        return notices.values
    }
    notices.difference("Workload elements per operation", baseline.elementsPerOperation, candidate.elementsPerOperation)
    notices.difference(
        "Workload logical bytes per operation", baseline.logicalBytesPerOperation, candidate.logicalBytesPerOperation
    )
    for key in Set(baseline.settings.keys).union(candidate.settings.keys).sorted() {
        notices.difference(
            "Workload \(key)",
            baseline.settings[key].map { String(reflecting: $0) },
            candidate.settings[key].map { String(reflecting: $0) }
        )
    }
    return notices.values
}
