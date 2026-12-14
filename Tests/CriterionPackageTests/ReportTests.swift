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

@testable import Criterion
@testable import CriterionTool
import Foundation
import Testing

private func reportTiming() throws -> BenchmarkDocument {
    try BenchmarkDocument.read(from: Bundle.module.resourceURL!.appendingPathComponent("Fixtures/available.json"))
}

/// A fresh worker process identity: memory documents reject reused process tokens.
private func workerIdentity(_ parent: BenchmarkRunIdentity) throws -> BenchmarkRunIdentity {
    var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(parent)) as? [String: Any])
    object["runID"] = UUID().uuidString
    object["processID"] = UUID().uuidString
    return try JSONDecoder().decode(BenchmarkRunIdentity.self, from: JSONSerialization.data(withJSONObject: object))
}

private func workerProvenance(
    _ parent: BenchmarkProvenance,
    _ identity: BenchmarkRunIdentity,
    toolchainSource: BenchmarkToolchainSource? = nil
) throws -> BenchmarkProvenance {
    try BenchmarkProvenance(
        identity: identity,
        operatingSystem: parent.operatingSystem,
        architecture: parent.architecture,
        logicalProcessorCount: parent.logicalProcessorCount,
        processorModel: parent.processorModel,
        toolchain: parent.toolchain,
        toolchainSource: toolchainSource ?? parent.toolchainSource,
        buildConfiguration: parent.buildConfiguration,
        sources: parent.sources,
        commandLine: parent.commandLine
    )
}

private func reportMemory(
    incomplete: Bool = false,
    identity: BenchmarkRunIdentity? = nil,
    heap: MemoryHeapEvidence = .available(.init(baselineBytes: 100, peakAdditionalBytes: 10, exitDeltaBytes: -20)),
    window: MemoryResidentWindowEvidence? = nil,
    name: String = "same",
    secondName: String? = nil,
    key: String? = nil,
    workload: BenchmarkWorkload? = nil,
    configuration: MemoryConfiguration = .standard,
    events: UInt64 = .max,
    bytes: UInt64 = .max
) throws -> MemoryDocument {
    let original = try reportTiming().provenance
    let provenance = try workerProvenance(original, identity ?? original.identity, toolchainSource: .buildStamp)
    let suite = try BenchmarkSuite(benchmarks: [
        Benchmark(name, comparisonKey: key, workload: workload) {},
        Benchmark(secondName ?? "same") {},
        Benchmark.unsupported("missing", reason: "no backend"),
    ])
    let descriptors = MemoryBenchmarkDescriptor.manifest(suite)
    let measured = Array(descriptors.prefix(incomplete || secondName == nil ? 1 : 2))
    let linux = if case .available = heap {
        true
    } else {
        false
    }
    let records = try measured.map { descriptor in
        let worker = try workerIdentity(provenance.identity)
        let processIdentifier = 40 + descriptor.occurrence * 2
        let result = MemoryAllocationResult(
            identity: worker,
            name: descriptor.name,
            description: nil,
            execution: .synchronous,
            configuration: configuration,
            backend: linux ? "glibc-entry-points-v1" : "darwin-malloc-logger-v1",
            ledgerCapacity: linux ? 65536 : nil,
            processIdentifier: processIdentifier,
            allocationEvents: events,
            requestedBytes: bytes,
            heap: heap
        )
        return try MemoryBenchmarkRecord(
            descriptor: descriptor,
            result: result,
            provenance: workerProvenance(provenance, worker),
            residentWorker: .init(
                processIdentifier: processIdentifier + 1,
                provenance: workerProvenance(provenance, workerIdentity(provenance.identity)),
                processPeakResidentBytes: 1000,
                residentSource: linux ? "proc-self-status.VmHWM-kibibytes-v1" : "getrusage.ru_maxrss-bytes-v1",
                window: window
            )
        )
    }

    return try MemoryDocument(
        configuration: configuration,
        selected: incomplete ? descriptors : measured,
        records: records,
        failure: incomplete ? .init(occurrence: 2, message: "worker </script><script>alert(1)</script> failed") : nil,
        provenance: provenance
    )
}

@Test(arguments: [
    BenchmarkDiagnosticProfile.hardware, .cache, .branches,
])
func reportDiagnosticProfilesRenderRawEventsAndValidatePair(_ profile: BenchmarkDiagnosticProfile) throws {
    let provenance = try reportTiming().provenance
    let suite = try BenchmarkSuite(benchmarks: [Benchmark("profiled") {}])
    let descriptor = try #require(MemoryBenchmarkDescriptor.manifest(suite).first)
    let pair = try #require(profile.hardwareEvents)
    let counters = BenchmarkHardwareCounters(pmu: "armv8_pmuv3_0", cpuAffinity: "0", readings: [
        pair.0: .init(value: UInt64.max, enabledNanoseconds: 80, runningNanoseconds: 60),
        pair.1: .init(value: 0, enabledNanoseconds: 80, runningNanoseconds: 60),
    ])
    let record = try BenchmarkDiagnosticRecord(
        descriptor: descriptor,
        workerProvenance: workerProvenance(provenance, workerIdentity(provenance.identity)),
        observation: .init(
            processIdentifier: 42,
            elapsedNanoseconds: 100,
            resources: .init(userMicroseconds: 1, systemMicroseconds: 0, minorFaults: 0, contextSwitches: 0),
            hardware: .init(counters: counters, unavailableReason: nil),
            unavailableReason: nil
        )
    )
    let document = try BenchmarkDiagnosticDocument(
        provenance: provenance,
        configuration: .standard,
        profile: profile,
        records: [record]
    )
    let bytes = try document.json()
    let source = try BenchmarkReportSource(name: "diagnostics.json", data: bytes)
    let observed = try #require(source.diagnostics.first?.records.first?.observation?.hardware?.counters)
    #expect(source.diagnostics.first?.profile == profile)
    #expect(observed.events.map(\.0) == [pair.0, pair.1])
    #expect(observed.events.first?.1.value.value == UInt64.max)
    #expect(observed.partiallyScheduled)

    let html = try BenchmarkReport.html(groups: [.init(name: "diagnostics", sources: [source])])
    let page = String(decoding: html, as: UTF8.self)
    #expect(page.contains(pair.0.label))
    #expect(page.contains(pair.1.label))
    #expect(page.contains("Raw counts, running time below enabled"))

    var wire = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    wire["profile"] = profile == .cache ? "branches" : "cache"
    let invalid = try JSONSerialization.data(withJSONObject: wire)
    #expect(throws: BenchmarkDocumentError.invalid("hardware counters do not match the requested profile")) {
        try BenchmarkReportSource(name: "mismatched.json", data: invalid)
    }
}

@Test func reportDiagnosticBundlePreservesOrderAndRejectsSharedWorkerEvidence() throws {
    let provenance = try reportTiming().provenance
    let suite = try BenchmarkSuite(benchmarks: [
        Benchmark("profiled") {},
        .unsupported("skipped", reason: "fixture"),
    ])
    let descriptors = MemoryBenchmarkDescriptor.manifest(suite)
    let descriptor = descriptors[0]
    let skipped = descriptors[1]

    func document(
        _ profile: BenchmarkDiagnosticProfile,
        worker: BenchmarkRunIdentity
    ) throws -> BenchmarkDiagnosticDocument {
        try BenchmarkDiagnosticDocument(provenance: provenance, configuration: .standard, profile: profile, records: [
            .init(
                descriptor: descriptor,
                workerProvenance: workerProvenance(provenance, worker),
                observation: .init(
                    processIdentifier: 42,
                    elapsedNanoseconds: 100,
                    resources: nil,
                    hardware: .init(counters: nil, unavailableReason: "no supported PMU"),
                    unavailableReason: "no resource counters"
                )
            ),
            .init(descriptor: skipped, workerProvenance: nil, observation: nil),
        ])
    }

    let firstWorker = try workerIdentity(provenance.identity)
    let cache = try document(.cache, worker: firstWorker)
    let branches = try document(.branches, worker: workerIdentity(provenance.identity))
    let bundle = try BenchmarkDiagnosticBundle(profiles: [cache, branches])
    let bytes = try bundle.json()
    let source = try BenchmarkReportSource(name: "diagnostics.json", data: bytes)
    #expect(source.isBundle && !source.needsRenderer)
    #expect(source.diagnostics.map(\.profile) == [.cache, .branches])

    let html = try BenchmarkReport.html(groups: [.init(name: "profiles", sources: [source])])
    let page = String(decoding: html, as: UTF8.self)
    let cacheTitle = try #require(page.range(of: "Process diagnostics (cache)"))
    let branchesTitle = try #require(page.range(of: "Process diagnostics (branches)"))
    #expect(cacheTitle.lowerBound < branchesTitle.lowerBound)
    #expect(page.components(separatedBy: bytes.base64EncodedString()).count == 2)
    #expect(page.contains("Download bundle JSON"))

    let failure = BenchmarkDiagnosticDocument.Failure(descriptor: descriptor, message: "worker timed out")
    let failed = try BenchmarkDiagnosticDocument(
        provenance: provenance, configuration: .standard, profile: .branches, records: [], failure: failure
    )
    let partialBundle = try BenchmarkDiagnosticBundle(profiles: [cache, failed])
    let partialSource = try BenchmarkReportSource(name: "partial.json", data: partialBundle.json())
    #expect(partialSource.diagnostics.map { $0.records.count } == [2, 0])
    let partialHTML = try BenchmarkReport.html(groups: [.init(name: "partial", sources: [partialSource])])
    #expect(String(decoding: partialHTML, as: UTF8.self).contains(
        "Collection stopped at profiled [occurrence 1]: worker timed out"
    ))

    var wire = try #require(JSONSerialization.jsonObject(with: partialBundle.json()) as? [String: Any])
    var profiles = try #require(wire["profiles"] as? [[String: Any]])
    wire["profiles"] = Array(profiles.reversed())
    let incompleteFirst = try JSONSerialization.data(withJSONObject: wire)
    #expect(throws: BenchmarkDocumentError.invalid("only the last diagnostic bundle profile can be incomplete")) {
        try JSONDecoder().decode(BenchmarkDiagnosticBundle.self, from: incompleteFirst)
    }

    var misplaced = try #require(profiles[1]["failure"] as? [String: Any])
    misplaced["descriptor"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(skipped))
    profiles[1]["failure"] = misplaced
    wire["profiles"] = profiles
    let wrongOccurrence = try JSONSerialization.data(withJSONObject: wire)
    let misplacedFailure = BenchmarkDocumentError.invalid(
        "diagnostic failure does not identify the next selected occurrence"
    )
    #expect(throws: misplacedFailure) {
        try JSONDecoder().decode(BenchmarkDiagnosticBundle.self, from: wrongOccurrence)
    }

    #expect(throws: BenchmarkDocumentError.invalid("reused worker identity across diagnostic profiles")) {
        try BenchmarkDiagnosticBundle(profiles: [cache, document(.branches, worker: firstWorker)])
    }
    #expect(throws: BenchmarkDocumentError.invalid("duplicate diagnostic bundle profile")) {
        try BenchmarkDiagnosticBundle(profiles: [cache, cache])
    }
}

@Test func memoryDocumentsRoundTripAndRejectInvalidWorkerEvidence() throws {
    let measured = try reportMemory()
    let incomplete = try reportMemory(incomplete: true)
    let unsupported = try #require(incomplete.selected.last)
    let document = try MemoryDocument(
        configuration: measured.configuration,
        selected: measured.selected + [unsupported],
        records: measured.records + [.init(descriptor: unsupported, result: nil, provenance: nil, residentWorker: nil)],
        provenance: measured.provenance
    )
    let original = try document.json()
    #expect(try MemoryDocument.decode(incomplete.json()) == incomplete)

    var wire = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
    var records = try #require(wire["records"] as? [[String: Any]])
    var resident = try #require(records[0]["residentWorker"] as? [String: Any])
    resident["processPeakResidentBytes"] = String(UInt64.max)
    records[0]["residentWorker"] = resident
    wire["records"] = records

    let wide = try MemoryDocument.decode(JSONSerialization.data(withJSONObject: wire))
    #expect(wide.records[0].result?.allocationEvents == UInt64.max)
    #expect(wide.records[0].result?.requestedBytes == UInt64.max)
    #expect(wide.records[0].residentWorker?.processPeakResidentBytes == UInt64.max)
    #expect(try MemoryDocument.decode(wide.json()) == wide)

    let documentMutations: [(String, Any)] = [
        ("schemaVersion", 2), ("method", "unknown"), ("status", "incomplete"), ("records", Array(records.reversed())),
    ]
    for (key, value) in documentMutations {
        var invalid = wire
        invalid[key] = value
        #expect(throws: (any Error).self) { try MemoryDocument.decode(JSONSerialization.data(withJSONObject: invalid)) }
    }

    let result = try #require(records[0]["result"] as? [String: Any])
    let violates: [(String, [String: Any])] = try [
        ("result", ["allocationEvents": 1]),
        ("result", ["allocationEvents": "01"]),
        ("result", ["allocationEvents": "18446744073709551616"]),
        ("result", ["allocationEvents": "0"]),
        ("result", ["backend": "unknown"]),
        ("result", ["configuration": ["operations": 0, "warmup": 0]]),
        ("residentWorker", ["processPeakResidentBytes": "0"]),
        ("residentWorker", ["processPeakResidentBytes": 1]),
        ("residentWorker", ["residentSource": "unknown"]),
        ("residentWorker", ["provenance": #require(records[0]["provenance"])]),
    ]
    for (field, changes) in violates {
        var invalid = wire
        var rows = records
        let child = field == "result" ? result : resident
        rows[0][field] = child.merging(changes) { _, value in value }
        invalid["records"] = rows
        #expect(throws: (any Error).self) { try MemoryDocument.decode(JSONSerialization.data(withJSONObject: invalid)) }
    }

    var missingRSS = wire
    var withoutWorker = records
    withoutWorker[0].removeValue(forKey: "residentWorker")
    missingRSS["records"] = withoutWorker
    #expect(throws: MemoryBenchmarkError.self) {
        try MemoryDocument.decode(JSONSerialization.data(withJSONObject: missingRSS))
    }

    let parent = try #require(wire["provenance"] as? [String: Any])
    let parentIdentity = try #require(parent["identity"] as? [String: Any])
    var reusedIdentity = try #require(result["identity"] as? [String: Any])
    reusedIdentity["processID"] = parentIdentity["processID"]
    var withReusedProcess = records
    var resultWithReusedProcess = result
    var provenanceWithReusedProcess = try #require(records[0]["provenance"] as? [String: Any])
    resultWithReusedProcess["identity"] = reusedIdentity
    provenanceWithReusedProcess["identity"] = reusedIdentity
    withReusedProcess[0]["result"] = resultWithReusedProcess
    withReusedProcess[0]["provenance"] = provenanceWithReusedProcess
    var reusedProcess = wire
    reusedProcess["records"] = withReusedProcess
    #expect(throws: MemoryBenchmarkError.self) {
        try MemoryDocument.decode(JSONSerialization.data(withJSONObject: reusedProcess))
    }
}

@Test func memoryEvidenceRejectsRSSFromDifferentAllocatorPlatform() throws {
    let document = try reportMemory()
    var record = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(document.records[0])) as? [String: Any]
    )
    var resident = try #require(record["residentWorker"] as? [String: Any])
    resident["residentSource"] = "getrusage.ru_maxrss-bytes-v1"
    record["residentWorker"] = resident

    let data = try JSONSerialization.data(withJSONObject: record)
    let error = #expect(throws: MemoryBenchmarkError.self) {
        try JSONDecoder().decode(MemoryBenchmarkRecord.self, from: data)
    }
    #expect(error?.description == "RSS source does not match the allocator backend")
}

@Test(arguments: ["processPeakResidentBytes", "residentSource", "window"])
func memoryEvidenceRejectsRSSFieldsInAllocationResult(_ key: String) throws {
    let result = try #require(reportMemory().records[0].result)
    var object = try #require(
        JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any]
    )
    let value = key == "processPeakResidentBytes" ? "1000" : "proc-self-status.VmHWM-kibibytes-v1"
    for field in [value as Any, NSNull()] {
        object[key] = field
        let data = try JSONSerialization.data(withJSONObject: object)
        let error = #expect(throws: MemoryBenchmarkError.self) {
            try JSONDecoder().decode(MemoryAllocationResult.self, from: data)
        }
        #expect(error?.description == "allocation result contains RSS fields")
    }
}

@Test func memoryResidentWindowRoundTripsAndChecksBounds() throws {
    let window = try MemoryResidentWindow(baselineBytes: 600, peakBytes: 600, method: .linuxVmHWM)
    #expect(window.peakAdditionalBytes == 0)
    let examples: [MemoryResidentWindowEvidence?] = [.available(window), .unavailable(reason: "read-only proc"), nil]
    for evidence in examples {
        let report = try reportMemory(window: evidence)
        let decoded = try MemoryDocument.decode(report.json())
        #expect(decoded == report)
        #expect(decoded.records.first?.residentWorker?.window == evidence)
    }

    let worker = try #require(reportMemory(window: .available(window)).records.first?.residentWorker)
    let original = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(worker)) as? [String: Any])
    let evidence = try #require(original["window"] as? [String: Any])
    let value = try #require(evidence["value"] as? [String: Any])
    #expect(value["baselineBytes"] as? String == "600")
    #expect(value["peakBytes"] as? String == "600")
    #expect(value["peakAdditionalBytes"] == nil)
    let mutations: [(String, Any)] = [
        ("baselineBytes", "0"),
        ("baselineBytes", "0600"),
        ("baselineBytes", 600),
        ("peakBytes", "599"),
        ("peakBytes", "1001"),
        ("method", "unknown"),
    ]
    for (field, replacement) in mutations {
        let changed = value.merging([field: replacement]) { _, new in new }
        let invalid = original.merging(["window": ["status": "available", "value": changed]]) { _, new in new }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(MemoryResidentWorker.self, from: JSONSerialization.data(withJSONObject: invalid))
        }
    }
    let unavailable: [[String: Any]] = [
        ["status": "unavailable", "reason": " \n"],
        ["status": "unavailable", "reason": "denied", "value": value],
        ["status": "available", "reason": "denied", "value": value],
    ]
    for changed in unavailable {
        let invalid = original.merging(["window": changed]) { _, new in new }
        #expect(throws: MemoryBenchmarkError.self) {
            try JSONDecoder().decode(MemoryResidentWorker.self, from: JSONSerialization.data(withJSONObject: invalid))
        }
    }
    let darwin = original.merging(["residentSource": "getrusage.ru_maxrss-bytes-v1"]) { _, new in new }
    #expect(throws: MemoryBenchmarkError.self) {
        try JSONDecoder().decode(MemoryResidentWorker.self, from: JSONSerialization.data(withJSONObject: darwin))
    }
}

/// Timing evidence under a fresh run identity. It is wholly unsupported, so
/// reports need no renderer.
private func unsupportedTiming() throws -> BenchmarkDocument {
    try BenchmarkDocument.sequential(
        provenance: workerProvenance(reportTiming().provenance, .init()),
        benchmarks: [.init(unsupported: "GPU", reason: "unavailable here")]
    )
}

/// A result bundle as a JSON object, so tests can replace or remove members.
private func bundle(timing: Data, memory: Data) throws -> [String: Any] {
    try [
        "kind": "criterion-bundle",
        "schemaVersion": 1,
        "timing": JSONSerialization.jsonObject(with: timing),
        "memory": JSONSerialization.jsonObject(with: memory),
    ]
}

@Test func reportMemoryNeedsNoRendererAndPreservesExactDownload() throws {
    let data = try reportMemory().json() + Data("\n".utf8)
    let source = try BenchmarkReportSource(name: "memory.json", data: data)
    let html = try String(
        decoding: BenchmarkReport.html(groups: [.init(name: "Program", sources: [source, source])]),
        as: UTF8.self
    )

    #expect(html.contains("18446744073709551615"))
    #expect(html.contains("data:application/json;base64," + data.base64EncodedString()))
    #expect(html.contains("Exit delta"))
    #expect(html.contains("title=\"-20 bytes\">−20 B</td>"))
    #expect(html.contains("id=\"document-1\""))
    #expect(html.contains("id=\"document-2\""))
    #expect(!html.contains("window.vegaEmbed="))
}

@Test func reportShowsFailedAndUnattemptedMemoryWithoutFabricatingZeros() throws {
    let source = try BenchmarkReportSource(name: "memory.json", data: reportMemory(incomplete: true).json())
    let html = try String(
        decoding: BenchmarkReport.html(
            groups: [.init(name: "<Program>", sources: [source])],
            title: "</title><script>bad()</script>"
        ),
        as: UTF8.self
    )

    #expect(html.contains("<h3>Memory <span class=\"pill warn\">incomplete</span></h3>"))
    #expect(html.contains("Failed: worker &lt;/script&gt;"))
    #expect(html.contains("Not attempted"))
    #expect(html.contains("&lt;Program&gt;"))
    #expect(!html.contains("<script>bad()"))
    #expect(!html.contains("<script>alert(1)"))
    #expect(!html.contains("Unsupported: no backend")) // This definition was never attempted.
}

@Test func reportShowsMemoryWorkloadsAcrossTheMeasurementColumns() throws {
    let document = try reportMemory(key: "allocation", workload: .init(settings: ["scratch": "reused"]))
    let source = try BenchmarkReportSource(name: "memory.json", data: document.json())
    let html = try String(
        decoding: BenchmarkReport.html(groups: [.init(name: "memory", sources: [source])]),
        as: UTF8.self
    )

    // The name cell stays narrow, and the revealed workload spans the seven columns after the index.
    #expect(html.contains("<td>same</td>"))
    #expect(html.contains(
        "</tr><tr class=\"details\"><td></td><td colspan=\"7\"><details class=\"evidence\"><summary>Workload</summary>"
    ))
}

@Test func reportShowsMeasuredAndUnavailableRSSWindows() throws {
    let window = try MemoryResidentWindow(baselineBytes: 600, peakBytes: 600, method: .linuxVmHWM)
    let sources = try [
        BenchmarkReportSource(name: "available.json", data: reportMemory(window: .available(window)).json()),
        BenchmarkReportSource(name: "unavailable.json", data: reportMemory(window: .unavailable(reason: "<denied>")).json()),
        BenchmarkReportSource(name: "legacy.json", data: reportMemory().json()),
    ]
    let html = try String(decoding: BenchmarkReport.html(groups: [.init(name: "Program", sources: sources)]), as: UTF8.self)
    #expect(html.components(separatedBy: "RSS at entry").count == 2)
    #expect(html.components(separatedBy: "Peak RSS increase").count == 2)
    #expect(html.components(separatedBy: "The RSS window covers setup").count == 2)
    #expect(html.contains("title=\"600 bytes\">600 B</td>"))
    #expect(html.contains("title=\"0 bytes\">0 B</td>"))
    #expect(html.components(separatedBy: "RSS window unavailable (&lt;denied&gt;).").count == 2)
    #expect(html.components(separatedBy: "RSS window unrecorded for this document.").count == 2)
    #expect(!html.contains("<td colspan=\"2\">Unavailable: &lt;denied&gt;"))
    #expect(!html.contains("<td colspan=\"2\">Unrecorded"))
}

@Test func reportRejectsInvalidEvidenceAndEmptyComposition() throws {
    #expect(throws: (any Error).self) {
        try BenchmarkReportSource(name: "source", data: Data(#"{"kind":"unknown"}"#.utf8))
    }
    #expect(throws: (any Error).self) {
        try BenchmarkReportSource(name: "source", data: Data(#"{"schemaVersion":1}"#.utf8))
    }
    #expect(throws: (any Error).self) { try BenchmarkReportSource(name: " ", data: Data()) }
    #expect(throws: (any Error).self) { try BenchmarkReportGroup(name: "empty", sources: []) }
    #expect(throws: (any Error).self) { try BenchmarkReport.html(groups: []) }

    let source = try BenchmarkReportSource(name: "timing.json", data: reportTiming().json())
    #expect(throws: BenchmarkPlotError.self) {
        try BenchmarkReport.html(groups: [.init(name: "timing", sources: [source])])
    }
}

@Test func reportUnsupportedTimingNeedsNoRenderer() throws {
    let provenance = try reportTiming().provenance
    let document = try BenchmarkDocument.sequential(
        provenance: provenance,
        benchmarks: [.init(unsupported: "GPU", reason: "unavailable here")]
    )
    let source = try BenchmarkReportSource(name: "unsupported.json", data: document.json())
    let html = try String(
        decoding: BenchmarkReport.html(groups: [.init(name: "GPU", sources: [source])]),
        as: UTF8.self
    )

    #expect(html.contains("Unsupported: unavailable here"))
    #expect(html.contains("<span class=\"pill muted\">unsupported</span> unavailable here"))
    #expect(!html.contains("kde: unavailable")) // One line per unsupported benchmark, not per plot.
    #expect(!html.contains("window.vegaEmbed="))
}

@Test func memoryPublicationReplacementRequiresCompleteEvidence() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let destination = directory.appendingPathComponent("memory.json")
    let original = Data("old evidence".utf8)
    try original.write(to: destination)

    let complete = try reportMemory()
    #expect(throws: BenchmarkPublicationError.self) { try complete.write(to: destination) }
    try MemoryDocument.preflightWrite(to: destination, overwrite: true)
    let incomplete = try reportMemory(incomplete: true)
    #expect(throws: BenchmarkPublicationError.self) { try incomplete.write(to: destination, overwrite: true) }
    #expect(try Data(contentsOf: destination) == original)

    try complete.write(to: destination, overwrite: true)
    #expect(try MemoryDocument.decode(Data(contentsOf: destination)) == complete)
    try incomplete.write(to: directory.appendingPathComponent("incomplete.json"))
}

@Test func memoryComparisonRetainsSignedHeapPrecisionAndAmbiguousNames() throws {
    let baseline = try reportMemory(
        heap: .available(.init(baselineBytes: UInt64.max, peakAdditionalBytes: 0, exitDeltaBytes: Int64.min))
    )
    let candidate = try reportMemory(
        identity: .init(),
        heap: .available(.init(baselineBytes: 0, peakAdditionalBytes: UInt64(Int64.max), exitDeltaBytes: Int64.max))
    )
    let comparison = try MemoryRunComparison(baseline: baseline, candidate: candidate)
    let row = try #require(comparison.rows.first)
    let exit = try #require(row.metrics.last)
    #expect(exit.baseline == "-9,223,372,036,854,775,808")
    #expect(exit.candidate == "9,223,372,036,854,775,807")
    #expect(exit.delta == "+18,446,744,073,709,551,615")
    #expect(row.metrics.first?.baseline == "18,446,744,073,709,551,615")
    let reverse = try MemoryRunComparison(baseline: candidate, candidate: baseline)
    #expect(reverse.rows.first?.metrics.last?.delta == "-18,446,744,073,709,551,615")

    let incomplete = try reportMemory(incomplete: true, identity: .init())
    let unmatched = try MemoryRunComparison(baseline: baseline, candidate: incomplete)
    let ambiguous = try #require(unmatched.rows.first { $0.name == "same" })
    #expect(ambiguous.notes == ["Ambiguous (1 baseline, 2 candidate occurrences)"])
    #expect(ambiguous.metrics.isEmpty)
}

@Test func savedMemoryComparisonUsesKeysButWithholdsIncompatibleDeltas() throws {
    let workload = BenchmarkWorkload(settings: ["scratch": "reused"])
    let recorded = try reportMemory(key: "allocation", workload: workload)
    let baseline = try MemoryDocument.decode(recorded.json())
    let compatible = try reportMemory(identity: .init(), name: "renamed", key: "allocation", workload: workload)
    let matched = try #require(MemoryRunComparison(baseline: baseline, candidate: compatible).rows.first)
    #expect(matched.name == "same → renamed [key: allocation]")
    #expect(!matched.metrics.isEmpty && matched.metrics.allSatisfy { $0.delta == "0" })

    let changed = try reportMemory(
        identity: .init(), key: "allocation", workload: .init(settings: ["scratch": "allocated"])
    )
    let missing = try reportMemory(identity: .init(), key: "allocation")
    for candidate in [changed, missing] {
        let row = try #require(MemoryRunComparison(baseline: baseline, candidate: candidate).rows.first)
        #expect(row.notes.contains("Allocation, heap and peak RSS deltas withheld because workload metadata differs"))
        #expect(row.metrics.map(\.name) == matched.metrics.map(\.name))
        #expect(row.metrics.allSatisfy { $0.baseline != "—" && $0.candidate != "—" && $0.delta == "—" })
    }
}

@Test func savedMemoryComparisonComparesRSSIncreasesOnlyWithCompatibleEvidence() throws {
    let first = try MemoryResidentWindow(baselineBytes: 600, peakBytes: 750, method: .linuxVmHWM)
    let second = try MemoryResidentWindow(baselineBytes: 700, peakBytes: 900, method: .linuxVmHWM)
    let baseline = try reportMemory(window: .available(first))
    let candidate = try reportMemory(identity: .init(), window: .available(second))
    let label = "Peak RSS increase (bytes)"
    let matched = try #require(MemoryRunComparison(baseline: baseline, candidate: candidate).rows.first)
    let metric = try #require(matched.metrics.first { $0.name == label })
    #expect(metric.baseline == "150" && metric.candidate == "200" && metric.delta == "+50")

    let fewerWarmups = try reportMemory(
        identity: .init(),
        window: .available(second),
        configuration: MemoryConfiguration(warmup: 0)
    )
    let incompatible = try #require(MemoryRunComparison(baseline: baseline, candidate: fewerWarmups).rows.first)
    #expect(incompatible.metrics.first { $0.name == label }?.delta == "—")

    let unavailable = try reportMemory(identity: .init(), window: .unavailable(reason: "reset denied"))
    let legacy = try reportMemory(identity: .init())
    for (document, expectedNote) in [
        (unavailable, "RSS window for candidate: unavailable (reset denied)"),
        (legacy, "RSS window for candidate: unrecorded"),
    ] {
        let comparison = try MemoryRunComparison(baseline: baseline, candidate: document)
        let row = try #require(comparison.rows.first)
        #expect(comparison.availabilityNotes == [expectedNote])
        #expect(row.metrics.first { $0.name == label }?.delta == "—")
        #expect(row.metrics.first { $0.name == "Peak RSS (bytes)" }?.delta == "0")
    }
}

@Test(arguments: [1, 2])
func savedMemoryComparisonSummarizesSharedLimitations(_ count: Int) throws {
    let heap = MemoryHeapEvidence.unavailable(reason: "tracked heap unsupported")
    let window = MemoryResidentWindowEvidence.unavailable(reason: "reset unsupported")
    let secondName = count == 2 ? "another case" : nil
    let baseline = try reportMemory(heap: heap, window: window, secondName: secondName)
    let candidate = try reportMemory(identity: .init(), heap: heap, window: window, secondName: secondName)

    let comparison = try MemoryRunComparison(baseline: baseline, candidate: candidate)
    #expect(comparison.availabilityNotes == [
        "Tracked heap for both runs: unavailable (tracked heap unsupported)",
        "RSS window for both runs: unavailable (reset unsupported)",
    ])
    #expect(comparison.rows.count == count)
    #expect(comparison.rows.allSatisfy { $0.notes.isEmpty })
}

@Test func reportBundlesShowBothMembersWithOneDownload() throws {
    let data = try JSONSerialization.data(
        withJSONObject: bundle(timing: unsupportedTiming().json(), memory: reportMemory().json())
    )
    let source = try BenchmarkReportSource(name: "run.json", data: data)
    let html = try String(
        decoding: BenchmarkReport.html(groups: [.init(name: "Bundle", sources: [source])]),
        as: UTF8.self
    )

    #expect(html.contains("2 evidence documents"))
    #expect(html.contains("<h3>Timing</h3>") && html.contains("<h3>Memory "))
    #expect(html.components(separatedBy: data.base64EncodedString()).count == 2)
    #expect(html.contains("Download bundle JSON") && !html.contains("Download source JSON"))
}

@Test func collectedBundleUsesTheSameShapeAsSeparateDocuments() throws {
    let timing = try unsupportedTiming()
    let memory = try reportMemory()
    let assembled = try bundle(timing: timing.json(), memory: memory.json())
    let data = try BenchmarkResultBundle(timing: timing, memory: memory).json()
    let encoded = try JSONSerialization.jsonObject(with: data)
    #expect(
        try JSONSerialization.data(withJSONObject: encoded, options: .sortedKeys)
            == JSONSerialization.data(withJSONObject: assembled, options: .sortedKeys)
    )
}

@Test func reportBundlesRejectInvalidMembers() throws {
    let valid = try bundle(timing: unsupportedTiming().json(), memory: reportMemory().json())
    // A missing member is a missing key, not a null value. Swift 6.3 runtimes describe
    // it as "Key 'timing' not found", while earlier runtimes print the case and its
    // key, so the expectation uses text common to both.
    let cases: [(key: String, value: Any?, expected: [String])] = [
        ("schemaVersion", 2, ["unsupported result bundle schema version: 2"]),
        ("timing", nil, ["invalid timing document in result bundle", "keyNotFound", #"stringValue: "timing""#]),
        ("timing", valid["memory"], ["expected a standalone timing document"]),
        ("memory", valid["timing"], ["invalid memory document in result bundle"]),
    ]
    for invalid in cases {
        var object = valid
        object[invalid.key] = invalid.value
        let data = try JSONSerialization.data(withJSONObject: object)
        let bundleError = #expect(throws: BenchmarkDocumentError.self) {
            try BenchmarkResultBundle.decode(data)
        }
        let resultError = #expect(throws: BenchmarkDocumentError.self) {
            try BenchmarkResultFile.decode(data)
        }
        let error = #expect(throws: BenchmarkPlotError.self) {
            try BenchmarkReportSource(name: "run.json", data: data)
        }
        #expect(bundleError == resultError)
        for text in invalid.expected {
            #expect(bundleError?.description.contains(text) == true, "\(invalid.key): \(text)")
            #expect(error?.description.contains(text) == true, "\(invalid.key): \(text)")
        }
    }
}

@Test func bundleReaderRetainsIncompleteMemoryEvidence() throws {
    let timing = try unsupportedTiming()
    let memory = try reportMemory(incomplete: true)
    let data = try BenchmarkResultBundle(timing: timing, memory: memory).json()
    guard case let .bundle(bundle) = try BenchmarkResultFile.decode(data) else {
        Issue.record("expected a timing and memory bundle")
        return
    }

    #expect(bundle.timing == timing)
    #expect(bundle.memory == memory)
    #expect(bundle.memory.status == .incomplete)
}

@Test func resultReadersRejectWrongDocumentKinds() throws {
    let timing = try unsupportedTiming().json()
    let memory = try reportMemory().json()
    let expectedBundle = BenchmarkDocumentError.invalid("expected a result bundle")
    for data in [timing, memory] {
        #expect(throws: expectedBundle) { try BenchmarkResultBundle.decode(data) }
    }
    #expect(throws: DecodingError.self) { try BenchmarkResultFile.decode(Data("{".utf8)) }
    let valid = try bundle(timing: timing, memory: memory)
    for (kind, message) in [
        ("unexpected", #"unknown result document kind: "unexpected""#),
        ("criterion-diagnostics", #"unsupported document kind "criterion-diagnostics""#),
        ("criterion-diagnostic-bundle", #"unsupported document kind "criterion-diagnostic-bundle""#),
        ("criterion-timing-recovery", #"unsupported document kind "criterion-timing-recovery""#),
    ] {
        var object = valid
        object["kind"] = kind
        let data = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: expectedBundle) { try BenchmarkResultBundle.decode(data) }
        let error = #expect(throws: BenchmarkDocumentError.self) { try BenchmarkResultFile.decode(data) }
        #expect(error?.description.contains(message) == true)
        if kind != "unexpected" {
            #expect(error?.description.contains("criterion report") == true)
        }
    }
}

@Test func bundleComparisonsCompareSharedKindsAndNameMissingOnes() throws {
    let timing = try (baseline: unsupportedTiming().json(), candidate: unsupportedTiming().json())
    let memory = try (baseline: reportMemory().json(), candidate: reportMemory(identity: .init()).json())
    let a = try JSONSerialization.data(withJSONObject: bundle(timing: timing.baseline, memory: memory.baseline))
    let b = try JSONSerialization.data(withJSONObject: bundle(timing: timing.candidate, memory: memory.candidate))
    let baseline = try BenchmarkReportSource(name: "baseline.json", data: a)
    let candidate = try BenchmarkReportSource(name: "candidate.json", data: b)

    let both = try SavedRunComparison(baseline: baseline, candidate: candidate)
    #expect(both.sections.count == 2 && both.missingEvidence == nil)
    let html = try String(decoding: BenchmarkReport.html(baseline: baseline, candidate: candidate), as: UTF8.self)
    #expect(html.contains("<h2>Timing comparison</h2>") && html.contains("<h2>Memory comparison</h2>"))
    #expect(html.components(separatedBy: a.base64EncodedString()).count == 2)
    #expect(html.components(separatedBy: b.base64EncodedString()).count == 2)

    let timingOnly = try BenchmarkReportSource(name: "timing.json", data: timing.candidate)
    let skipped = "Skipped memory comparison because the candidate has no memory evidence."
    #expect(try SavedRunComparison(baseline: baseline, candidate: timingOnly).missingEvidence == skipped)
    let mixed = try String(decoding: BenchmarkReport.html(baseline: baseline, candidate: timingOnly), as: UTF8.self)
    #expect(mixed.contains(skipped) && !mixed.contains("<h2>Memory comparison</h2>"))

    let memoryOnly = try BenchmarkReportSource(name: "memory.json", data: memory.baseline)
    let reversed = try SavedRunComparison(baseline: memoryOnly, candidate: candidate)
    #expect(reversed.missingEvidence == "Skipped timing comparison because the baseline has no timing evidence.")
    let unrelated = #expect(throws: BenchmarkPlotError.self) {
        try SavedRunComparison(baseline: memoryOnly, candidate: timingOnly)
    }
    #expect(unrelated?.description.contains("share no measurement kind") == true)
}

@Test func allocationBudgetsReportEveryMetricWhenAllCasesAreSkipped() throws {
    func unsupported() throws -> BenchmarkReportSource {
        let suite = try BenchmarkSuite(benchmarks: [.unsupported("GPU", reason: "no backend")])
        let descriptor = try #require(MemoryBenchmarkDescriptor.manifest(suite).first)
        let document = try MemoryDocument(
            configuration: .standard,
            selected: [descriptor],
            records: [.init(descriptor: descriptor, result: nil, provenance: nil, residentWorker: nil)],
            provenance: workerProvenance(reportTiming().provenance, .init())
        )
        return try BenchmarkReportSource(name: "unsupported.json", data: document.json())
    }

    let result = try GateVerdict(
        comparison: SavedRunComparison(baseline: unsupported(), candidate: unsupported()),
        budgets: ComparisonBudgets.parse([
            "--max-extra-allocations-per-operation",
            "0",
            "--max-extra-bytes-per-operation",
            "0",
        ]),
        baseline: "baseline.json",
        candidate: "candidate.json"
    )
    #expect(result.status == .inconclusive)
    #expect(result.rows.map(\.metric) == [.allocationEvents, .requestedBytes])
    #expect(result.rows.allSatisfy {
        $0.benchmark == nil && $0.status == .inconclusive && $0.reason == "No eligible allocation cases to evaluate"
    })
    #expect(result.skippedCases.map(\.reason) == [.unsupportedOnBothSides])
}

@Test func allocationAllowanceHandlesDecimalBoundariesAndFullWidthProducts() throws {
    let half = try #require(AllocationAllowance(argument: "0.5000"))
    #expect(half.text == "0.5")
    #expect(half.contains(increase: 5, operations: 10))
    #expect(!half.contains(increase: 6, operations: 10))
    let maximum = try #require(AllocationAllowance(argument: "18446744073709551615"))
    #expect(maximum.contains(increase: .max, operations: 1))
    let nearOne = try #require(AllocationAllowance(argument: "0.9999999999999999999"))
    #expect(nearOne.contains(increase: UInt64.max - 2, operations: .max))
    #expect(!nearOne.contains(increase: UInt64.max - 1, operations: .max))
    #expect(AllocationAllowance(argument: "-1") == nil)
    #expect(AllocationAllowance(argument: "1e-2") == nil)
}

@Test func allocationGateUsesExactPerOperationBudgetsAndRegressionPrecedence() throws {
    let configuration = try MemoryConfiguration(operations: 10)
    let baseline = try reportMemory(configuration: configuration, events: 0, bytes: 0)
    let candidate = try reportMemory(identity: .init(), configuration: configuration, events: 5, bytes: 75)
    let budgets = try ComparisonBudgets.parse([
        "--max-slowdown-percent", "5",
        "--max-extra-allocations-per-operation", "0.5",
        "--max-extra-bytes-per-operation", "7.4999999999999999999",
    ])
    func verdict(_ candidate: MemoryDocument) throws -> GateVerdict {
        try GateVerdict(
            comparison: SavedRunComparison(
                baseline: .init(name: "baseline.json", data: baseline.json()),
                candidate: .init(name: "candidate.json", data: candidate.json())
            ),
            budgets: budgets,
            baseline: "baseline.json",
            candidate: "candidate.json"
        )
    }

    let result = try verdict(candidate)
    #expect(result.status == .regression)
    #expect(result.rows.map(\.status) == [.inconclusive, .pass, .regression])
    #expect(result.rows[2].allocation?.maximumIncreasePerOperation == "7.4999999999999999999")
    #expect(result.rows[2].allocation?.candidateTotal == "75")
    #expect(result.rows[2].allocation?.deltaTotal == "75")
    #expect(result.rows[2].allocation?.operations == "10")

    let combined = try JSONSerialization.data(withJSONObject: bundle(timing: reportTiming().json(), memory: baseline.json()))
    let html = try BenchmarkReport.html(
        baseline: .init(name: "baseline.json", data: combined),
        candidate: .init(name: "candidate.json", data: candidate.json()),
        budgets: budgets
    )
    let page = String(decoding: html, as: UTF8.self)
    #expect(page.contains("Gate verdict: <span class=\"pill regression\">regression</span>"))
    #expect(page.contains("Requested bytes/op") && page.contains("Observed increase exceeds the budget"))
    #expect(page.contains("Both inputs must contain complete timing results"))

    let incompatible = try reportMemory(identity: .init(), configuration: .init(operations: 11), events: 5, bytes: 75)
    let withheld = try verdict(incompatible)
    #expect(withheld.status == .inconclusive)
    #expect(withheld.rows.last?.allocation?.deltaTotal == nil)
    #expect(withheld.rows.last?.reason.contains("collection settings differ") == true)
}
