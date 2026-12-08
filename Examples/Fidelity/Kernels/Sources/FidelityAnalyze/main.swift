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

// Usage: fidelity-analyze RESULTS [OUTPUT]
//
// RESULTS holds one directory per toolchain, each written by collect.sh.
// Writes OUTPUT/summary.md (default RESULTS/summary.md) and
// OUTPUT/observations.csv with one row per process-level observation.

import Foundation

// MARK: - Thresholds

/// A ratio within this distance of 1 is a practical tie. Chosen before the
/// full matrix was collected, after the exploratory probe.
let tieThreshold = 0.05
/// The improvement a contender needs before an optimization is accepted.
let acceptanceThreshold = 0.10

// MARK: - Loading

struct Run {
    /// The collection directory, e.g. `6.3.3` or `6.3.3+supplement`.
    let source: String
    /// The toolchain, from the directory name before any `+`.
    let toolchain: String
    let index: Int
    let kind: String
    let configuration: String
    let kernel: String
    let repetition: Int
    let directory: URL
}

func jsonLines(_ url: URL) -> [[String: Any]] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.split(separator: "\n").compactMap { line in
        guard line.hasPrefix("{") else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }
}

func jsonObject(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

/// Reads JSON numbers and Criterion's decimal-string integers.
func number(_ value: Any?) -> Double? {
    switch value {
    case let value as NSNumber: value.doubleValue
    case let value as String: Double(value)
    default: nil
    }
}

func dig(_ value: Any?, _ path: String...) -> Any? {
    var current = value
    for key in path {
        current = (current as? [String: Any])?[key]
    }
    return current
}

// MARK: - Statistics

func median(_ values: [Double]) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return .nan }
    let middle = sorted.count / 2
    return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
}

struct SplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func index(_ count: Int) -> Int {
        Int(next() % UInt64(count))
    }
}

struct Ratio {
    let value: Double
    let lower: Double
    let upper: Double

    /// Median of `numerator` over median of `denominator`, with a percentile
    /// bootstrap that resamples processes independently in each group.
    init?(_ numerator: [Double], _ denominator: [Double], seed: UInt64 = 0x5EED) {
        guard !numerator.isEmpty, !denominator.isEmpty else { return nil }
        value = median(numerator) / median(denominator)
        var generator = SplitMix64(state: seed)
        var draws: [Double] = []
        for _ in 0 ..< 2000 {
            let top = numerator.map { _ in numerator[generator.index(numerator.count)] }
            let bottom = denominator.map { _ in denominator[generator.index(denominator.count)] }
            draws.append(median(top) / median(bottom))
        }
        draws.sort()
        lower = draws[49]
        upper = draws[1949]
    }

    init(value: Double, lower: Double, upper: Double) {
        self.value = value
        self.lower = lower
        self.upper = upper
    }

    var text: String {
        String(format: "%.3f (%.3f–%.3f)", value, lower, upper)
    }
}

func format(_ value: Double?, _ digits: Int = 1) -> String {
    guard let value, value.isFinite else { return "–" }
    return String(format: "%.\(digits)f", value)
}

func microseconds(_ nanoseconds: Double?) -> String {
    guard let nanoseconds, nanoseconds.isFinite else { return "–" }
    return nanoseconds >= 100_000 ? format(nanoseconds / 1000, 0) : format(nanoseconds / 1000, 2)
}

func mebibytes(_ bytes: Double?) -> String {
    guard let bytes, bytes.isFinite else { return "–" }
    return format(bytes / 1_048_576, 1)
}

/// Classifies a contender/baseline time ratio. An alternative is worth adopting
/// when its whole interval shows it at least `acceptanceThreshold` faster; a
/// tie needs the whole interval inside the tie band.
func verdict(_ ratio: Ratio) -> String {
    if ratio.upper <= 1 - acceptanceThreshold { return "contender ≥10% faster" }
    if ratio.lower >= 1 / (1 - acceptanceThreshold) { return "baseline ≥10% faster" }
    if ratio.lower >= 1 - tieThreshold, ratio.upper <= 1 + tieThreshold { return "tie" }
    if ratio.upper < 1 - tieThreshold {
        return ratio.lower > 1 - acceptanceThreshold ? "contender faster, <10%" : "contender faster, 10% uncertain"
    }
    if ratio.lower > 1 + tieThreshold {
        return ratio.upper < 1 / (1 - acceptanceThreshold) ? "baseline faster, <10%" : "baseline faster, 10% uncertain"
    }
    return "unresolved"
}

// MARK: - Observations

struct Observations {
    var runs: [Run] = []
    /// Per-process fixed-work ns/op, keyed by toolchain, configuration, kernel.
    var fixed: [String: [Double]] = [:]
    /// Per-process harness estimates in ns/op.
    var harness: [String: [Double]] = [:]
    var suite: [String: [Double]] = [:]
    /// Contender/baseline ratios, keyed by toolchain, configuration, comparison.
    var compare: [String: [Ratio]] = [:]
    var values: [String: [Double]] = [:]
    var digests: [String: Set<String>] = [:]
    var inconsistent: [String] = []
    var threads: [String: [String: Int]] = [:]
    var csv: [String] = ["source,toolchain,kind,configuration,kernel,repetition,run,metric,value"]

    static func key(_ parts: String...) -> String {
        parts.joined(separator: "|")
    }

    mutating func record(_ run: Run, _ metric: String, _ value: Double, kernel: String? = nil) {
        let name = kernel ?? run.kernel
        values[Self.key(run.toolchain, run.kind, run.configuration, name, metric), default: []].append(value)
        csv.append(
            "\(run.source),\(run.toolchain),\(run.kind),\(run.configuration),\(name),\(run.repetition),"
                + "\(run.index),\(metric),\(value)"
        )
    }

    func value(_ toolchain: String, _ kind: String, _ configuration: String, _ kernel: String, _ metric: String)
        -> [Double]
    {
        values[Self.key(toolchain, kind, configuration, kernel, metric)] ?? []
    }
}

func load(_ root: URL) throws -> (
    toolchains: [String: [String]],
    kernels: [[String: Any]],
    comparisons: [(group: String, baseline: String, contender: String)],
    observations: Observations
) {
    let manager = FileManager.default
    let sources = try manager.contentsOfDirectory(atPath: root.path)
        .filter { manager.fileExists(atPath: root.appending(path: "\($0)/runs").path) }
        .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    var toolchains: [String: [String]] = [:]
    var kernels: [[String: Any]] = []
    var comparisons: [(group: String, baseline: String, contender: String)] = []
    var observations = Observations()

    for source in sources {
        let toolchain = String(source.split(separator: "+").first ?? Substring(source))
        toolchains[toolchain, default: []].append(source)
        let base = root.appending(path: source)
        // The most complete catalog decides kernel order.
        let catalog = jsonLines(base.appending(path: "environment/kernels.jsonl"))
        if catalog.count > kernels.count {
            kernels = catalog
        }
        for comparison in loadComparisons(root, source)
            where !comparisons.contains(where: { $0.group == comparison.group })
        {
            comparisons.append(comparison)
        }
        for name in try manager.contentsOfDirectory(atPath: base.appending(path: "runs").path).sorted() {
            let directory = base.appending(path: "runs/\(name)")
            guard
                let meta = jsonObject(directory.appending(path: "run.json")),
                let kind = meta["kind"] as? String,
                let configuration = meta["configuration"] as? String,
                configuration.hasPrefix("plain/") || configuration.hasPrefix("criterion/"),
                let kernel = meta["kernel"] as? String,
                let repetition = number(meta["repetition"]),
                let index = number(meta["index"])
            else { continue }
            let document = configuration == "criterion/timing" && kind != "fixed"
                ? jsonObject(directory.appending(path: "criterion.json"))
                : nil
            let run = Run(
                source: source,
                toolchain: toolchain,
                index: Int(index),
                kind: kind,
                configuration: document.map(criterionConfiguration) ?? configuration,
                kernel: kernel,
                repetition: Int(repetition),
                directory: directory
            )
            observations.runs.append(run)
            loadRun(run, document: document, into: &observations)
        }
    }
    return (toolchains, kernels, comparisons, observations)
}

/// Criterion timing documents that record a process policy other than fresh
/// workers, or none, form their own configuration, so that policies never pool.
/// Documents from before fresh timing workers record none.
func criterionConfiguration(_ document: [String: Any]) -> String {
    switch document["processPolicy"] as? String {
    case "freshWorkers": "criterion/timing"
    case let policy?: "criterion/timing \(policy)"
    case nil: "criterion/timing unrecorded"
    }
}

/// Loads one run's observations. `document` is the run's Criterion timing document.
func loadRun(_ run: Run, document: [String: Any]?, into observations: inout Observations) {
    let directory = run.directory
    for external in jsonLines(directory.appending(path: "external.jsonl")) {
        for metric in ["wall_ns", "peak_rss_bytes", "minor_faults", "exit"] {
            if let value = number(external[metric]) {
                observations.record(run, "external_\(metric)", value)
            }
        }
    }
    for record in jsonLines(directory.appending(path: "stderr.txt")) where record["record"] as? String == "thread" {
        let role = "\(record["thread"] ?? "?")/\(record["threads"] ?? "?")"
        observations.threads[Observations.key(run.source, run.kind, run.configuration), default: [:]][role, default: 0]
            += 1
    }

    switch run.kind {
    case "fixed":
        var perOperation: [Double] = []
        for record in jsonLines(directory.appending(path: "stdout.txt")) {
            switch record["record"] as? String {
            case "sample":
                guard let elapsed = number(record["elapsed_ns"]), let operations = number(record["operations"])
                else { continue }
                perOperation.append(elapsed / operations)
                let digest = record["digest"] as? String ?? "?"
                observations.digests[Observations.key(run.toolchain, run.kernel), default: []].insert(digest)
                if record["consistent"] as? Bool != true {
                    observations.inconsistent.append("\(run.toolchain) \(run.configuration) \(run.kernel)")
                }
                let role = "\(record["thread"] ?? "?")"
                if record["sample"] as? Int == 0 {
                    observations.threads[
                        Observations.key(run.source, run.kind, run.configuration),
                        default: [:]
                    ][role, default: 0] += 1
                }
            case "process":
                if let peak = number(record["peak_rss_bytes"]) {
                    observations.record(run, "internal_peak_rss_bytes", peak)
                }
            default:
                break
            }
        }
        if !perOperation.isEmpty {
            let value = median(perOperation)
            observations.fixed[Observations.key(run.toolchain, run.configuration, run.kernel), default: []]
                .append(value)
            observations.record(run, "fixed_ns_per_op", value)
        }

    case "harness", "suite":
        for benchmark in document?["benchmarks"] as? [[String: Any]] ?? [] {
            guard
                let name = benchmark["name"] as? String,
                !name.hasPrefix("compare/"),
                let slope = number(
                    dig(benchmark, "outcome", "result", "statistics", "regression", "fit", "slopeNanoseconds")
                )
            else { continue }
            if run.kind == "harness", name != run.kernel { continue }
            let key = Observations.key(run.toolchain, run.configuration, name)
            if run.kind == "harness" {
                observations.harness[key, default: []].append(slope)
            } else {
                observations.suite[key, default: []].append(slope)
            }
            observations.record(run, "estimate_ns_per_op", slope, kernel: name)
        }

    case "memory":
        let document = jsonObject(directory.appending(path: "criterion-memory.json"))
        for record in document?["records"] as? [[String: Any]] ?? [] {
            let result = record["result"]
            guard let operations = number(dig(result, "configuration", "operations")), operations > 0 else { continue }
            if let events = number(dig(result, "allocationEvents")) {
                observations.record(run, "events_per_op", events / operations)
            }
            if let bytes = number(dig(result, "requestedBytes")) {
                observations.record(run, "requested_bytes_per_op", bytes / operations)
            }
            // Keep historical fidelity runs readable by this analysis tool.
            let peakRSS = dig(record["residentWorker"], "processPeakResidentBytes") ?? dig(result, "processPeakResidentBytes")
            if let peak = number(peakRSS) {
                observations.record(run, "process_peak_rss_bytes", peak)
            }
            if let heap = number(dig(result, "heap", "value", "peakAdditionalBytes")) {
                observations.record(run, "peak_additional_heap_bytes", heap)
            }
            observations.record(run, "operations", operations)
        }

    case "rss":
        let processPeak: Any?
        let baseline: Any?
        let windowPeak: Any?
        if run.configuration == "criterion/worker-rss" {
            let document = jsonObject(directory.appending(path: "criterion-memory.json"))
            guard let records = document?["records"] as? [[String: Any]] else { return }
            guard records.count == 1, let record = records.first,
                  dig(record, "descriptor", "name") as? String == run.kernel
            else {
                let names = records.map { dig($0, "descriptor", "name") as? String ?? "(unnamed)" }
                let message = "\(directory.path): expected one RSS record for \(run.kernel), found \(names)\n"
                FileHandle.standardError.write(Data(message.utf8))
                return
            }
            let worker = record["residentWorker"]
            processPeak = dig(worker, "processPeakResidentBytes")
            baseline = dig(worker, "window", "value", "baselineBytes")
            windowPeak = dig(worker, "window", "value", "peakBytes")
        } else {
            let record = jsonLines(directory.appending(path: "stdout.txt")).first { $0["record"] as? String == "resident" }
            processPeak = record?["process_peak_bytes"]
            baseline = record?["baseline_bytes"]
            windowPeak = record?["window_peak_bytes"]
        }
        if let peak = number(processPeak) {
            observations.record(run, "process_peak_rss_bytes", peak)
        }
        if let baseline = number(baseline), let peak = number(windowPeak) {
            observations.record(run, "rss_entry_bytes", baseline)
            observations.record(run, "rss_peak_increase_bytes", peak - baseline)
        }

    case "compare":
        for estimate in document?["comparisonEstimates"] as? [[String: Any]] ?? [] {
            // Criterion reports baseline/contender time; invert to contender/baseline.
            guard
                let value = number(dig(estimate, "estimate", "median")),
                let lower = number(dig(estimate, "estimate", "lower")),
                let upper = number(dig(estimate, "estimate", "upper"))
            else { continue }
            let ratio = Ratio(value: 1 / value, lower: 1 / upper, upper: 1 / lower)
            observations.compare[Observations.key(run.toolchain, run.configuration, run.kernel), default: []]
                .append(ratio)
            observations.record(run, "contender_over_baseline", 1 / value)
        }

    default:
        break
    }
}

// MARK: - Report

func table(_ header: [String], _ rows: [[String]]) -> String {
    var text = "| " + header.joined(separator: " | ") + " |\n"
    text += "|" + header.map { _ in " --- |" }.joined() + "\n"
    for row in rows {
        text += "| " + row.joined(separator: " | ") + " |\n"
    }
    return text
}

/// Decision pairs recorded by collect.sh from the kernel catalog.
func loadComparisons(_ root: URL, _ toolchain: String) -> [(group: String, baseline: String, contender: String)] {
    let url = root.appending(path: "\(toolchain)/environment/comparisons.txt")
    let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").compactMap { line in
        let fields = line.split(separator: " ").map(String.init)
        return fields.count == 3 ? (fields[0], fields[1], fields[2]) : nil
    }
}

func report(
    root: URL,
    toolchains: [String: [String]],
    kernels: [[String: Any]],
    comparisons: [(group: String, baseline: String, contender: String)],
    observations: Observations
) -> String {
    let names = kernels.compactMap { $0["kernel"] as? String }
    var text = "# Fidelity results\n\n"
    text += "Generated by fidelity-analyze from `\(root.lastPathComponent)`. Times are ns/op medians across "
        + "fresh processes; ratios are medians over the plain main-thread reference with 95% percentile "
        + "bootstrap intervals over processes. Ties are within ±\(Int(tieThreshold * 100))%. Criterion timing "
        + "documents that record a process policy other than fresh workers, or none, appear separately under that "
        + "policy or `unrecorded`.\n\n"

    let ordered = toolchains.keys.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
    for toolchain in ordered {
        text += "## Swift \(toolchain)\n\n"
        for source in toolchains[toolchain] ?? [] {
            text += validity(source: source, names: names, root: root, observations: observations)
        }
        text += linkage(toolchain: toolchain, names: names, observations: observations)
        text += estimates(toolchain: toolchain, names: names, observations: observations)
        text += memory(toolchain: toolchain, kernels: kernels, observations: observations)
        text += decisions(toolchain: toolchain, comparisons: comparisons, observations: observations)
        text += crossover(toolchain: toolchain, comparisons: comparisons, observations: observations)
        text += suiteOrder(toolchain: toolchain, names: names, observations: observations)
    }
    if ordered.count > 1 {
        text += transition(toolchains: ordered.reversed(), names: names, observations: observations)
    }
    return text
}

func fixedConfigurations(_ toolchain: String, _ observations: Observations) -> [String] {
    let preferred = [
        "plain/main",
        "plain/secondary",
        "criterion/timing",
        "criterion/memory",
    ]
    let present = Set(observations.runs.filter { $0.toolchain == toolchain && $0.kind == "fixed" }.map(\.configuration))
    return preferred.filter(present.contains)
}

/// Criterion timing configurations measured on any of the toolchains, one per
/// recorded process policy; `criterion/timing` alone when none was measured.
func criterionTiming(_ toolchains: String..., observations: Observations) -> [String] {
    let present = Set(
        observations.runs.filter { toolchains.contains($0.toolchain) && $0.kind != "fixed" }.map(\.configuration)
    )
    let configurations = present.filter { $0.hasPrefix("criterion/timing") }.sorted()
    return configurations.isEmpty ? ["criterion/timing"] : configurations
}

/// A column label, such as `Criterion` or `Criterion unrecorded`.
func label(_ configuration: String) -> String {
    configuration.replacingOccurrences(of: "criterion/timing", with: "Criterion")
}

func validity(source: String, names: [String], root: URL, observations: Observations) -> String {
    var text = "### Validity of `\(source)`\n\n"
    let runs = observations.runs.filter { $0.source == source }
    let toolchain = runs.first?.toolchain ?? source
    let failures = (try? String(contentsOf: root.appending(path: "\(source)/failures.txt"), encoding: .utf8)) ?? ""
    let nonzero = runs.filter { run in
        observations.value(run.toolchain, run.kind, run.configuration, run.kernel, "external_exit").contains { $0 != 0 }
    }
    text += "- \(runs.count) runs; \(failures.split(separator: "\n").count) recorded failures; "
        + "\(nonzero.count) kernel/configuration cells with a nonzero exit.\n"
    var cells: [String: Int] = [:]
    for run in runs {
        cells[Observations.key(run.kind, run.configuration, run.kernel), default: 0] += 1
    }
    for kind in Set(runs.map(\.kind)).sorted() {
        let counts = cells.filter { $0.key.hasPrefix(kind + "|") }.values
        text += "- \(kind): \(counts.min() ?? 0)–\(counts.max() ?? 0) processes per cell.\n"
    }
    let balanceURL = root.appending(path: "\(source)/environment/plan-balance.txt")
    if let balance = try? String(contentsOf: balanceURL, encoding: .utf8) {
        let deviations = balance.split(separator: "\n").compactMap { line -> Double? in
            guard let range = line.range(of: ", ") else { return nil }
            return Double(line[range.upperBound...].split(separator: " ").first ?? "")
        }
        let worst = deviations.map(abs).max() ?? 0
        text += "- Run order: \(deviations.count) repetition and configuration groups; the largest mean-position "
            + "deviation from uniform was \(format(worst, 1)) standard errors.\n"
    }

    let measured = names.filter { observations.digests[Observations.key(toolchain, $0)] != nil }
    let agreeing = measured.filter { observations.digests[Observations.key(toolchain, $0)]?.count == 1 }
    text += "- Output digests: \(agreeing.count) of \(measured.count) kernels produced one digest across every "
        + "fixed-work process and executable for this toolchain; "
        + "\(observations.inconsistent.filter { $0.hasPrefix(toolchain + " ") }.count) samples had a per-operation "
        + "digest change.\n"

    let codeURL = root.appending(path: "\(source)/environment/kernel-code.txt")
    if let code = try? String(contentsOf: codeURL, encoding: .utf8) {
        var hot: [String: Set<String>] = [:]
        var presence: [String: Set<String>] = [:]
        var executables: Set<String> = []
        for line in code.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count == 3 else { continue }
            let symbol = String(fields[1])
            let isHot = [
                "V3run",
                "heatStep",
                "heatChecksum",
                "TreeNode",
                "ArenaNode",
                "ListNode",
                "NeighborLists",
                "neighborCandidate",
                "isNeighbor",
            ]
            .contains { symbol.contains($0) } || (symbol.contains("7measure") && symbol.contains("Tg5"))
            guard isHot else { continue }
            executables.insert(String(fields[0]))
            hot[symbol, default: []].insert(String(fields[2]))
            presence[symbol, default: []].insert(String(fields[0]))
        }
        let identical = hot.keys.filter { hot[$0]?.count == 1 && presence[$0]?.count == executables.count }
        let differing = hot.keys.filter { !identical.contains($0) }.sorted()
        text += "- Kernel code: \(identical.count) of \(hot.count) hot functions (run methods, their "
            + "specializations, stencil, tree, list, neighbor and specialized fixed-work loops) are present in all "
            + "\(executables.count) executables with identical normalized machine code"
        text += differing.isEmpty ? ".\n" : "; differing or missing: \(differing.joined(separator: ", ")).\n"
    }

    var placement: [String] = []
    for (key, roles) in observations.threads.sorted(by: { $0.key < $1.key }) where key.hasPrefix(source + "|") {
        let parts = key.split(separator: "|")
        let summary = roles.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", ")
        placement.append("\(parts[1]) \(parts[2]): \(summary)")
    }
    text += "- Thread placement (role/process thread count where reported): " + placement.joined(separator: "; ")
        + ".\n\n"
    return text
}

func linkage(toolchain: String, names: [String], observations: Observations) -> String {
    let configurations = fixedConfigurations(toolchain, observations)
    var text = "### Same fixed-work loop inside each executable\n\n"
    text += "The shared loop times a fixed operation count inside each executable, before any harness code runs. "
        + "Columns after the first are ratios to plain on the main thread.\n\n"
    var rows: [[String]] = []
    for kernel in names {
        let reference = observations.fixed[Observations.key(toolchain, "plain/main", kernel)] ?? []
        var row = [kernel, microseconds(median(reference))]
        for configuration in configurations.dropFirst() {
            let values = observations.fixed[Observations.key(toolchain, configuration, kernel)] ?? []
            row.append(Ratio(values, reference)?.text ?? "–")
        }
        rows.append(row)
    }
    text += table(["kernel", "plain µs/op"] + configurations.dropFirst(), rows) + "\n"
    return text
}

func estimates(toolchain: String, names: [String], observations: Observations) -> String {
    var text = "### Harness estimates against plain execution\n\n"
    text += "Criterion estimates time per operation by fitting a line to the measured batches. Ratios "
        + "compare that estimate with the plain loop on the main thread and on a secondary thread.\n\n"
    let configurations = criterionTiming(toolchain, observations: observations)
    var rows: [[String]] = []
    for kernel in names {
        let main = observations.fixed[Observations.key(toolchain, "plain/main", kernel)] ?? []
        let secondary = observations.fixed[Observations.key(toolchain, "plain/secondary", kernel)] ?? []
        var row = [kernel, microseconds(median(main)), microseconds(median(secondary))]
        for configuration in configurations {
            let values = observations.harness[Observations.key(toolchain, configuration, kernel)] ?? []
            row.append(microseconds(median(values)))
            row.append(Ratio(values, main).map { format($0.value, 3) } ?? "–")
            row.append(Ratio(values, secondary).map { format($0.value, 3) } ?? "–")
        }
        rows.append(row)
    }
    let header = ["kernel", "plain main µs", "plain secondary µs"]
        + configurations.flatMap { ["\(label($0)) µs", "÷ main", "÷ secondary"] }
    text += table(header, rows) + "\n"
    return text
}

func memory(toolchain: String, kernels: [[String: Any]], observations: Observations) -> String {
    var text = "### Memory accounting\n\n"
    text += "Expected allocations and bytes come from the kernel source. Measured totals are divided by "
        + "the operation count. Peak RSS includes process startup.\n\n"
    var rows: [[String]] = []
    for description in kernels {
        guard let kernel = description["kernel"] as? String else { continue }
        let expectedAllocations = number(description["expected_allocations"])
        let expectedBytes = number(description["expected_requested_bytes"])
        let events = median(observations.value(toolchain, "memory", "criterion/memory", kernel, "events_per_op"))
        let bytes = median(
            observations.value(toolchain, "memory", "criterion/memory", kernel, "requested_bytes_per_op")
        )
        let plainRSS = median(observations.value(toolchain, "fixed", "plain/main", kernel, "internal_peak_rss_bytes"))
        let criterionRSS = median(
            observations.value(toolchain, "memory", "criterion/memory", kernel, "process_peak_rss_bytes")
        )
        rows.append([
            kernel,
            format(expectedAllocations, 0),
            format(events, 3),
            format(expectedBytes, 0),
            format(bytes, 1),
            mebibytes(plainRSS),
            mebibytes(criterionRSS),
        ])
    }
    text += table(
        [
            "kernel",
            "expected allocs/op",
            "Criterion events/op",
            "expected bytes/op",
            "Criterion bytes/op",
            "plain RSS MiB",
            "Criterion memory worker RSS MiB",
        ],
        rows
    ) + "\n"
    return text
}

func decisions(
    toolchain: String,
    comparisons: [(group: String, baseline: String, contender: String)],
    observations: Observations
) -> String {
    var text = "### Decisions\n\n"
    text += "Each row is contender time over baseline time for one way of measuring. Verdicts use the 95% "
        + "interval: one alternative is worth adopting when the whole interval shows it at least "
        + "\(Int(acceptanceThreshold * 100))% faster, and a tie needs the whole interval within "
        + "±\(Int(tieThreshold * 100))%.\n\n"
    let criterion = criterionTiming(toolchain, observations: observations)
    for comparison in comparisons {
        text += "**\(comparison.group)**: `\(comparison.contender)` over `\(comparison.baseline)`\n\n"
        var rows: [[String]] = []
        func add(_ lens: String, _ ratio: Ratio?) {
            guard let ratio else { return }
            rows.append([lens, ratio.text, verdict(ratio)])
        }
        for configuration in fixedConfigurations(toolchain, observations) {
            add(
                "fixed loop, \(configuration)",
                Ratio(
                    observations.fixed[Observations.key(toolchain, configuration, comparison.contender)] ?? [],
                    observations.fixed[Observations.key(toolchain, configuration, comparison.baseline)] ?? []
                )
            )
        }
        for configuration in criterion {
            add(
                "harness, isolated processes, \(configuration)",
                Ratio(
                    observations.harness[Observations.key(toolchain, configuration, comparison.contender)] ?? [],
                    observations.harness[Observations.key(toolchain, configuration, comparison.baseline)] ?? []
                )
            )
        }
        for configuration in criterion {
            let key = Observations.key(toolchain, configuration, "compare/\(comparison.group)")
            let matched = observations.compare[key] ?? []
            add("\(label(configuration)) matched-round comparison", Ratio(matched.map(\.value), [1]))
        }
        for configuration in criterion {
            add(
                "whole suite, \(configuration)",
                Ratio(
                    observations.suite[Observations.key(toolchain, configuration, comparison.contender)] ?? [],
                    observations.suite[Observations.key(toolchain, configuration, comparison.baseline)] ?? []
                )
            )
        }
        text += table(["measurement", "contender / baseline", "verdict"], rows) + "\n"
    }
    return text
}

/// The neighbor-list sweep as one table: where does compressed (recompute)
/// overtake nested (allocate) under each way of measuring?
func crossover(
    toolchain: String,
    comparisons: [(group: String, baseline: String, contender: String)],
    observations: Observations
) -> String {
    let sweep = comparisons.filter { $0.group.hasPrefix("neighbors-") }
    let present = sweep.filter {
        !(observations.fixed[Observations.key(toolchain, "plain/main", $0.baseline)] ?? []).isEmpty
    }
    guard !present.isEmpty else { return "" }
    var text = "### Crossover: compressed over nested neighbor lists\n\n"
    text += "Compressed time over nested time as the per-candidate cost grows. Below 1, recomputing beats "
        + "allocating. `compressed` or `nested` names a layout at least "
        + "\(Int(acceptanceThreshold * 100))% faster across the whole interval. `<10%` denotes a smaller resolved "
        + "difference, `10%?` an interval that crosses the acceptance threshold, "
        + "`tie` an interval within ±\(Int(tieThreshold * 100))%, and `?` an unresolved one.\n\n"
    let criterion = criterionTiming(toolchain, observations: observations).map { (label($0), "harness", $0) }
    let lenses: [(String, String, String)] = [
        ("plain main", "fixed", "plain/main"),
        ("plain secondary", "fixed", "plain/secondary"),
    ] + criterion
    var rows: [[String]] = []
    for comparison in present {
        var row = [String(comparison.group.dropFirst("neighbors-".count))]
        for (_, kind, configuration) in lenses {
            let source = kind == "fixed" ? observations.fixed : observations.harness
            guard
                let ratio = Ratio(
                    source[Observations.key(toolchain, configuration, comparison.contender)] ?? [],
                    source[Observations.key(toolchain, configuration, comparison.baseline)] ?? []
                )
            else {
                row.append("–")
                continue
            }
            let label = switch verdict(ratio) {
            case "contender ≥10% faster": "compressed"
            case "baseline ≥10% faster": "nested"
            case "contender faster, <10%": "compressed <10%"
            case "baseline faster, <10%": "nested <10%"
            case "contender faster, 10% uncertain": "compressed 10%?"
            case "baseline faster, 10% uncertain": "nested 10%?"
            case "tie": "tie"
            default: "?"
            }
            row.append("\(format(ratio.value, 3)) \(label)")
        }
        rows.append(row)
    }
    text += table(["cost"] + lenses.map(\.0), rows) + "\n"
    return text
}

func suiteOrder(toolchain: String, names: [String], observations: Observations) -> String {
    var text = "### Whole-suite runs against isolated runs\n\n"
    let criterion = criterionTiming(toolchain, observations: observations)
    let policies = criterion.map { configuration in
        switch configuration {
        case "criterion/timing": "Criterion runs each case in a fresh worker."
        case "criterion/timing inProcess": "Criterion inProcess runs the suite in declaration order in one process."
        case "criterion/timing unrecorded": "Criterion unrecorded documents record no process policy."
        default: "\(label(configuration)) documents record that process policy."
        }
    }
    text += "Ratios compare Criterion's whole-suite command with commands selecting one kernel in the same "
        + "configuration. " + policies.joined(separator: " ") + "\n\n"
    let configurations = criterion
    var rows: [[String]] = []
    for kernel in names {
        var row = [kernel]
        for configuration in configurations {
            let suite = observations.suite[Observations.key(toolchain, configuration, kernel)] ?? []
            let isolated = observations.harness[Observations.key(toolchain, configuration, kernel)] ?? []
            row.append(Ratio(suite, isolated)?.text ?? "–")
            let range = "\(microseconds(suite.min()))–\(microseconds(suite.max()))"
            row.append(suite.isEmpty ? "–" : range)
        }
        rows.append(row)
    }
    let header = ["kernel"]
        + configurations.flatMap { ["\(label($0)) suite ÷ isolated", "\(label($0)) suite µs range"] }
    text += table(header, rows) + "\n"
    return text
}

func transition(toolchains: [String], names: [String], observations: Observations) -> String {
    guard let older = toolchains.first, let newer = toolchains.last else { return "" }
    var text = "## Toolchain transition: Swift \(newer) over Swift \(older)\n\n"
    text += "Ratios of the newer toolchain's time to the older one for the same kernel. A harness that changes "
        + "allocator or instrumentation between toolchains reports a different transition from plain execution.\n\n"
    let criterion = criterionTiming(older, newer, observations: observations)
    let columns = [("fixed", "plain/main"), ("fixed", "plain/secondary")]
        + criterion.map { ("harness", $0) }
    var rows: [[String]] = []
    for kernel in names {
        var row = [kernel]
        for (kind, configuration) in columns {
            let source = kind == "fixed" ? observations.fixed : observations.harness
            row.append(
                Ratio(
                    source[Observations.key(newer, configuration, kernel)] ?? [],
                    source[Observations.key(older, configuration, kernel)] ?? []
                )?.text ?? "–"
            )
        }
        rows.append(row)
    }
    let header = ["kernel", "plain main", "plain secondary"]
        + criterion.map(label)
    text += table(header, rows) + "\n"
    return text
}

// MARK: - Main

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    print("usage: fidelity-analyze RESULTS [OUTPUT]")
    exit(2)
}

let root = URL(fileURLWithPath: arguments[1])
let output = URL(fileURLWithPath: arguments.count >= 3 ? arguments[2] : arguments[1])
let (toolchains, kernels, comparisons, observations) = try load(root)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
try report(root: root, toolchains: toolchains, kernels: kernels, comparisons: comparisons, observations: observations)
    .write(to: output.appending(path: "summary.md"), atomically: true, encoding: .utf8)
try (observations.csv.joined(separator: "\n") + "\n")
    .write(to: output.appending(path: "observations.csv"), atomically: true, encoding: .utf8)
print("wrote \(output.appending(path: "summary.md").path) from \(observations.runs.count) runs")
