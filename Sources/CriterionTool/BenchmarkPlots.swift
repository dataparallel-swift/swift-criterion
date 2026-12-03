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

/// Diagnostic views of measured batches; distributions are not invocation latencies.
enum BenchmarkPlotKind: String, CaseIterable, Sendable, Codable {
    /// Gaussian density of equally weighted batch-average ns/op.
    case kde
    /// Empirical cumulative distribution of batch-average ns/op.
    case ecdf
    /// Total batch time versus operation count, with a fitted line when available.
    case fit
    /// Total batch residuals versus operation count.
    case residuals
    /// Total batch residuals versus fitted total batch time.
    case residualsFitted = "residuals-fitted"
    /// Batch-average ns/op in recorded measurement order.
    case order
}

/// One diagnostic artifact or an explicit reason it cannot be drawn.
struct BenchmarkPlot: Sendable {
    /// The recorded benchmark occurrence, independent of its display name.
    let benchmarkID: UUID
    /// One-based position in the document, including unsupported occurrences.
    let occurrence: Int
    /// The benchmark display name.
    let name: String
    /// The diagnostic view.
    let kind: BenchmarkPlotKind
    /// Self-contained UTF-8 Vega-Lite 6.1 JSON, or nil when unavailable.
    let specification: Data?
    /// Why no specification is provided; nil for available plots.
    let unavailableReason: String?

    /// A filesystem-safe name based on position, UUID and plot kind, never display text.
    var filename: String {
        "\(occurrence)-\(benchmarkID.uuidString.lowercased())-\(kind.rawValue)"
    }
}

/// Prepares editable diagnostic specifications without executing benchmarks or a renderer.
enum BenchmarkPlots {
    /// Builds plots in document order and then requested kind order.
    ///
    /// Unsupported records remain explicit unavailable artifacts. Constant distributions
    /// have an ECDF but no KDE; no artificial bandwidth is assigned. Diagnostic fits
    /// remain drawable when their slope cannot be offered as a timing estimate.
    /// Plot coordinates use Double; exact integer observations remain in the source
    /// document and sample tooltips. Sample order is an index, not elapsed wall time.
    ///
    /// - Parameters:
    ///   - document: Validated timing evidence for one run.
    ///   - kinds: Views to generate; defaults to all views. Repeated kinds are retained.
    ///   - source: Optional evidence label included as metadata, never loaded as a URL.
    ///   - workerPasses: Recovered pass labels, when the source is an incomplete collection.
    /// - Returns: Available and unavailable artifacts for every requested occurrence/view.
    /// - Throws: An encoding error if derived coordinates cannot be represented as JSON.
    static func make(
        document: BenchmarkDocument,
        kinds: [BenchmarkPlotKind] = BenchmarkPlotKind.allCases,
        source: String? = nil,
        workerPasses: [UUID: Int]? = nil
    ) throws -> [BenchmarkPlot] {
        let positions = Dictionary(uniqueKeysWithValues: document.executionOrder.enumerated().map {
            ($0.element, $0.offset + 1)
        })
        let passes = workerPasses ?? document.passByOccurrence

        return try document.benchmarks.enumerated().flatMap { index, record in
            try kinds.map { kind in
                var reason: String?
                var specification: Data?
                switch record.outcome {
                case let .unsupported(message): reason = message
                case let .measured(result):
                    let rows = sampleRows(result, positions: positions)
                    let prepared = prepare(kind, result: result, rows: rows)
                    reason = prepared.reason
                    if let chart = prepared.chart {
                        var metadata: [String: Any] = try [
                            "benchmarkID": record.id.uuidString,
                            "occurrence": index + 1,
                            "runID": document.provenance.identity.runID.uuidString,
                            "kind": kind.rawValue,
                            "interpretation": "batch averages, not invocation latency",
                            "statistics": JSONSerialization.jsonObject(with: JSONEncoder().encode(result.statistics)),
                        ]
                        metadata["source"] = source
                        let pass = passes[record.id]
                        metadata["workerPass"] = pass
                        let occurrence = pass.map { "Occurrence \(index + 1), worker pass \($0)" }
                            ?? "Occurrence \(index + 1)"

                        var spec = chart
                        spec["$schema"] = "https://vega.github.io/schema/vega-lite/v6.json"
                        spec["width"] = 640
                        spec["height"] = 360
                        spec["title"] = [
                            "text": record.name + " — " + kind.rawValue,
                            "subtitle": [
                                "\(occurrence); \(rows.count) batches; not invocation latency",
                                estimateLabel(result),
                            ],
                        ]
                        spec["usermeta"] = metadata
                        spec["config"] = [
                            "font": "Liberation Sans",
                            "axis": ["tickCount": 6],
                            "view": ["stroke": NSNull()],
                        ]
                        specification = try JSONSerialization.data(
                            withJSONObject: spec,
                            options: [.prettyPrinted, .sortedKeys]
                        )
                    }
                }

                return BenchmarkPlot(
                    benchmarkID: record.id,
                    occurrence: index + 1,
                    name: record.name,
                    kind: kind,
                    specification: specification,
                    unavailableReason: reason
                )
            }
        }
    }

    private static func estimateLabel(_ result: BenchmarkResult) -> String {
        guard let slope = result.estimate.nanosecondsPerOperation else {
            return "OLS estimate unavailable: " + (result.estimate.unavailableReason?.rawValue ?? "unknown")
        }
        let point = String(format: "OLS %.3f ns/op", slope)
        switch result.estimate.interval {
        case let .available(lower, upper, _):
            return point + String(format: " (95%% CI %.3f…%.3f)", lower, upper)
        case let .unavailable(reason, _):
            return point + " (95% CI unavailable: " + reason.rawValue + ")"
        }
    }

    /// Center integer coordinates before conversion, matching the regression's
    /// numerical model. Subtracting two rounded total times loses small residuals.
    private static func sampleRows(
        _ result: BenchmarkResult,
        positions: [BenchmarkExecutionReference: Int]
    ) -> [[String: Any]] {
        let x0 = result.samples.map(\.iterations).min()!
        let y0 = result.samples.map(\.elapsedNanoseconds).min()!
        let dx = result.samples.map { Double($0.iterations - x0) }
        let dy = result.samples.map { Double($0.elapsedNanoseconds - y0) }
        let mx = dx.reduce(0, +) / Double(dx.count)
        let my = dy.reduce(0, +) / Double(dy.count)

        return result.samples.enumerated().map { index, sample in
            var row: [String: Any] = [
                "sample": index + 1,
                "suiteOrder": positions[.init(benchmarkID: result.id, sampleIndex: index)]!,
                "iterations": sample.iterations,
                "total": Double(sample.elapsedNanoseconds),
                "exactNanoseconds": String(sample.elapsedNanoseconds),
                "average": sample.nanosecondsPerOperation,
            ]
            if let fit = result.statistics.regression.fit {
                let residual = (dy[index] - my) - fit.slopeNanoseconds * (dx[index] - mx)
                row["residual"] = residual
                row["fitted"] = Double(sample.elapsedNanoseconds) - residual
            }
            return row
        }
    }

    private static func prepare(
        _ kind: BenchmarkPlotKind,
        result: BenchmarkResult,
        rows: [[String: Any]]
    ) -> (chart: [String: Any]?, reason: String?) {
        let values = result.samples.map(\.nanosecondsPerOperation).sorted()
        switch kind {
        case .order:
            return (chart(
                rows,
                x: "suiteOrder",
                xTitle: "Measurement position in suite (not elapsed time)",
                y: "average",
                yTitle: "Batch-average ns/op"
            ), nil)
        case .fit:
            var spec = chart(
                rows,
                x: "iterations",
                xTitle: "Operations per batch",
                y: "total",
                yTitle: "Total batch time (ns)"
            )
            if result.statistics.regression.fit != nil {
                var layers = spec["layer"] as! [[String: Any]]
                layers.insert([
                    "mark": ["type": "line", "color": "#df8b26"],
                    "encoding": [
                        "x": axis("iterations", "Operations per batch"),
                        "y": axis("fitted", "Total batch time (ns)"),
                        "order": ["field": "iterations", "type": "quantitative"],
                    ],
                ], at: 0)
                spec["layer"] = layers
            }
            return (spec, nil)
        case .residuals, .residualsFitted:
            guard result.statistics.regression.fit != nil else { return (nil, "OLS fit unavailable") }
            let x = kind == .residuals ? "iterations" : "fitted"
            return (chart(
                rows,
                x: x,
                xTitle: kind == .residuals ? "Operations per batch" : "Fitted total batch time (ns)",
                y: "residual",
                yTitle: "Residual total batch time (ns)"
            ), nil)
        case .ecdf:
            let lower = min(values[0], result.estimate.nanosecondsPerOperation ?? values[0])
            let upper = max(values.last!, result.estimate.nanosecondsPerOperation ?? values.last!)
            var points: [[String: Any]] = [["average": lower, "fraction": 0.0]]
            for (index, value) in values.enumerated() {
                points.append(["average": value, "fraction": Double(index + 1) / Double(values.count)])
            }
            if upper > values.last! {
                points.append(["average": upper, "fraction": 1.0])
            }
            return (distributionChart(
                points,
                result: result,
                x: "average",
                xTitle: "Batch-average ns/op",
                y: "fraction",
                yTitle: "Cumulative fraction of batches",
                line: "step-after"
            ), nil)
        case .kde:
            let s = result.statistics.descriptive
            guard values.count > 1, values.last! > values[0] else {
                return (nil, "KDE requires at least two distinct batch averages; use ECDF")
            }
            let scale = [s.standardDeviation ?? 0, (s.p75 - s.p25) / 1.349].filter { $0 > 0 }.min()!
            let bandwidth = 0.9 * scale * pow(Double(values.count), -0.2)
            let low = values[0] - 3 * bandwidth
            let high = values.last! + 3 * bandwidth
            let points: [[String: Any]] = (0 ..< 256).map { index in
                let x = low + (high - low) * Double(index) / 255
                let density = values.reduce(0.0) { sum, value in
                    sum + exp(-0.5 * pow((x - value) / bandwidth, 2))
                } / (Double(values.count) * bandwidth * sqrt(2 * .pi))
                return ["average": x, "density": density, "bandwidth": bandwidth]
            }
            return (distributionChart(
                points,
                result: result,
                x: "average",
                xTitle: "Batch-average ns/op",
                y: "density",
                yTitle: "Density (1 / (ns/op))",
                line: "linear"
            ), nil)
        }
    }

    private static func distributionChart(
        _ rows: [[String: Any]],
        result: BenchmarkResult,
        x: String,
        xTitle: String,
        y: String,
        yTitle: String,
        line: String
    ) -> [String: Any] {
        var spec = chart(rows, x: x, xTitle: xTitle, y: y, yTitle: yTitle, line: line)
        var references: [[String: Any]] = [
            ["value": result.statistics.descriptive.mean, "estimator": "Batch-average mean"],
        ]
        if let slope = result.estimate.nanosecondsPerOperation {
            references.append(["value": slope, "estimator": "OLS estimate"])
        }
        let labels = references.compactMap { $0["estimator"] as? String }

        var layers = spec["layer"] as! [[String: Any]]
        // A rug marks each batch average along the axis, showing where the
        // smoothed or stepped curve is supported by observations.
        layers.append([
            "data": ["values": result.samples.enumerated().map { index, sample -> [String: Any] in
                ["sample": index + 1, "iterations": sample.iterations, "average": sample.nanosecondsPerOperation]
            }],
            "mark": [
                "type": "tick",
                "orient": "vertical",
                "size": 10,
                "thickness": 1,
                "color": "#4c78a8",
                "opacity": 0.7,
            ],
            "encoding": [
                "x": axis("average", xTitle),
                "y": ["value": ["expr": "height - 5"]],
                "tooltip": [
                    ["field": "sample", "type": "quantitative", "title": "Batch"],
                    ["field": "iterations", "type": "quantitative", "title": "Operations"],
                    ["field": "average", "type": "quantitative", "title": "Batch-average ns/op"],
                ],
            ],
        ])
        layers.append([
            "data": ["values": references],
            "mark": ["type": "rule", "strokeWidth": 2],
            "encoding": [
                "x": axis("value", xTitle),
                "color": [
                    "field": "estimator",
                    "type": "nominal",
                    "scale": ["domain": labels, "range": ["#d97706", "#a23864"]],
                    "legend": ["title": "Reference (ns/op)"],
                ],
                "strokeDash": [
                    "field": "estimator",
                    "type": "nominal",
                    "scale": ["domain": labels, "range": [[2, 2], [7, 3]]],
                    "legend": ["title": "Reference (ns/op)"],
                ],
                "tooltip": [
                    ["field": "estimator", "type": "nominal", "title": "Reference"],
                    ["field": "value", "type": "quantitative", "title": "ns/op"],
                ],
            ],
        ])

        spec["layer"] = layers
        return spec
    }

    private static func axis(_ field: String, _ title: String) -> [String: Any] {
        ["field": field, "type": "quantitative", "title": title, "scale": ["zero": false]]
    }

    private static func chart(
        _ rows: [[String: Any]],
        x: String,
        xTitle: String,
        y: String,
        yTitle: String,
        line: String? = nil
    ) -> [String: Any] {
        let tooltip = rows[0].keys.sorted().map { key -> [String: Any] in
            ["field": key, "type": key == "exactNanoseconds" ? "nominal" : "quantitative"]
        }
        var encoding: [String: Any] = ["x": axis(x, xTitle), "y": axis(y, yTitle), "tooltip": tooltip]
        if y == "fraction" {
            encoding["y"] = ["field": y, "type": "quantitative", "title": yTitle, "scale": ["domain": [0, 1]]]
        } else if y == "density" {
            encoding["y"] = ["field": y, "type": "quantitative", "title": yTitle, "scale": ["zero": true]]
        }
        if line != nil {
            encoding["order"] = ["field": y == "fraction" ? "fraction" : x, "type": "quantitative"]
        }

        var marks: [[String: Any]] = []
        if let line {
            marks.append(["mark": ["type": "line", "interpolate": line], "encoding": encoding])
            // Broad transparent stroke makes the curve easier to target without
            // changing its appearance. Points below cover an 18-pixel target too.
            marks.append([
                "mark": ["type": "line", "interpolate": line, "strokeWidth": 14, "opacity": 0],
                "encoding": encoding,
            ])
        } else {
            marks.append(["mark": ["type": "circle", "size": 40], "encoding": encoding])
        }
        marks.append(["mark": ["type": "circle", "size": 324, "opacity": 0], "encoding": encoding])
        return ["data": ["values": rows], "layer": marks]
    }
}
