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

import Foundation

private struct SymbolGraph: Decodable {
    struct Symbol: Decodable {
        struct Fragment: Decodable {
            let spelling: String
        }

        let pathComponents: [String]
        let declarationFragments: [Fragment]?
    }

    let symbols: [Symbol]
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("usage: check-doc-symbols.swift <module.symbols.json>") }
let url = URL(fileURLWithPath: CommandLine.arguments[1])
private let graph: SymbolGraph
do {
    graph = try JSONDecoder().decode(SymbolGraph.self, from: Data(contentsOf: url))
} catch {
    fail("could not read the symbol graph at \(url.path): \(error)")
}

let missingClosure = #/nonisolated\(nonsending\)\s*(?:[,)=]|$)/#
for symbol in graph.symbols {
    guard let declaration = symbol.declarationFragments?.map(\.spelling).joined() else { continue }
    if declaration.contains(missingClosure) {
        fail("missing async closure type in \(symbol.pathComponents.joined(separator: ".")): \(declaration)")
    }
}

// Ensure the known Criterion declarations are present even if an extractor omits them entirely.
guard url.lastPathComponent == "Criterion.symbols.json" else { exit(0) }
let isolation = "nonisolated(nonsending)"
for (owner, prefix, minimum) in [("Benchmark", "init(", 3), ("BenchmarkRunner", "measureAsync(", 2)] {
    let declarations = graph.symbols.filter {
        $0.pathComponents.count == 2 && $0.pathComponents[0] == owner && $0.pathComponents[1].hasPrefix(prefix)
    }.compactMap { $0.declarationFragments?.map(\.spelling).joined() }
        .filter { $0.contains(isolation) }
    guard declarations.count >= minimum else { fail("missing async closure declarations for \(owner).\(prefix)…") }
}
