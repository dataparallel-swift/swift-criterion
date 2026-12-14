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

/// An explicit presentation group; membership does not associate benchmark rows.
struct BenchmarkReportGroup: Sendable {
    /// A caller-supplied program or experiment label; repeated labels are allowed.
    let name: String
    /// Sources in display order, including repeated inputs if requested.
    let sources: [BenchmarkReportSource]

    /// Requires a nonblank label and at least one validated source.
    init(name: String, sources: [BenchmarkReportSource]) throws {
        try reportLabel(name)
        guard !sources.isEmpty else { throw BenchmarkPlotError("report group has no inputs: \(name)") }
        self.name = name
        self.sources = sources
    }
}

/// Composes independent saved evidence into a self-contained interactive report.
enum BenchmarkReport {
    /// Builds HTML without running benchmarks, pooling samples or matching rows.
    ///
    /// Each timing document opens with an overview chart and summary table, followed
    /// by recorded comparisons and one card per benchmark with its distribution and
    /// fit charts. Further diagnostics and raw evidence are collapsed. Memory tables
    /// remain separate within each document and group. Source downloads preserve
    /// exact input bytes; plot specifications from ``BenchmarkPlots`` are embedded
    /// unchanged and downloadable.
    ///
    /// - Parameters:
    ///   - groups: Nonempty presentation groups, in caller order.
    ///   - title: Nonblank report title.
    ///   - renderer: Compatible converter, required only when any chart is available.
    /// - Returns: Offline HTML with one bundled runtime and no external resources.
    /// - Throws: Invalid composition, plot preparation or renderer failures.
    static func html(
        groups: [BenchmarkReportGroup],
        title: String = "Criterion report",
        renderer: VLConvertRenderer? = nil
    ) throws -> Data {
        try reportLabel(title)
        guard !groups.isEmpty else { throw BenchmarkPlotError("report has no groups") }

        var builder = ReportBuilder()
        var navigation = ""
        let single = groups.count == 1
        for (index, group) in groups.enumerated() {
            let anchor = "group-\(index + 1)"
            navigation += "<li><a href=\"#\(anchor)\">\(escape(group.name))</a></li>"
            builder.body += "<section class=\"group\" id=\"\(anchor)\">"
            // A lone group named after the report would only repeat the title.
            if !single || group.name != title {
                builder.body += "<h2>\(escape(group.name))</h2>"
            }
            for source in group.sources {
                try builder.append(source)
            }
            builder.body += "</section>"
        }

        let documents = builder.documentIndex
        let summary = "\(documents) evidence document\(documents == 1 ? "" : "s")"
            + (single ? "" : " in \(groups.count) groups")
        return try render(
            builder,
            title: title,
            summary: summary,
            renderer: renderer,
            navigation: single ? "" : "<nav aria-label=\"Report groups\"><ul>\(navigation)</ul></nav>",
            footer: """
            Evidence documents describe separate measurements; grouping does not assert that rows
            correspond or are comparable, and no cross-document estimates are calculated.
            Distributions describe batch averages, not individual invocation latency.
            """
        )
    }

    /// Compares each measurement kind shared by the two sources and embeds both
    /// original inputs. When a kind exists on only one side, the report names it.
    /// Load a renderer to add an offline interactive chart when timing ratios exist.
    ///
    /// With a budget, the report also presents the regression gate verdict.
    /// An absent measurement kind without a budget, invalid evidence, or renderer failures throw.
    static func html(
        baseline: BenchmarkReportSource,
        candidate: BenchmarkReportSource,
        title: String? = nil,
        budgets: ComparisonBudgets? = nil,
        loadRenderer: () throws -> VLConvertRenderer? = { nil }
    ) throws -> Data {
        var builder = ReportBuilder()
        let budgets = budgets.flatMap { $0.isEnabled ? $0 : nil }
        try budgets?.validateEvidence(baseline: baseline, candidate: candidate)
        let comparison = try SavedRunComparison(
            baseline: baseline, candidate: candidate, allowMissingEvidence: budgets != nil,
            timingGate: budgets?.maxSlowdownPercent != nil
        )
        let canChart = comparison.sections.contains { section in
            guard case let .timing(_, _, timing) = section else { return false }
            return timing.rows.contains { $0.ratio != nil }
        }
        let renderer = canChart ? try loadRenderer() : nil
        let combined = comparison.sections.count == 2
        if let budgets {
            builder.gate(GateVerdict(
                comparison: comparison, budgets: budgets, baseline: baseline.name, candidate: candidate.name
            ))
        }
        if let missing = comparison.missingEvidence {
            builder.body += "<aside class=\"comparison-warning\">\(escape(missing))</aside>"
        }
        for (index, section) in comparison.sections.enumerated() {
            if combined {
                builder.body += "<h2>\(section.kind.capitalized) comparison</h2>"
                builder.body += "<p class=\"lede\">\(escape(section.explanation))</p>"
            }
            switch section {
            case let .timing(a, b, timing):
                builder.beginComparison(
                    baseline,
                    candidate,
                    a.provenance,
                    b.provenance,
                    notices: timing.notices,
                    includeDownloads: index == 0
                )
                if canChart, renderer == nil {
                    builder.body += """
                    <aside class="comparison-warning"><strong>Timing chart omitted.</strong>
                    Install vl-convert 1.9.x and download the baseline and candidate JSON above.
                    Regenerate the report with <code>criterion report --compare baseline-source.json
                    candidate-source.json -o comparison.html --renderer /path/to/vl-convert</code>.
                    Include any original budget flags to reproduce the gate verdict.</aside>
                    """
                }
                builder.crossRun(timing, plot: renderer != nil)
                try builder.endComparison(a.provenance, b.provenance)
            case let .memory(a, b, memory):
                builder.beginComparison(
                    baseline,
                    candidate,
                    a.provenance,
                    b.provenance,
                    notices: memory.notices,
                    baselineStatus: a.status.rawValue,
                    candidateStatus: b.status.rawValue,
                    includeDownloads: index == 0
                )
                builder.crossRunMemory(memory)
                try builder.endComparison(a.provenance, b.provenance)
            }
        }
        if comparison.sections.isEmpty {
            builder.body += "<p class=\"downloads\">"
                + download(baseline.data, filename: "baseline-source.json", label: "Baseline \(baseline.name)")
                + " · " + download(candidate.data, filename: "candidate-source.json", label: "Candidate \(candidate.name)")
                + "</p>"
        }
        let first = comparison.sections.first
        let summary = combined ? "Saved timing and memory comparisons" : first?.explanation ?? "Saved-run comparison"
        let kind = !combined ? first.map { " \($0.kind)" } ?? "" : ""
        let title = title ?? "Criterion\(kind) comparison"
        try reportLabel(title)
        return try render(builder, title: title, summary: summary, renderer: renderer)
    }

    private static func render(
        _ builder: ReportBuilder,
        title: String,
        summary: String,
        renderer: VLConvertRenderer?,
        navigation: String = "",
        footer: String? = nil
    ) throws -> Data {
        var runtime = ""
        var chartCredit = ""
        if !builder.charts.isEmpty {
            guard let renderer else {
                throw BenchmarkPlotError("a vl-convert renderer is required for interactive timing charts")
            }
            runtime = try "<script>\(renderer.browserRuntime())</script>"
            chartCredit = " Charts: vl-convert \(renderer.version), Vega-Lite \(VLConvertRenderer.vegaLiteVersion)."
        }
        let payload = try scriptJSON(builder.charts)
        let html = """
        <!doctype html><html lang="en"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title><style>\(reportStyle)</style></head><body>
        <header class="page"><h1>\(escape(title))</h1><p class="lede">\(escape(summary))</p>\(navigation)</header>
        <noscript><p class="note">JavaScript renders charts and specification downloads. \
        Tables, provenance and source downloads remain available.</p></noscript>
        <main>\(builder.body)</main>
        <footer>\(footer.map { "<p>\(escape($0))</p>" } ?? "")
        <p>Generated by Criterion.\(chartCredit)</p></footer>
        \(runtime)
        <script type="application/json" id="criterion-charts">\(payload)</script>
        <script>\(reportScript)</script></body></html>
        """
        return Data(html.utf8)
    }
}

private struct ReportBuilder {
    var body = ""
    var charts: [[String: Any]] = []
    var documentIndex = 0

    mutating func gate(_ verdict: GateVerdict) {
        let rows = verdict.rows.map { row in
            let warnings = row.warnings.isEmpty ? ""
                : "<details><summary>Warnings</summary>" + noteList(row.warnings) + "</details>"
            return "<tr><th scope=\"row\">\(escape(row.benchmark ?? "—"))</th>"
                + "<td>\(escape(row.metric.label))</td><td>\(badge(row.status))</td>"
                + "<td>\(escape(row.evidenceText))</td><td>\(escape(row.reason))\(warnings)</td></tr>"
        }
        body += "<article class=\"document\" id=\"regression-gate\"><h2>Regression gate</h2>"
            + "<p>Gate verdict: \(badge(verdict.status))</p>"
        if !verdict.warnings.isEmpty {
            body += "<aside class=\"comparison-warning\">" + noteList(verdict.warnings) + "</aside>"
        }
        body += table(["Benchmark", "Metric", "Verdict", "Evidence and budget", "Reason"], numeric: [], rows)
        if !verdict.skippedCases.isEmpty {
            let skipped = verdict.skippedCases.map {
                "\($0.benchmark) · \($0.kind) · \($0.reason.text)"
            }
            body += "<details><summary>Skipped cases</summary>" + noteList(skipped) + "</details>"
        }
        body += "</article>"
    }

    private func badge(_ status: GateVerdict.Status) -> String {
        let variant = switch status {
        case .pass: "strong"
        case .regression: "regression"
        case .inconclusive: "warn"
        }
        return "<span class=\"pill \(variant)\">\(status.rawValue)</span>"
    }

    mutating func beginComparison(
        _ baseline: BenchmarkReportSource,
        _ candidate: BenchmarkReportSource,
        _ baselineProvenance: BenchmarkProvenance,
        _ candidateProvenance: BenchmarkProvenance,
        notices: [BenchmarkRunComparison.Notice],
        baselineStatus: String? = nil,
        candidateStatus: String? = nil,
        includeDownloads: Bool
    ) {
        body += "<article class=\"document\">"
        header(
            "Baseline",
            status: baselineStatus,
            source: baseline,
            provenance: baselineProvenance,
            downloadAs: includeDownloads ? "baseline-source.json" : nil
        )
        header(
            "Candidate",
            status: candidateStatus,
            source: candidate,
            provenance: candidateProvenance,
            downloadAs: includeDownloads ? "candidate-source.json" : nil
        )
        let warnings = notices.filter(\.isWarning)
        if !warnings.isEmpty {
            body += "<aside class=\"comparison-warning\"><strong>Provenance warnings</strong>"
                + noteList(warnings.map(\.text)) + "</aside>"
        }
        let changes = notices.filter { !$0.isWarning }
        if !changes.isEmpty {
            body += "<details class=\"evidence\"><summary>Source and command changes</summary>"
                + noteList(changes.map(\.text)) + "</details>"
        }
    }

    mutating func endComparison(_ baseline: BenchmarkProvenance, _ candidate: BenchmarkProvenance) throws {
        body += try encodedDetails("Provenance", [("Baseline", baseline), ("Candidate", candidate)])
        body += "</article>"
    }

    mutating func crossRun(_ comparison: BenchmarkRunComparison, plot: Bool) {
        let rows = comparison.rows.map { row in
            let notes = row.notices.map(\.text)
            let warnings = notes.isEmpty ? "" : "<div class=\"comparison-warning\">" + noteList(notes) + "</div>"
            return "<tr><th scope=\"row\">\(escape(row.name))</th>"
                + "<td class=\"num\">\(row.baselineText)</td><td class=\"num\">\(row.candidateText)</td>"
                + "<td class=\"num\">\(row.ratioText)</td><td class=\"num\">\(row.intervalText)</td>"
                + "<td>\(escape(row.reading))\(warnings)</td></tr>"
        }
        if plot {
            let points: [[String: Any]] = comparison.rows.compactMap { row in
                guard let ratio = row.ratio else { return nil }
                var point: [String: Any] = [
                    "label": row.name,
                    "ratio": ratio,
                    "ratioText": row.ratioText,
                    "intervalText": row.intervalText,
                    "reading": row.reading,
                ]
                if let interval = row.interval {
                    point["lo"] = interval.lowerBound
                    point["hi"] = interval.upperBound
                }
                return point
            }
            if !points.isEmpty {
                body += chart(
                    forestSpec(
                        points,
                        candidate: "candidate",
                        logarithmic: true,
                        labelTitle: "Benchmark",
                        ratioTitle: "Speedup"
                    ),
                    kind: "cross-run-comparison",
                    label: "Unpaired timing ratios with 95% intervals",
                    classes: "chart forest"
                )
            }
        }
        body += table(
            ["Benchmark", "Baseline time/op", "Candidate time/op", "Speedup", "95% CI", "Notes"],
            numeric: [1, 2, 3, 4],
            rows
        )
    }

    mutating func crossRunMemory(_ comparison: MemoryRunComparison) {
        if !comparison.availabilityNotes.isEmpty {
            body += "<aside class=\"comparison-warning\"><strong>Memory evidence</strong>"
                + noteList(comparison.availabilityNotes) + "</aside>"
        }
        for row in comparison.rows {
            body += "<section><h4>\(escape(row.name))</h4>"
            if !row.notes.isEmpty {
                body += "<div class=\"comparison-warning\">" + noteList(row.notes) + "</div>"
            }
            if !row.metrics.isEmpty {
                let rows = row.metrics.map { metric in
                    "<tr><th scope=\"row\">\(escape(metric.name))</th>"
                        + "<td class=\"num\">\(metric.baseline)</td><td class=\"num\">\(metric.candidate)</td>"
                        + "<td class=\"num\">\(metric.delta)</td></tr>"
                }
                body += table(["Metric", "Baseline", "Candidate", "Change"], numeric: [1, 2, 3], rows)
            }
            body += "</section>"
        }
    }

    private func noteList(_ notes: [String]) -> String {
        "<ul>" + notes.map { "<li>\(escape($0))</li>" }.joined() + "</ul>"
    }

    /// Registers an embedded specification and returns its chart element.
    mutating func chart(_ spec: Any, kind: String, label: String, classes: String = "chart") -> String {
        let id = "chart-\(charts.count + 1)"
        charts.append(["id": id, "kind": kind, "label": label, "spec": spec])
        return "<div class=\"\(classes)\" id=\"\(id)\" data-chart role=\"img\" aria-label=\"\(escape(label))\"></div>"
    }

    mutating func append(_ source: BenchmarkReportSource) throws {
        if let document = source.timing {
            let prefix = beginDocument()
            try timing(document, source: source, prefix: prefix)
            body += "</article>"
        }
        if let document = source.memory {
            let prefix = beginDocument()
            try memory(document, source: source, downloadAs: source.isBundle ? nil : "\(prefix)-source.json")
            body += "</article>"
        }
        for (index, document) in source.diagnostics.enumerated() {
            let prefix = beginDocument()
            try diagnostics(document, source: source, downloadAs: index == 0 ? "\(prefix)-source.json" : nil)
            body += "</article>"
        }
    }

    private mutating func beginDocument() -> String {
        documentIndex += 1
        let prefix = "document-\(documentIndex)"
        body += "<article class=\"document\" id=\"\(prefix)\">"
        return prefix
    }

    mutating func header(
        _ kind: String,
        status: String? = nil,
        source: BenchmarkReportSource,
        provenance: BenchmarkProvenance,
        downloadAs filename: String?
    ) {
        let pill = status.map { " <span class=\"pill\($0 == "complete" ? "" : " warn")\">\(escape($0))</span>" } ?? ""
        body += "<header class=\"document-header\"><h3>\(kind)\(pill)</h3><p class=\"source\">\(escape(source.name))"
        if let filename {
            let label = source.isBundle ? "Download bundle JSON" : "Download source JSON"
            body += " · " + download(source.data, filename: filename, label: label)
        }
        body += "</p><div class=\"chips\">\(chips(provenance))</div></header>"
    }

    mutating func timing(_ document: BenchmarkDocument, source: BenchmarkReportSource, prefix: String) throws {
        let filename = "\(prefix)-source.json"
        let recovery = source.timingRecovery
        header(
            "Timing", status: recovery.map { _ in "incomplete" },
            source: source, provenance: document.provenance, downloadAs: filename
        )
        if let recovery {
            let failure = recovery.failure
            let interruption = recovery.interruption?.nextVisit
            let message = failure?.message ?? "Collection interrupted."
            body += "<p class=\"failure\">Incomplete timing run. \(escape(message))</p>"
            body += "<h4 class=\"section\">Collection progress</h4>"
            let completions = Dictionary(grouping: recovery.completed, by: \.visit.unit)
            let rows = recovery.selected.map { entry in
                let count = completions[entry.unit]?.count ?? 0
                let status = if let failure, entry.unit == failure.visit.unit {
                    "Failed in pass \(failure.visit.pass)"
                } else if let interruption, entry.unit == interruption.unit {
                    "Interrupted before pass \(interruption.pass) completed"
                } else if count == 0 {
                    "Not attempted"
                } else if count == recovery.workerRepetitions {
                    "Complete"
                } else {
                    "Stopped before pass \(count + 1)"
                }
                return "<tr><td class=\"num\">\(entry.unit)</td><td>\(escape(entry.descriptor.name))</td>"
                    + "<td class=\"num\">\(count) / \(recovery.workerRepetitions)</td><td>\(status)</td></tr>"
            }
            body += table(["Unit", "Selection", "Completed passes", "Status"], numeric: [0, 2], rows)
        }
        body += "<p class=\"lede\">Time per operation is the OLS slope of total batch time against operations per batch, "
        body += "with a 95% pairs-bootstrap interval. Run <code>\(document.provenance.identity.runID)</code>.</p>"
        let passes = recovery?.passByOccurrence ?? document.passByOccurrence
        let showsWorkerSummaries = document.repeatedUnits != nil
        if showsWorkerSummaries {
            workerSummaries(document, prefix: prefix)
            body += "<details class=\"evidence\"><summary>Within-process timing and diagnostic plots</summary>"
        }

        var points: [[String: Any]] = []
        var rows: [String] = []
        for (index, record) in document.benchmarks.enumerated() {
            let name = record.name + (passes[record.id].map { " [pass \($0)]" } ?? "")
            let label = "\(index + 1). \(name)"
            let link = "<a href=\"#\(prefix)-benchmark-\(index + 1)\">\(escape(name))</a>"
            guard let result = record.result else {
                if case let .unsupported(reason) = record.outcome {
                    rows.append(
                        "<tr class=\"muted\"><td class=\"num\">\(index + 1)</td><td>\(link)</td>"
                            + "<td colspan=\"4\">Unsupported: \(escape(reason))</td></tr>"
                    )
                }
                continue
            }
            let fit = result.statistics.regression.fit.flatMap(\.rSquared).map { fixed($0, 4) } ?? "—"
            guard let ns = result.estimate.nanosecondsPerOperation else {
                let reason = result.estimate.unavailableReason?.rawValue ?? "unknown"
                rows.append(
                    "<tr><td class=\"num\">\(index + 1)</td><td>\(link)</td>"
                        + "<td colspan=\"3\">Unavailable: \(escape(reason))</td>"
                        + "<td class=\"num\">\(fit)</td></tr>"
                )
                continue
            }
            let time = timeText(ns, result.estimate.interval)
            let warnings = diagnosticPills(result.timingDiagnostics?.warnings.map(\.label) ?? [])
            rows.append(
                "<tr><td class=\"num\">\(index + 1)</td><td>\(link)\(warnings)</td>"
                    + "<td class=\"num\"><strong>\(time.value)</strong></td>"
                    + "<td class=\"num\">\(time.interval)</td>"
                    + "<td class=\"num\">\(time.relative)</td>"
                    + "<td class=\"num\">\(fit)</td></tr>"
            )
            var point: [String: Any] = [
                "label": label,
                "ns": ns,
                "text": time.value,
                "interval": time.interval,
                "labelAt": ns,
            ]
            if case let .available(lower, upper, _) = result.estimate.interval {
                point["lo"] = lower
                point["hi"] = upper
                point["labelAt"] = max(upper, ns)
            }
            points.append(point)
        }

        if !points.isEmpty {
            body += chart(
                overviewSpec(points),
                kind: "overview",
                label: "Time per operation for each measured benchmark",
                classes: "chart overview"
            )
        }
        body += table(["#", "Benchmark", "Time/op", "95% CI", "±", "R²"], numeric: [0, 2, 3, 4, 5], rows)
        try comparisons(document, passes: passes)

        let plots = try BenchmarkPlots.make(document: document, source: filename, workerPasses: passes)
        let plotsByOccurrence = Dictionary(grouping: plots, by: \.occurrence)
        for (index, record) in document.benchmarks.enumerated() {
            try benchmark(
                record, index: index, plots: plotsByOccurrence[index + 1] ?? [], prefix: prefix, pass: passes[record.id]
            )
        }
        if showsWorkerSummaries { body += "</details>" }
        try timingEnvironment(document, passes: passes)
        body += try encodedDetails(
            "Provenance and methods",
            [("Provenance", document.provenance), ("Method identifiers", document.method)]
        )
    }

    private mutating func timingEnvironment(_ document: BenchmarkDocument, passes: [UUID: Int]) throws {
        guard let observations = document.timingEnvironment, !observations.isEmpty else { return }
        let records = Dictionary(grouping: document.benchmarks.filter { $0.result != nil }) { $0.result!.identity }
        let scope = document.processPolicy == .freshWorkers ? "Worker" : "Process"
        body += "<details class=\"evidence\"><summary>Timing environment</summary>"
        body += "<p>Snapshots bracket timing collection. CPU masks describe the sampling thread, "
            + "quotas cover visible cgroups, and throttling deltas describe activity in those groups.</p>"
        let rows = try observations.enumerated().map { index, observation in
            let members = (records[observation.identity] ?? []).map { record in
                record.name + (passes[record.id].map { " [pass \($0)]" } ?? "")
            }
            let conditions = observation.before.comparableSettings.sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value)" }
            let deltas = observation.throttlingDeltas.filter { $0.periods > 0 || $0.microseconds > 0 }.map { delta in
                let group = delta.ancestorDepth == 0 ? "Leaf cgroup" : "Ancestor \(delta.ancestorDepth)"
                return "\(group): \(delta.periods) throttled periods, \(delta.microseconds) µs throttled"
            }
            let evidence = try encodedDetails(
                "Snapshots", [("Before", observation.before), ("After", observation.after)]
            )
            return "<tr><td class=\"num\">\(index + 1)</td><td>\(escape(members.joined(separator: ", ")))</td>"
                + "<td>\(noteList(conditions + observation.warnings + deltas))\(evidence)</td></tr>"
        }
        body += table([scope, "Benchmarks", "Conditions at entry and observed changes"], numeric: [0], rows)
        body += "</details>"
    }

    private mutating func workerSummaries(_ document: BenchmarkDocument, prefix: String) {
        let positions = Dictionary(uniqueKeysWithValues: document.benchmarks.enumerated().map { ($1.id, $0 + 1) })
        let placements = document.timingPlacements
        let labels = Dictionary(uniqueKeysWithValues: placements.enumerated().map { ($1.first.id, "\($0 + 1). \($1.first.name)") })
        let rows = placements.map { placement in
            let detail = placement.summary?.timingText ?? "Unsupported: \(placement.first.unsupportedReason!)"
            let warnings = diagnosticPills(placement.diagnosticTallies.map(\.text))
            let links = placement.records.enumerated().map { pass, record in
                "<a href=\"#\(prefix)-benchmark-\(positions[record.id]!)\">\(pass + 1)</a>"
            }.joined(separator: ", ")
            return "<tr><th scope=\"row\">\(escape(labels[placement.first.id]!))</th>"
                + "<td>\(escape(detail))\(warnings)</td>"
                + "<td>\(links)</td></tr>"
        }
        body += "<h4 class=\"section\">Between-process timing</h4>"
        body += table(["Benchmark", "Worker estimates", "Passes"], numeric: [], rows)

        let matched = Dictionary(grouping: document.workerSummaries ?? [], by: \.comparisonID)
        let comparisons = document.firstPassComparisons
        guard !comparisons.isEmpty else { return }
        let ratioTallies = document.matchedRatioDiagnosticTallies()
        let pairs = comparisons.flatMap { comparison -> [String] in
            let name = "<tr><th scope=\"row\">\(escape(comparison.name))</th>"
            if comparison.rounds.isEmpty {
                return [name + "<td colspan=\"2\">Matched comparison unavailable (unsupported member)</td></tr>"]
            }
            return (matched[comparison.id] ?? []).map { summary in
                let pair = "\(labels[summary.benchmarkID]!) vs \(labels[comparison.baselineID]!)"
                let warnings = diagnosticPills(ratioTallies[summary.benchmarkID].map { [$0.text] } ?? [])
                return name + "<td>\(escape(pair))</td><td>\(escape(summary.matchedRatioText))\(warnings)</td></tr>"
            }
        }
        body += "<h4 class=\"section\">Between-process matched comparisons</h4>"
        body += table(["Comparison", "Contender vs baseline", "Worker estimates"], numeric: [], pairs)
    }

    mutating func comparisons(_ document: BenchmarkDocument, passes: [UUID: Int]) throws {
        guard !document.comparisons.isEmpty else { return }
        let records = Dictionary(uniqueKeysWithValues: document.benchmarks.map { ($0.id, $0) })
        func member(_ id: UUID) -> String {
            guard let index = document.benchmarks.firstIndex(where: { $0.id == id }) else { return "unknown" }
            let pass = passes[id].map { " [pass \($0)]" } ?? ""
            return "\(index + 1). \(document.benchmarks[index].name)\(pass)"
        }

        var rows: [String] = []
        var forest: [[String: Any]] = []
        for comparison in document.comparisons {
            for estimate in document.comparisonEstimates where estimate.comparisonID == comparison.id {
                let pair = "\(member(estimate.contenderID)) vs \(member(comparison.baselineID))"
                switch estimate.estimate {
                case let .available(median, lower, upper, rounds, _):
                    let diagnostics = estimate.resolvedDiagnostics(
                        baseline: records[comparison.baselineID]?.result,
                        contender: records[estimate.contenderID]?.result
                    )
                    let warning = diagnostics?.ratioShifted == true
                        ? diagnosticPills([MatchedRatioDiagnostics.warningLabel]) : ""
                    let evidence = diagnostics.map { diagnostic in
                        let source = estimate.diagnostics == nil ? " (recomputed from raw rounds)" : ""
                        return "<div>\(escape(diagnostic.detail + source))</div>"
                    } ?? ""
                    let ratio = RatioFormat(lower: lower, upper: upper)
                    // A slowdown reads as the reciprocal factor, so its precision comes from the reciprocal interval.
                    let slowdown = RatioFormat(lower: 1 / upper, upper: 1 / lower)
                    let reading = if lower <= 1, upper >= 1 {
                        "no detectable difference"
                    } else if lower > 1 {
                        "contender \(ratio.estimate(median))× faster"
                    } else {
                        "contender \(slowdown.estimate(1 / median))× slower"
                    }
                    let interval = ratio(lower) + "–" + ratio(upper)
                    rows.append(
                        "<tr><td>\(escape(comparison.name))</td><td>\(escape(pair))</td>"
                            + "<td class=\"num\"><strong>\(ratio.estimate(median))</strong></td>"
                            + "<td class=\"num\">\(interval)</td>"
                            + "<td class=\"num\">\(rounds)</td>"
                            + "<td><span class=\"pill\(lower <= 1 && upper >= 1 ? "" : " strong")\">"
                            + "\(reading)</span>\(warning)\(evidence)</td></tr>"
                    )
                    forest.append([
                        "label": pair,
                        "ratio": median,
                        "lo": lower,
                        "hi": upper,
                        "ratioText": ratio.estimate(median) + "×",
                        "intervalText": interval + "×",
                        "reading": reading,
                    ])
                case let .unavailable(reason):
                    rows.append(
                        "<tr><td>\(escape(comparison.name))</td><td>\(escape(pair))</td>"
                            + "<td colspan=\"4\">Unavailable: \(escape(reason))</td></tr>"
                    )
                }
            }
        }

        body += "<h4 class=\"section\">Recorded timing comparisons</h4>"
            + "<p class=\"lede\">Matched rounds within this run. "
        body += "The ratio is baseline time ÷ contender time per round (median); "
            + "above 1 means the contender is faster.</p>"
        if !forest.isEmpty {
            body += chart(
                forestSpec(forest),
                kind: "comparison",
                label: "Comparison ratios with 95% intervals",
                classes: "chart forest"
            )
        }
        body += table(
            ["Comparison", "Contender vs baseline", "Ratio", "95% CI", "Rounds", "Reading"],
            numeric: [2, 3, 4],
            rows
        )
    }

    private func workloadDetails(key: String?, workload: BenchmarkWorkload?) throws -> String {
        var fields: [(String, any Encodable)] = []
        if let key { fields.append(("Comparison key", key)) }
        if let workload { fields.append(("Declared workload", workload)) }
        guard !fields.isEmpty else { return "" }
        return try encodedDetails(workload == nil ? "Comparison key" : "Workload", fields)
    }

    mutating func benchmark(
        _ record: BenchmarkRecord, index: Int, plots: [BenchmarkPlot], prefix: String, pass: Int?
    ) throws {
        let name = record.name + (pass.map { " [pass \($0)]" } ?? "")
        body += "<section class=\"benchmark\" id=\"\(prefix)-benchmark-\(index + 1)\">"
            + "<h4>\(index + 1). \(escape(name))</h4>"
        if let description = record.description {
            body += "<p class=\"description\">\(escape(description))</p>"
        }
        body += try workloadDetails(key: record.comparisonKey, workload: record.workload)
        guard let result = record.result else {
            if case let .unsupported(reason) = record.outcome {
                body += "<p><span class=\"pill muted\">unsupported</span> \(escape(reason))</p>"
            }
            body += "</section>"
            return
        }

        headline(result)
        if let diagnostics = result.timingDiagnostics {
            body += "<details class=\"evidence\"><summary>Within-worker diagnostics"
                + diagnosticPills(diagnostics.warnings.map(\.label)) + "</summary>"
            if result.statistics.diagnostics == nil {
                body += "<p>Recomputed from raw batches.</p>"
            }
            body += noteList(diagnostics.details) + "</details>"
        }
        let rates = result.workloadTimingRates
        if !rates.isEmpty {
            body += "<p class=\"description\">" + rates.map(escape).joined(separator: " · ") + "</p>"
        }
        let byKind = Dictionary(plots.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
        let distribution: BenchmarkPlotKind = byKind[.kde]?.specification == nil ? .ecdf : .kde
        let primary = [distribution, .fit]
        body += "<div class=\"grid\">" + primary.compactMap { byKind[$0] }.map { figure($0) }.joined() + "</div>"
        let secondary = BenchmarkPlotKind.allCases.filter { !primary.contains($0) }.compactMap { byKind[$0] }
        body += "<details class=\"diagnostics\"><summary>More diagnostics: "
            + "\(secondary.map { plotLabel($0.kind).lowercased() }.joined(separator: ", "))</summary>"
        body += "<div class=\"grid\">" + secondary.map { figure($0) }.joined() + "</div></details>"

        let d = result.statistics.descriptive
        let batch = DurationFormat(d.median)
        func time(_ value: Double) -> String {
            batch(value) + " " + batch.unit
        }
        var facts: [(String, String)] = [
            ("Batch-average median", time(d.median)),
            ("Batch-average p10–p90", batch(d.p10) + "–" + time(d.p90)),
            ("Batch-average mean", time(d.mean)),
            ("Standard deviation", d.standardDeviation.map(time) ?? "unavailable"),
        ]
        if let fit = result.statistics.regression.fit {
            let intercept = DurationFormat(fit.interceptNanoseconds)
            facts.append(("Intercept per batch", intercept(fit.interceptNanoseconds) + " " + intercept.unit))
        }
        facts.append((
            "Calibration",
            "base \(grouped(UInt64(result.calibration.baseIterations))) operations; "
                + "\(result.calibration.termination.rawValue)"
        ))

        body += "<details class=\"raw\"><summary>Raw evidence</summary><dl class=\"facts\">"
        body += facts.map { "<dt>\($0.0)</dt><dd>\(escape($0.1))</dd>" }.joined() + "</dl>"
        let downloads = plots.filter { $0.specification != nil }.map { plot in
            "<a href=\"#\" class=\"spec-download\" data-chart-spec=\"\(plotIDs[plot.filename] ?? "")\" "
                + "download=\"\(prefix)-\(index + 1)-\(plot.kind.rawValue).vl.json\">\(plotLabel(plot.kind))</a>"
        }
        if !downloads.isEmpty {
            body += "<p class=\"downloads\">Vega-Lite specifications: " + downloads.joined(separator: " · ") + "</p>"
        }
        body += (try? encodedDetails("Timing configuration", [("Configuration", result.configuration)])) ?? ""
        body += (try? encodedDetails("Calibration observations", [("Calibration", result.calibration)])) ?? ""
        body += (try? encodedDetails("Full statistical diagnostics", [("Statistics", result.statistics)])) ?? ""
        body += "</details></section>"
    }

    /// Chart identifiers by plot filename, for specification downloads.
    var plotIDs: [String: String] = [:]

    mutating func figure(_ plot: BenchmarkPlot) -> String {
        guard let specification = plot.specification,
              let spec = try? JSONSerialization.jsonObject(with: specification)
        else {
            return "<p class=\"unavailable\">\(plotLabel(plot.kind)): unavailable — "
                + "\(escape(plot.unavailableReason ?? "unknown"))</p>"
        }
        let element = chart(spec, kind: plot.kind.rawValue, label: plot.name + " — " + plotLabel(plot.kind))
        plotIDs[plot.filename] = "chart-\(charts.count)"
        return "<figure>\(element)</figure>"
    }

    mutating func headline(_ result: BenchmarkResult) {
        let estimate = result.estimate
        body += "<div class=\"headline\">"
        if let ns = estimate.nanosecondsPerOperation {
            let time = timeText(ns, estimate.interval)
            body += "<span class=\"big\">\(time.value)</span><span class=\"unit\">per operation</span>"
            switch estimate.interval {
            case .available:
                body += "<span class=\"ci\">95% CI \(time.interval) (\(time.relative))</span>"
            case let .unavailable(reason, _):
                body += "<span class=\"ci\">95% CI unavailable: \(escape(reason.rawValue))</span>"
            }
        } else {
            body += "<span class=\"big muted\">Unavailable</span>"
                + "<span class=\"ci\">\(escape(estimate.unavailableReason?.rawValue ?? "unknown"))</span>"
        }

        if let rSquared = result.statistics.regression.fit?.rSquared {
            body += "<span class=\"pill\">R² \(fixed(rSquared, 4))</span>"
        }
        let levels = Set(result.samples.map(\.iterations)).count
        body += "<span class=\"pill\">\(result.samples.count) batches · \(levels) sizes</span>"
            + "<span class=\"pill\">\(result.execution.rawValue)</span>"
        if result.calibration.termination != .targetReached {
            body += "<span class=\"pill warn\" title=\"Calibration stopped before reaching its threshold\">"
                + "calibration: \(result.calibration.termination.rawValue)</span>"
        }
        body += "</div>"
    }

    mutating func diagnostics(
        _ document: BenchmarkDiagnosticDocument,
        source: BenchmarkReportSource,
        downloadAs: String?
    ) throws {
        header(
            "Process diagnostics (\(document.profile.rawValue))",
            status: document.failure == nil ? nil : "incomplete",
            source: source,
            provenance: document.provenance,
            downloadAs: downloadAs
        )
        let lede = "\(document.configuration.operations) operations per fresh worker after "
            + "\(document.configuration.warmup) warmup. CPU time has microsecond resolution. "
            + "Totals include activity on all threads in the process around the batch."
        body += "<p class=\"lede\">\(escape(lede))</p>"
        if let failure = document.failure {
            let descriptor = failure.descriptor
            let message = "\(descriptor.name) [occurrence \(descriptor.occurrence)]: \(failure.message)"
            body += "<p class=\"failure\">Collection stopped at \(escape(message))</p>"
        }
        let hardware = document.profile.hardwareEvents != nil
        var headers = ["#", "Benchmark", "Batch (ns)", "User CPU (µs)", "System CPU (µs)", "Minor faults", "Context switches"]
        if hardware { headers.append("Hardware counters") }
        body += "<div class=\"table-wrap\"><table><thead><tr>"
        body += headers.map { "<th scope=\"col\">\(escape($0))</th>" }.joined()
        body += "</tr></thead><tbody>"
        for record in document.records {
            body += "<tr><td>\(record.descriptor.occurrence)</td>"
                + "<th scope=\"row\">\(escape(record.descriptor.name))</th>"
            guard let observation = record.observation else {
                let reason = escape(record.descriptor.unsupportedReason!)
                body += "<td colspan=\"\(hardware ? 6 : 5)\">Unsupported: \(reason)</td></tr>"
                continue
            }
            body += "<td class=\"num\">\(grouped(observation.elapsedNanoseconds.value))</td>"
            if let counters = observation.resources {
                let values = [counters.userMicroseconds, counters.systemMicroseconds, counters.minorFaults, counters.contextSwitches]
                body += values.map { "<td class=\"num\">\(grouped($0.value))</td>" }.joined()
            } else {
                body += "<td colspan=\"4\">Unavailable: \(escape(observation.unavailableReason!))</td>"
            }
            if let evidence = observation.hardware {
                if let counts = evidence.counters {
                    let events = counts.events.map { event, reading in
                        "\(grouped(reading.value.value)) \(escape(event.label))"
                    }
                    body += "<td>" + events.joined(separator: " · ")
                        + "<br>\(escape(counts.pmu)) [CPUs \(escape(counts.cpuAffinity))]"
                    if counts.partiallyScheduled { body += "<br>Raw counts, running time below enabled" }
                    body += "</td>"
                } else {
                    body += "<td>Unavailable: \(escape(evidence.unavailableReason!))</td>"
                }
            }
            body += "</tr>"
        }
        body += "</tbody></table></div>"
        body += try encodedDetails("Process diagnostic evidence", [("Workers", document.records)])
    }

    mutating func memory(_ document: MemoryDocument, source: BenchmarkReportSource, downloadAs: String?) throws {
        header(
            "Memory",
            status: document.status.rawValue,
            source: source,
            provenance: document.provenance,
            downloadAs: downloadAs
        )
        let results = document.records.compactMap(\.result)
        let windows = document.records.compactMap(\.residentWorker).map(\.window)
        let windowAvailable = windows.contains {
            if case .available = $0 {
                true
            } else {
                false
            }
        }
        let heapAvailable = results.contains {
            if case .available = $0.heap {
                true
            } else {
                false
            }
        }

        var lede = "\(grouped(UInt64(document.configuration.operations))) operations per fresh worker after "
        lede += "\(grouped(UInt64(document.configuration.warmup))) warmup. "
            + "Requested bytes are allocation traffic, not net heap growth. "
        lede += "Peak RSS is the high-water mark of a separate worker without allocator instrumentation. "
            + "It includes startup, setup and warmup."
        if windowAvailable {
            lede += " The RSS window covers setup through the end of operations."
        } else {
            let reasons = Set(windows.compactMap { window -> String? in
                guard case let .unavailable(reason) = window else { return nil }
                return reason
            }).sorted()
            if !reasons.isEmpty {
                lede += " RSS window unavailable (\(reasons.joined(separator: "; ")))."
            }
            if windows.contains(nil) {
                lede += " RSS window unrecorded for \(reasons.isEmpty ? "this document" : "some workers")."
            }
        }
        if !heapAvailable, let reason = results.lazy.compactMap({
            if case let .unavailable(reason) = $0.heap {
                reason
            } else {
                nil
            }
        }).first {
            lede += " Tracked heap: unavailable (\(reason))."
        }
        body += "<p class=\"lede\">\(escape(lede))</p>"
        if let failure = document.failure {
            body += "<p class=\"failure\">"
                + "Incomplete run: occurrence \(failure.occurrence) failed: \(escape(failure.message)). "
                + "Earlier completed records are retained.</p>"
        }

        var headers = ["#", "Benchmark", "Allocations", "Requested", "Process peak RSS"]
        if windowAvailable {
            headers += ["RSS at entry", "Peak RSS increase"]
        }
        if heapAvailable {
            headers += ["Tracked baseline", "Peak additional", "Exit delta"]
        }
        var rows: [String] = []
        for (index, descriptor) in document.selected.enumerated() {
            let record = document.records.indices.contains(index) ? document.records[index] : nil
            let workload = try workloadDetails(key: descriptor.comparisonKey, workload: descriptor.workload)
            // Revealed evidence spans the measurement columns instead of widening the name column.
            let details = workload.isEmpty ? ""
                : "<tr class=\"details\"><td></td><td colspan=\"\(headers.count - 1)\">\(workload)</td></tr>"
            let lead = "<td class=\"num\">\(descriptor.occurrence)</td><td>\(escape(descriptor.name))</td>"
            guard let result = record?.result, let resident = record?.residentWorker else {
                let status = if let reason = record?.descriptor.unsupportedReason {
                    "Unsupported: \(escape(reason))"
                } else if descriptor.occurrence == document.failure?.occurrence {
                    "<span class=\"failed\">Failed: \(escape(document.failure?.message ?? "unknown"))</span>"
                } else {
                    "Not attempted"
                }
                rows.append("<tr class=\"muted\">\(lead)<td colspan=\"\(headers.count - 2)\">\(status)</td></tr>\(details)")
                continue
            }
            let operations = Double(result.configuration.operations)
            var cells = [
                exact(
                    grouped(result.allocationEvents),
                    "\(result.allocationEvents) events",
                    per: fixed(Double(result.allocationEvents) / operations, 2) + "/op"
                ),
                exact(
                    bytes(Double(result.requestedBytes)),
                    "\(result.requestedBytes) bytes",
                    per: bytes(Double(result.requestedBytes) / operations) + "/op"
                ),
                exact(bytes(Double(resident.processPeakResidentBytes)), "\(resident.processPeakResidentBytes) bytes"),
            ]
            if windowAvailable {
                switch resident.window {
                case let .available(window):
                    cells += [
                        exact(bytes(Double(window.baselineBytes)), "\(window.baselineBytes) bytes"),
                        exact(bytes(Double(window.peakAdditionalBytes)), "\(window.peakAdditionalBytes) bytes"),
                    ]
                case let .unavailable(reason):
                    cells.append("<td colspan=\"2\">Unavailable: \(escape(reason))</td>")
                case nil:
                    cells.append("<td colspan=\"2\">Unrecorded</td>")
                }
            }
            if heapAvailable {
                switch result.heap {
                case let .available(heap):
                    cells += [
                        exact(bytes(Double(heap.baselineBytes)), "\(heap.baselineBytes) bytes"),
                        exact(bytes(Double(heap.peakAdditionalBytes)), "\(heap.peakAdditionalBytes) bytes"),
                        exact(bytes(Double(heap.exitDeltaBytes)), "\(heap.exitDeltaBytes) bytes"),
                    ]
                case let .unavailable(reason):
                    cells.append("<td colspan=\"3\">Unavailable: \(escape(reason))</td>")
                }
            }
            rows.append("<tr>\(lead)\(cells.joined())</tr>\(details)")
        }
        body += table(headers, numeric: Array([0] + Array(2 ..< headers.count)), rows)

        var details: [(String, any Encodable)] = document.records.map {
            ("Occurrence \($0.descriptor.occurrence): \($0.descriptor.name)", $0)
        }
        details.append(("Configuration", document.configuration))
        details.append(("Parent provenance", document.provenance))
        body += try encodedDetails("Worker evidence and provenance", details)
    }
}

func reportLabel(_ label: String) throws {
    guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw BenchmarkPlotError("report labels must not be blank")
    }
}

private extension Double {
    /// floor(log10(self)) for positive values; zero otherwise.
    var log10Floor: Double {
        self > 0 ? Foundation.log10(self).rounded(.down) : 0
    }
}

private func fixed(_ value: Double, _ decimals: Int) -> String {
    String(format: "%.\(max(0, decimals))f", locale: Locale(identifier: "en_US_POSIX"), value)
}

/// A time with precision chosen to resolve its interval, the interval and its
/// half-width relative to the estimate.
private func timeText(
    _ nanoseconds: Double,
    _ interval: SlopeBootstrap
) -> (value: String, interval: String, relative: String) {
    let duration = DurationFormat(nanoseconds, interval: interval)
    let value = duration.estimate(nanoseconds) + " " + duration.unit
    guard case let .available(lower, upper, _) = interval else {
        return (value, "—", "—")
    }
    let relative = nanoseconds > 0 ? "±" + fixed(100 * (upper - lower) / 2 / nanoseconds, 1) + "%" : "—"
    return (value, duration(lower) + "–" + duration(upper) + " " + duration.unit, relative)
}

func grouped(_ value: UInt64) -> String {
    let digits = Array(String(value))
    return digits.enumerated().map { index, digit in
        index > 0 && (digits.count - index) % 3 == 0 ? ",\(digit)" : "\(digit)"
    }.joined()
}

private func bytes(_ value: Double) -> String {
    let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
    var scaled = value.magnitude
    var unit = 0
    while scaled >= 1024, unit < units.count - 1 {
        scaled /= 1024
        unit += 1
    }
    let sign = value < 0 ? "−" : ""
    return sign + (unit == 0 ? fixed(scaled, scaled.rounded() == scaled ? 0 : 1) : fixed(scaled, 1)) + " " + units[unit]
}

private func exact(_ display: String, _ title: String, per: String? = nil) -> String {
    "<td class=\"num\" title=\"\(escape(title))\">\(escape(display))"
        + "\(per.map { " <span class=\"sub\">(\(escape($0)))</span>" } ?? "")</td>"
}

private func plotLabel(_ kind: BenchmarkPlotKind) -> String {
    switch kind {
    case .kde: "Distribution of batch averages"
    case .ecdf: "Cumulative distribution"
    case .fit: "Batch time vs operations (OLS fit)"
    case .residuals: "Residuals vs operations"
    case .residualsFitted: "Residuals vs fitted"
    case .order: "Measurement order"
    }
}

private func chips(_ provenance: BenchmarkProvenance) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"

    var items = [
        formatter.string(from: Date(timeIntervalSince1970: provenance.identity.startedAtUnixSeconds)) + " UTC",
        provenance.operatingSystem,
        "\(provenance.architecture) · \(provenance.logicalProcessorCount) cores",
    ].map { "<span class=\"chip\">\(escape($0))</span>" }
    for (label, evidence) in [
        ("processor model", provenance.processorModel),
        ("toolchain", provenance.toolchain),
        ("build", provenance.buildConfiguration),
    ] {
        switch evidence {
        case let .known(value):
            items.append("<span class=\"chip\" title=\"\(label)\">\(escape(value))</span>")
        case let .unavailable(reason):
            items.append("<span class=\"chip warn\" title=\"\(escape(reason))\">\(label) not recorded</span>")
        }
    }
    for source in provenance.sources {
        if case let .known(revision) = source.revision {
            let short = revision.count > 12 && revision.allSatisfy(\.isHexDigit)
                ? String(revision.prefix(12))
                : revision
            items.append(
                "<span class=\"chip\">\(escape(source.identifier)) \(escape(short))"
                    + "\(source.dirty == true ? " (dirty)" : "")</span>"
            )
        }
    }
    return items.joined()
}

/// Expresses nanosecond axis values in the largest fitting time unit.
private let unitExpression = """
datum.value >= 1e9 ? format(datum.value / 1e9, '.3~g') + ' s' : datum.value >= 1e6 ? format(datum.value / 1e6, '.3~g') + ' ms' : \
datum.value >= 1e3 ? format(datum.value / 1e3, '.3~g') + ' µs' : format(datum.value, '.3~g') + ' ns'
"""

private func overviewSpec(_ rows: [[String: Any]]) -> [String: Any] {
    let lows = rows.map { ($0["lo"] as? Double) ?? ($0["ns"] as! Double) }
    let highs = rows.map { ($0["hi"] as? Double) ?? ($0["ns"] as! Double) }
    let logarithmic = lows.min()! > 0 && highs.max()! / lows.min()! > 10
    let scale: [String: Any] = logarithmic ? ["type": "log"] : ["zero": false]
    var axis: [String: Any] = ["labelExpr": unitExpression, "labelOverlap": "greedy"]
    if logarithmic {
        // 1-2-5 ticks per decade keep unit labels legible on a logarithmic axis.
        let minimum: Double = lows.min()!, maximum: Double = highs.max()!
        var ticks: [Double] = []
        for decade in Int(minimum.log10Floor) ... Int(maximum.log10Floor) {
            let base: Double = pow(10, Double(decade))
            for step: Double in [1, 2, 5] where step * base >= minimum / 2 && step * base <= maximum * 2 {
                ticks.append(step * base)
            }
        }
        axis["values"] = ticks
    }
    let x: [String: Any] = [
        "field": "ns",
        "type": "quantitative",
        "scale": scale,
        "title": logarithmic ? "Time per operation (log scale)" : "Time per operation",
        "axis": axis,
    ]

    return [
        "$schema": "https://vega.github.io/schema/vega-lite/v6.json",
        "width": "container",
        "height": ["step": 30],
        "data": ["values": rows],
        "encoding": [
            "y": [
                "field": "label",
                "type": "nominal",
                "sort": NSNull(),
                "title": NSNull(),
                "axis": ["labelLimit": 320],
            ],
        ],
        "layer": [
            [
                "mark": ["type": "rule", "strokeWidth": 3, "color": "#8db6e0"],
                "encoding": ["x": ["field": "lo", "type": "quantitative", "scale": scale], "x2": ["field": "hi"]],
            ],
            [
                "mark": ["type": "point", "filled": true, "size": 80, "color": "#1f5fa8"],
                "encoding": [
                    "x": x,
                    "tooltip": [
                        ["field": "label", "title": "Benchmark"],
                        ["field": "text", "title": "Time/op"],
                        ["field": "interval", "title": "95% CI"],
                    ],
                ],
            ],
            [
                "mark": ["type": "text", "align": "left", "dx": 9],
                "encoding": [
                    "x": ["field": "labelAt", "type": "quantitative", "scale": scale],
                    "text": ["field": "text"],
                ],
            ],
        ],
    ]
}

private func forestSpec(
    _ rows: [[String: Any]],
    candidate: String = "contender",
    logarithmic: Bool = false,
    labelTitle: String = "Pair",
    ratioTitle: String = "Ratio"
) -> [String: Any] {
    let values = rows.flatMap { row in
        ["lo", "hi", "ratio"].compactMap { row[$0] as? Double }
    }
    let scale: [String: Any]
    if logarithmic {
        let span = max(values.map { log($0).magnitude }.max()! * 1.1, 0.005)
        scale = ["type": "log", "domain": [exp(-span), exp(span)]]
    } else {
        let span = max(values.map { ($0 - 1).magnitude }.max()! * 1.3, 0.005)
        scale = ["domain": [1 - span, 1 + span], "zero": false]
    }
    let y: [String: Any] = [
        "field": "label",
        "type": "nominal",
        "sort": NSNull(),
        "title": NSNull(),
        "axis": ["labelLimit": 360],
    ]

    return [
        "$schema": "https://vega.github.io/schema/vega-lite/v6.json",
        "width": "container",
        "height": ["step": 40],
        "layer": [
            [
                "data": ["values": [["x": 1]]],
                "mark": ["type": "rule", "strokeDash": [4, 3], "color": "#7d8b9a"],
                "encoding": ["x": [
                    "field": "x",
                    "type": "quantitative",
                    "scale": scale,
                    "title": "Baseline time ÷ \(candidate) time\(logarithmic ? " (log scale)" : "")"
                        + "   (← \(candidate) slower · \(candidate) faster →)",
                ]],
            ],
            [
                "data": ["values": rows],
                "mark": ["type": "rule", "strokeWidth": 3, "color": "#e0a458"],
                "encoding": [
                    "y": y,
                    "x": ["field": "lo", "type": "quantitative", "scale": scale],
                    "x2": ["field": "hi"],
                ],
            ],
            [
                "data": ["values": rows],
                "mark": ["type": "point", "filled": true, "size": 90, "color": "#b5651d"],
                "encoding": [
                    "y": y,
                    "x": ["field": "ratio", "type": "quantitative", "scale": scale],
                    // Rows carry preformatted text, so tooltips share the table's precision
                    // and a ratio without an interval shows no bounds.
                    "tooltip": [
                        ["field": "label", "title": labelTitle],
                        ["field": "ratioText", "title": ratioTitle],
                        ["field": "intervalText", "title": "95% CI"],
                        ["field": "reading", "title": "Reading"],
                    ],
                ],
            ],
        ],
    ]
}

private func diagnosticPills(_ warnings: [String]) -> String {
    warnings.map { " <span class=\"pill warn\">\(escape($0))</span>" }.joined()
}

private func escape(_ value: String) -> String {
    value.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
}

private func table(_ headers: [String], numeric: [Int], _ rows: [String]) -> String {
    "<div class=\"table-scroll\"><table><thead><tr>" + headers.enumerated().map { index, header in
        "<th scope=\"col\"\(numeric.contains(index) ? " class=\"num\"" : "")>\(escape(header))</th>"
    }.joined() + "</tr></thead><tbody>" + rows.joined() + "</tbody></table></div>"
}

private func download(_ data: Data, filename: String, label: String) -> String {
    "<a download=\"\(filename)\" href=\"data:application/json;base64,\(data.base64EncodedString())\">"
        + "\(escape(label))</a>"
}

private func encodedDetails(_ label: String, _ values: [(String, any Encodable)]) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    let blocks = try values.map { name, value in
        try "<h5>\(escape(name))</h5><pre>\(escape(String(decoding: encoder.encode(value), as: UTF8.self)))</pre>"
    }
    return "<details class=\"evidence\"><summary>\(escape(label))</summary>\(blocks.joined())</details>"
}

private func scriptJSON(_ value: Any) throws -> String {
    // Escape '<' even inside JSON strings, so evidence cannot close a script tag.
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003c")
        .replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
}

private let reportStyle = """
:root { --ink: #1d2b3a; --muted: #5b6b7d; --line: #e3e9f0; --bg: #f4f6f9; --card: #fff; --accent: #1f5fa8; --soft: #eef3f8;
  --warn-ink: #8a4b00; --warn-bg: #fff4e0; --warn-line: #f3d39b;
  --regression-ink: #9c221b; --regression-bg: #fff1ef; --regression-line: #f6c2bc; color-scheme: light dark;
  font: 15px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, Helvetica, Arial, sans-serif; color: var(--ink); background: var(--bg); }
@media (prefers-color-scheme: dark) { :root { --ink: #e6edf5; --muted: #9fb0c3; --line: #2a3644; --bg: #10161d; --card: #17202a;
  --accent: #7fb2ee; --soft: #1e2a36; --warn-ink: #f3c27a; --warn-bg: #3a2a12; --warn-line: #6b4a17;
  --regression-ink: #ffb1a9; --regression-bg: #3c2123; --regression-line: #864541; } }
body { max-width: 1120px; margin: 0 auto; padding: 2rem 1.5rem; } a { color: var(--accent); }
header.page h1 { margin: 0 0 .2rem; font-size: 1.9rem; letter-spacing: -.01em; }
nav ul { display: flex; flex-wrap: wrap; gap: .4rem 1.2rem; list-style: none; padding: 0; margin: .6rem 0 0; }
h2 { font-size: 1.3rem; margin: 2rem 0 .8rem; padding-bottom: .3rem; border-bottom: 2px solid var(--line); }
article.document { background: var(--card); border: 1px solid var(--line); border-radius: 12px; padding: 1.25rem 1.5rem; margin: 1.25rem 0; }
.document-header h3 { margin: 0; font-size: 1.25rem; } .source { margin: .2rem 0 0; color: var(--muted); font-size: .85rem; }
.chips { display: flex; flex-wrap: wrap; gap: .4rem; margin: .6rem 0 0; }
.chip { font-size: .78rem; padding: .12rem .55rem; border-radius: 999px; border: 1px solid var(--line); color: var(--muted); background: var(--card); }
.chip.warn, .pill.warn { color: var(--warn-ink); background: var(--warn-bg); border: 1px solid var(--warn-line); }
.comparison-warning { color: var(--warn-ink); background: var(--warn-bg); border: 1px solid var(--warn-line);
  border-radius: .5rem; margin: .75rem 0; padding: .5rem 1rem; }
.comparison-warning ul { margin: .25rem 0; padding-left: 1.2rem; }
.pill { display: inline-block; font-size: .75rem; padding: .08rem .5rem; border-radius: 999px; background: var(--soft); color: var(--accent); }
.pill.muted { color: var(--muted); } .pill.strong { font-weight: 600; }
.pill.regression { color: var(--regression-ink); background: var(--regression-bg); border: 1px solid var(--regression-line); }
.lede, .description { color: var(--muted); font-size: .9rem; margin: .8rem 0; } .note { color: var(--muted); }
h4.section { font-size: 1.05rem; margin: 1.6rem 0 0; }
.table-scroll { overflow-x: auto; margin: .6rem 0 1rem; }
table { width: 100%; border-collapse: collapse; font-variant-numeric: tabular-nums; }
th { text-align: left; font-weight: 600; font-size: .75rem; text-transform: uppercase; letter-spacing: .04em; color: var(--muted);
  border-bottom: 1px solid var(--line); padding: .5rem .6rem; white-space: nowrap; }
td { padding: .5rem .6rem; border-bottom: 1px solid var(--line); vertical-align: baseline; }
th.num, td.num { text-align: right; white-space: nowrap; } tr.muted td { color: var(--muted); } .sub { color: var(--muted); font-size: .85em; }
tr:has(+ tr.details) > td { border-bottom: none; } tr.details > td { padding-top: 0; } tr.details details { margin-top: 0; }
section.benchmark { border-top: 1px solid var(--line); margin-top: 1.4rem; padding-top: 1rem; }
section.benchmark h4 { margin: 0; font-size: 1.05rem; }
.headline { display: flex; align-items: baseline; flex-wrap: wrap; gap: .4rem .8rem; margin: .4rem 0 .8rem; }
.headline .big { font-size: 1.9rem; font-weight: 650; letter-spacing: -.02em; } .headline .unit, .headline .ci { color: var(--muted); }
.headline .muted { color: var(--muted); }
.grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(420px, 1fr)); gap: 1rem 1.5rem; }
figure { margin: 0; min-width: 0; } .chart { width: 100%; min-height: 3rem; } .chart.overview, .chart.forest { margin: .4rem 0 .6rem; }
/* Reserve space for the 240px plot, title, and axes before Vega renders. */
.grid .chart { min-height: 320px; }
.unavailable { color: var(--muted); font-size: .9rem; }
details { margin-top: .8rem; } summary { cursor: pointer; color: var(--accent); }
details[open] > summary { margin-bottom: .6rem; }
dl.facts { display: grid; grid-template-columns: max-content 1fr; gap: .2rem 1rem; margin: 0 0 .8rem; font-variant-numeric: tabular-nums; }
dl.facts dt { color: var(--muted); } dl.facts dd { margin: 0; }
.downloads { font-size: .9rem; } h5 { margin: .8rem 0 .2rem; font-size: .85rem; color: var(--muted); }
pre { white-space: pre-wrap; overflow-wrap: anywhere; font-size: .8rem; background: var(--soft); padding: .6rem; border-radius: 6px; }
.failure, .failed { color: #b42318; font-weight: 600; } footer { margin-top: 2rem; color: var(--muted); font-size: .8rem; }
@media print { body { max-width: none; padding: 0; } article.document { border: none; padding: 0; } }
"""

private let reportScript = #"""
(() => {
const entries = JSON.parse(document.getElementById('criterion-charts').textContent);
const charts = new Map(entries.map(entry => [entry.id, entry]));
const font = getComputedStyle(document.body).fontFamily;
const UNIT = "abs(datum.value) >= 1e9 ? format(datum.value / 1e9, '.3~g') + ' s' : abs(datum.value) >= 1e6 ? format(datum.value / 1e6, '.3~g') + ' ms' : " +
    "abs(datum.value) >= 1e3 ? format(datum.value / 1e3, '.3~g') + ' µs' : format(datum.value, '.3~g') + ' ns'";
const dark = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches;
// Display-only overrides: page font and size. Downloads keep the original specification.
function display(entry) {
    const spec = JSON.parse(JSON.stringify(entry.spec));
    const config = spec.config || {};
    spec.config = {...config, font, background: 'transparent',
        axis: {...(config.axis || {}), labelFontSize: 11, titleFontSize: 12, titleFontWeight: 500},
        legend: {orient: 'bottom', direction: 'horizontal', titleOrient: 'left', labelFontSize: 11, titleFontSize: 11, labelLimit: 400},
        text: {color: dark ? '#cfd9e3' : '#33475b'}};
    if (entry.kind !== 'overview' && entry.kind !== 'comparison') {
        // Nanosecond totals read better in the largest fitting unit.
        for (const layer of spec.layer || []) for (const channel of ['x', 'y']) {
            const encoding = layer.encoding && layer.encoding[channel];
            if (encoding && typeof encoding.title === 'string' && encoding.title.endsWith(' (ns)')) {
                encoding.title = encoding.title.slice(0, -5);
                encoding.axis = {...(encoding.axis || {}), labelExpr: UNIT};
            }
        }
        spec.width = 'container';
        spec.height = 240;
        spec.title = {text: entry.label.split(' — ').pop(), anchor: 'start', fontSize: 13, fontWeight: 600};
        // Titles sit above all content, and tick labels or hover targets overflow the
        // plot by data-dependent amounts. A fixed invisible mark above every plot
        // makes that overflow uniform, so plots and axes align across a row.
        spec.layer = [...spec.layer, {
            data: {values: [{}]},
            mark: {type: 'rule', opacity: 0},
            encoding: {x: {value: 0}, x2: {value: 1}, y: {value: -14}},
        }];
    }
    return spec;
}
function render(element) {
    if (element.dataset.rendered) return;
    element.dataset.rendered = 'true';
    vegaEmbed(element, display(charts.get(element.id)), {renderer: 'svg', actions: false, theme: dark ? 'dark' : undefined})
        .catch(error => { element.textContent = 'Plot rendering failed: ' + error.message; delete element.dataset.rendered; });
}
const observer = 'IntersectionObserver' in window ? new IntersectionObserver(seen => {
    for (const item of seen) if (item.isIntersecting) { observer.unobserve(item.target); render(item.target); }
}, {rootMargin: '300px'}) : null;
const closedDetails = 'details:not([open])';
function queueChart(element) {
    if (element.dataset.rendered || element.closest(closedDetails)) return;
    if (observer) observer.observe(element); else render(element);
}
document.querySelectorAll('[data-chart]').forEach(queueChart);
for (const detail of document.querySelectorAll('details')) {
    detail.addEventListener('toggle', () => {
        if (detail.open) detail.querySelectorAll('[data-chart]').forEach(queueChart);
    });
}
function revealFragment(hash) {
    const target = document.getElementById(hash.slice(1));
    let detail = target?.closest(closedDetails);
    if (!detail) return;
    do {
        detail.open = true;
        detail = detail.parentElement?.closest(closedDetails);
    } while (detail);
    target.scrollIntoView();
}
document.addEventListener('click', event => {
    if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const link = event.target.closest('a[href^="#"]');
    if (link) revealFragment(link.hash);
});
window.addEventListener('hashchange', () => revealFragment(window.location.hash));
revealFragment(window.location.hash);
for (const link of document.querySelectorAll('a[data-chart-spec]')) {
    link.addEventListener('click', () => {
        const entry = charts.get(link.dataset.chartSpec);
        if (!entry) return;
        link.href = URL.createObjectURL(new Blob([JSON.stringify(entry.spec, null, 2) + '\n'], {type: 'application/json'}));
    });
}
})();
"""#
