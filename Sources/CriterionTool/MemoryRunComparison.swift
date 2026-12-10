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

struct MemoryRunComparison {
    struct Row {
        let name: String
        let notes: [String]
        let metrics: [Metric]
        let gateExclusion: GateVerdict.SkipReason?
        let allocation: AllocationComparison?
    }

    struct AllocationComparison {
        let baseline: MemoryAllocationResult?
        let candidate: MemoryAllocationResult?
        let comparable: Bool
        let workerNotices: [BenchmarkRunComparison.Notice]
        let missingWorkerBuildStamp: BenchmarkRunComparison.Notice?
    }

    struct Metric {
        let name: String
        let baseline: String
        let candidate: String
        let delta: String
    }

    let rows: [Row]
    let notices: [BenchmarkRunComparison.Notice]
    let missingToolchainBuildStamp: BenchmarkRunComparison.Notice?
    let availabilityNotes: [String]

    init(baseline: MemoryDocument, candidate: MemoryDocument) throws {
        guard baseline.method == candidate.method else {
            throw BenchmarkPlotError("memory measurement methods differ")
        }
        guard baseline.provenance.identity.runID != candidate.provenance.identity.runID else {
            throw BenchmarkPlotError(
                "baseline and candidate identify the same memory run; provide two separately collected files"
            )
        }
        let notices = provenanceDifferences(baseline.provenance, candidate.provenance)
        self.notices = notices
        missingToolchainBuildStamp = toolchainBuildStampNotice(baseline.provenance, candidate.provenance)
        let hasWindows = baseline.records.contains { $0.residentWorker?.window != nil }
            || candidate.records.contains { $0.residentWorker?.window != nil }
        let shared = (
            baseline: Self.sharedAvailability(baseline, includeWindow: hasWindows),
            candidate: Self.sharedAvailability(candidate, includeWindow: hasWindows)
        )
        availabilityNotes = Self.runNotes(
            "Tracked heap",
            baseline: shared.baseline.heap,
            candidate: shared.candidate.heap
        ) + Self.runNotes(
            "RSS window",
            baseline: shared.baseline.window,
            candidate: shared.candidate.window
        )
        let matches = savedRunMatches(
            Self.occurrences(baseline),
            Self.occurrences(candidate),
            name: \.descriptor.name,
            key: \.descriptor.comparisonKey
        )
        rows = matches.map {
            Self.compare(
                $0.name,
                baseline: $0.baseline,
                candidate: $0.candidate,
                parentNotices: notices,
                shared: shared
            )
        }
    }

    private struct Availability {
        let heap: String?
        let window: String?
    }

    private static func sharedAvailability(_ document: MemoryDocument, includeWindow: Bool) -> Availability {
        let heap = commonLimitation(document.records.compactMap(\.result).map { heapLimitation($0) })
        let window = includeWindow
            ? commonLimitation(document.records.compactMap(\.residentWorker).map { windowLimitation($0) })
            : nil
        return Availability(heap: heap, window: window)
    }

    private static func commonLimitation(_ limitations: [String?]) -> String? {
        guard let first = limitations.first ?? nil,
              limitations.dropFirst().allSatisfy({ $0 == first })
        else { return nil }
        return first
    }

    private static func runNotes(_ field: String, baseline: String?, candidate: String?) -> [String] {
        if let baseline, baseline == candidate {
            return ["\(field) for both runs: \(baseline)"]
        }
        return [("baseline", baseline), ("candidate", candidate)].compactMap { side, limitation in
            limitation.map { "\(field) for \(side): \($0)" }
        }
    }

    private struct Occurrence {
        let descriptor: MemoryBenchmarkDescriptor
        let record: MemoryBenchmarkRecord?
        let failure: String?

        var unavailable: String? {
            if record?.result != nil { return nil }
            if let failure { return "failed (\(failure))" }
            if let reason = record?.descriptor.unsupportedReason { return "unsupported (\(reason))" }
            return "not attempted"
        }
    }

    private static func occurrences(_ document: MemoryDocument) -> [Occurrence] {
        document.selected.enumerated().map { index, descriptor in
            Occurrence(
                descriptor: descriptor,
                record: document.records.indices.contains(index) ? document.records[index] : nil,
                failure: document.failure?.occurrence == descriptor.occurrence ? document.failure?.message : nil
            )
        }
    }

    private static func compare(
        _ name: String,
        baseline: [Occurrence],
        candidate: [Occurrence],
        parentNotices: [BenchmarkRunComparison.Notice],
        shared: (baseline: Availability, candidate: Availability)
    ) -> Row {
        if baseline.count > 1 || candidate.count > 1 {
            return Row(
                name: name,
                notes: ["Ambiguous (\(baseline.count) baseline, \(candidate.count) candidate occurrences)"],
                metrics: [],
                gateExclusion: baseline.isEmpty ? .candidateOnly : nil,
                allocation: nil
            )
        }

        let before = baseline.first
        let after = candidate.first
        let a = before?.record?.result
        let b = after?.record?.result
        let rssA = before?.record?.residentWorker
        let rssB = after?.record?.residentWorker
        let sides = [("Baseline", before), ("Candidate", after)]
        var notes = sides.compactMap { label, occurrence -> String? in
            let status = occurrence == nil ? "absent" : occurrence?.unavailable
            return status.map { "\(label): \($0)" }
        }
        let workloadChanges = if let before, let after {
            workloadDifferences(before.descriptor.workload, after.descriptor.workload)
        } else {
            [BenchmarkRunComparison.Notice]()
        }
        notes += workloadChanges.map(\.text)
        var differences = Notices()
        var comparable = false
        var comparableRSS = false
        var workerNotices: [BenchmarkRunComparison.Notice] = []
        var missingWorkerBuildStamp: BenchmarkRunComparison.Notice?
        if let a, let b {
            differences.difference("Operations", a.configuration.operations, b.configuration.operations)
            differences.difference("Warmup operations", a.configuration.warmup, b.configuration.warmup)
            differences.difference("Execution mode", a.execution.rawValue, b.execution.rawValue)
            let matchingCollection = differences.values.isEmpty
            comparable = matchingCollection && a.backend == b.backend
            comparableRSS = matchingCollection && rssA?.residentSource == rssB?.residentSource
            differences.difference("Allocator backend", a.backend, b.backend)
            differences.difference("RSS source", rssA?.residentSource, rssB?.residentSource)
            if !comparable {
                notes.append("Allocation and heap deltas withheld because collection settings differ")
            }
            if !comparableRSS {
                notes.append("Peak RSS delta withheld because workload settings or RSS sources differ")
            }
            if !workloadChanges.isEmpty {
                notes.append("Allocation, heap and peak RSS deltas withheld because workload metadata differs")
                comparable = false
                comparableRSS = false
            }
            if let x = before?.record?.provenance, let y = after?.record?.provenance {
                workerNotices = provenanceDifferences(x, y).filter { !parentNotices.contains($0) }
                missingWorkerBuildStamp = toolchainBuildStampNotice(x, y)
                notes += workerNotices.map { "Allocation worker \($0.text)" }
            }
            if let x = before?.record?.residentWorker, let y = after?.record?.residentWorker {
                let worker = provenanceDifferences(x.provenance, y.provenance).filter { !parentNotices.contains($0) }
                notes += worker.map { "RSS worker \($0.text)" }
            }
        }
        if let before, let after {
            differences.difference("Workload description", before.descriptor.description, after.descriptor.description)
        }
        notes += differences.values.map(\.text)
        let hasWindowEvidence = rssA?.window != nil || rssB?.window != nil
        for (label, record, availability) in [
            ("Baseline", before?.record, shared.baseline),
            ("Candidate", after?.record, shared.candidate),
        ] {
            if availability.heap == nil, let limitation = heapLimitation(record?.result) {
                notes.append("\(label) tracked heap: \(limitation)")
            }
            if hasWindowEvidence, availability.window == nil, let limitation = windowLimitation(record?.residentWorker) {
                notes.append("\(label) RSS window: \(limitation)")
            }
        }

        let x = trackedHeap(a)
        let y = trackedHeap(b)
        var pairs: [(String, UInt64?, UInt64?, Bool)] = [
            ("Allocation events", a?.allocationEvents, b?.allocationEvents, comparable),
            ("Requested bytes", a?.requestedBytes, b?.requestedBytes, comparable),
            ("Peak RSS (bytes)", rssA?.processPeakResidentBytes, rssB?.processPeakResidentBytes, comparableRSS),
        ]
        if hasWindowEvidence {
            let windowA = windowMeasurement(rssA)
            let windowB = windowMeasurement(rssB)
            if let windowA, let windowB, windowA.method != windowB.method {
                notes.append("Peak RSS increase delta withheld because RSS window methods differ")
            }
            pairs.append((
                "Peak RSS increase (bytes)",
                windowA?.peakAdditionalBytes,
                windowB?.peakAdditionalBytes,
                comparableRSS && windowA?.method == windowB?.method
            ))
        }
        pairs += [
            ("Tracked heap at entry (bytes)", x?.baselineBytes, y?.baselineBytes, comparable),
            ("Peak additional tracked heap (bytes)", x?.peakAdditionalBytes, y?.peakAdditionalBytes, comparable),
        ]
        var metrics = pairs.compactMap { label, a, b, comparable in
            metric(label, a, b, comparable: comparable) { a, b in
                b >= a ? signedMagnitude(b - a, negative: false) : signedMagnitude(a - b, negative: true)
            }
        }
        if let exit = metric(
            "Tracked heap exit delta (bytes)",
            x?.exitDeltaBytes,
            y?.exitDeltaBytes,
            comparable: comparable,
            delta: { a, b in
                // Subtract the bit patterns in signed order. The distance
                // between Int64 endpoints fits UInt64, even across zero.
                let x = UInt64(bitPattern: a)
                let y = UInt64(bitPattern: b)
                return b >= a ? signedMagnitude(y &- x, negative: false) : signedMagnitude(x &- y, negative: true)
            }
        ) {
            metrics.append(exit)
        }
        let gateExclusion: GateVerdict.SkipReason? = if before == nil {
            .candidateOnly
        } else if before?.descriptor.unsupportedReason != nil, after?.descriptor.unsupportedReason != nil {
            .unsupportedOnBothSides
        } else {
            nil
        }
        return Row(
            name: name,
            notes: notes,
            metrics: metrics,
            gateExclusion: gateExclusion,
            allocation: .init(
                baseline: a,
                candidate: b,
                comparable: comparable,
                workerNotices: workerNotices,
                missingWorkerBuildStamp: missingWorkerBuildStamp
            )
        )
    }

    private static func heapLimitation(_ result: MemoryAllocationResult?) -> String? {
        guard case let .unavailable(reason) = result?.heap else { return nil }
        return "unavailable (\(reason))"
    }

    private static func windowLimitation(_ worker: MemoryResidentWorker?) -> String? {
        guard let worker else { return nil }
        switch worker.window {
        case .available: return nil
        case let .unavailable(reason): return "unavailable (\(reason))"
        case nil: return "unrecorded"
        }
    }

    private static func windowMeasurement(_ worker: MemoryResidentWorker?) -> MemoryResidentWindow? {
        guard case let .available(window) = worker?.window else { return nil }
        return window
    }

    private static func trackedHeap(_ result: MemoryAllocationResult?) -> MemoryHeap? {
        if case let .available(heap) = result?.heap { return heap }
        return nil
    }

    private static func metric<T: BinaryInteger>(
        _ name: String,
        _ a: T?,
        _ b: T?,
        comparable: Bool,
        delta: (T, T) -> String
    ) -> Metric? {
        guard a != nil || b != nil else { return nil }
        let change = if comparable, let a, let b {
            delta(a, b)
        } else {
            "—"
        }
        return Metric(
            name: name,
            baseline: a.map { exact($0) } ?? "—",
            candidate: b.map { exact($0) } ?? "—",
            delta: change
        )
    }

    /// An exact observation with digit grouping.
    private static func exact(_ value: some BinaryInteger) -> String {
        (value < 0 ? "-" : "") + grouped(UInt64(value.magnitude))
    }

    /// An exact change with digit grouping and an explicit sign.
    private static func signedMagnitude(_ magnitude: UInt64, negative: Bool) -> String {
        guard magnitude != 0 else { return "0" }
        return (negative ? "-" : "+") + grouped(magnitude)
    }
}

let memoryComparisonExplanation =
    "Memory comparison of two saved runs. Change is candidate minus baseline. "
        + "Peak RSS comes from a separate worker without allocator instrumentation."
