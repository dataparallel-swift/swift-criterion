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

/// A deliberately narrow code-generation check, not an LLVM parser. Check
/// arithmetic's position in cyclic basic blocks, not mere symbol presence.
private func matches(_ pattern: String, in text: String) -> [[String]] {
    let expression = try! NSRegularExpression(pattern: pattern)
    let source = text as NSString
    return expression.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
        (0 ..< match.numberOfRanges).map {
            match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0))
        }
    }
}

private struct Function {
    let name: String
    let body: String
    let cyclicText: String

    init(name: String, body: String) {
        self.name = name
        self.body = body
        var blocks: [String: String] = [:]
        var current = "entry"
        for line in body.components(separatedBy: "\n") {
            if let label = matches(#"^([A-Za-z0-9_.$-]+):"#, in: line).first {
                current = label[1]
            }
            blocks[current, default: ""] += line + "\n"
        }
        let edges = blocks.mapValues { text in
            Set(matches(#"label %([A-Za-z0-9_.$-]+)"#, in: text).map { $0[1] })
        }
        let cyclic = blocks.keys.filter { start in
            var pending = Array(edges[start, default: []])
            var visited: Set<String> = []
            while let next = pending.popLast() {
                if next == start {
                    return true
                }
                if visited.insert(next).inserted {
                    pending += edges[next, default: []]
                }
            }
            return false
        }
        cyclicText = cyclic.sorted().compactMap { blocks[$0] }.joined(separator: "\n")
    }
}

@main
private enum Inspect {
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        let ir = try String(contentsOf: directory.appendingPathComponent("kernels.ll"), encoding: .utf8)
        let assembly = try String(contentsOf: directory.appendingPathComponent("kernels.s"), encoding: .utf8)
        let sil = try String(contentsOf: directory.appendingPathComponent("kernels.sil"), encoding: .utf8)
        let support = try String(contentsOf: directory.appendingPathComponent("support.sil"), encoding: .utf8)
        let functions = matches(#"(?m)^define [^\n]*@(?:"([^"]+)"|([^ (]+))\([^\n]*\{\n([\s\S]*?)^\}"#, in: ir).map {
            Function(name: $0[1].isEmpty ? $0[2] : $0[1], body: $0[3])
        }
        var failed = false
        func check(_ condition: Bool, _ description: String) {
            print("\(condition ? "PASS" : "FAIL"): \(description)")
            failed = failed || !condition
        }
        func function(_ name: String) throws -> Function {
            guard let result = functions.first(where: { $0.name == name }) else {
                throw InspectionError.missingFunction(name)
            }
            return result
        }
        func indirect(_ text: String) -> Bool {
            !matches(#"\bcall\b[^@\n]*%[A-Za-z0-9_.$]+\("#, in: text).isEmpty
        }

        let eliminated = try function("probe_integer_eliminated")
        check(!eliminated.body.contains("mul i64"), "unused pure integer work is eliminated (negative control)")
        let outputOnly = try function("probe_integer_output_only")
        check(outputOnly.body.contains("mul i64") && !outputOnly.cyclicText.contains("mul i64"),
              "output-only sink permits loop-invariant integer work")
        let preserved = try function("probe_integer_input_output")
        check(preserved.cyclicText.contains("mul i64") && preserved.cyclicText.contains("asm sideeffect"),
              "opaque input and observed output retain integer arithmetic in the loop")
        let captured = try function("probe_captured_input")
        check(captured.body.contains("mul i64") && !captured.cyclicText.contains("mul i64"),
              "opacity does not cover unrelated immutable closure captures (negative control)")
        for name in ["probe_input_output", "probe_constant", "probe_register_barrier"] {
            let item = try function(name)
            check(item.cyclicText.contains("@sqrt("), "\(name): scalar call remains in a cyclic block")
            check(!indirect(item.body) && !item.body.contains("@criterion_probe_"),
                  "\(name): no indirect operation or C barrier calls")
        }
        for name in ["probe_collection", "probe_ownership"] {
            let item = try function(name)
            check(item.cyclicText.contains("createNewBuffer") && item.cyclicText.contains("@swift_release("),
                  "\(name): array construction and output release remain in the loop")
        }
        try check(function("probe_ownership").cyclicText.contains("@swift_allocObject("),
                  "ownership probe retains class allocation in the loop")
        let cow = try function("probe_cow")
        check(cow.cyclicText.contains("@swift_retain(") && cow.cyclicText.contains("@swift_isUniquelyReferenced"),
              "explicit copy/mutation retains CoW ownership checks")

        let stored = functions.filter { $0.name.contains("RegisteredCaseV_9operation") && !$0.cyclicText.isEmpty }
        check(stored.count == 1 && stored.allSatisfy { indirect($0.cyclicText) },
              "ordinary stored closure retains per-operation indirect dispatch (negative control)")
        for pattern in ["callsiteRegistered", "RegisteredCaseV_8workload"] {
            let candidates = functions.filter { $0.name.contains(pattern) && $0.cyclicText.contains("@sqrt(") }
            check(!candidates.isEmpty && candidates.allSatisfy { !indirect($0.body) && !$0.body.contains("@criterion_probe_") },
                  "\(pattern): specialized operation loop without indirect or C barrier calls")
        }
        try check(indirect(function("probe_group").cyclicText), "group dispatch occurs in the case loop")
        let async = functions.filter { $0.name.hasPrefix("probe_async") }
        check(async.contains { $0.name.hasPrefix("probe_asyncTY") && $0.cyclicText.contains("@sqrt(") },
              "non-suspending async operation retains repeated scalar work")
        let suspending = async.filter { $0.name.hasPrefix("probe_async_suspending") }
        check(suspending.contains { $0.body.contains("5yield") } && suspending.contains { $0.body.contains("@sqrt(") },
              "suspending async state machine contains yield and resumed scalar work")
        check(!async.contains { $0.body.contains("@swift_task_create") }, "async loops do not create tasks")

        let directSIL = matches(#"(?m)^sil [^\n]*@probe_integer_input_output[^\n]*\{\n([\s\S]*?)^\}"#, in: sil).first?[1] ?? ""
        let sourceSIL = matches(#"(?m)^sil \[noinline\][^\n]*sourceObserve[^\n]*\{\n([\s\S]*?)^\}"#, in: support).first?[1] ?? ""
        check(!directSIL.isEmpty && !sourceSIL.isEmpty && !directSIL.contains("existential") && !sourceSIL.contains("existential"),
              "generic sinks and specialized scalar loop have no existential containers")
        check(sil.contains("init_existential_addr") && ir.contains("@swift_dynamicCast("),
              "explicit Any-erased control introduces existential storage and a dynamic cast")

        #if arch(arm64)
            // LLVM's AArch64 instruction selection can split sqrt's fast path
            // from its errno fallback after -emit-ir. Inspect final assembly too.
            for name in ["probe_source_sink", "probe_output_only", "probe_input_output", "probe_constant"] {
                let body = matches("(?m)^\(name):[^\\n]*\\n([\\s\\S]*?)^\\s*\\.size\\s+\(name),", in: assembly).first?[1] ?? ""
                let sqrt = body.range(of: "fsqrt")
                let loop = body.range(of: "Inner Loop Header")
                let expectedInside = name == "probe_input_output" || name == "probe_constant"
                check(sqrt != nil && loop != nil && ((sqrt!.lowerBound > loop!.lowerBound) == expectedInside),
                      "\(name): final fsqrt is \(expectedInside ? "inside" : "before") the repetition loop")
            }
        #else
            print("SKIP: final sqrt instruction placement requires manual review on this architecture")
        #endif
        if failed {
            throw InspectionError.changedCodeGeneration
        }
        print("Code-generation checks passed; review artifacts when changing compiler or probes.")
    }

    enum InspectionError: Error {
        case missingFunction(String)
        case changedCodeGeneration
    }
}
