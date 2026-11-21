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
    static func main() {
        do {
            try execute()
        } catch {
            FileHandle.standardError.write(Data("Optimizer inspection failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func execute() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        if CommandLine.arguments.dropFirst(2).first == "--core" {
            try inspectCore(directory)
            return
        }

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
        check(
            outputOnly.body.contains("mul i64") && !outputOnly.cyclicText.contains("mul i64"),
            "output-only sink permits loop-invariant integer work"
        )
        let preserved = try function("probe_integer_input_output")
        check(
            preserved.cyclicText.contains("mul i64") && preserved.cyclicText.contains("asm sideeffect"),
            "opaque input and observed output retain integer arithmetic in the loop"
        )
        let captured = try function("probe_captured_input")
        check(
            captured.body.contains("mul i64") && !captured.cyclicText.contains("mul i64"),
            "opacity does not cover unrelated immutable closure captures (negative control)"
        )
        for name in ["probe_input_output", "probe_constant", "probe_register_barrier"] {
            let item = try function(name)
            check(item.cyclicText.contains("@sqrt("), "\(name): scalar call remains in a cyclic block")
            check(
                !indirect(item.body) && !item.body.contains("@criterion_probe_"),
                "\(name): no indirect operation or C barrier calls"
            )
        }
        for name in ["probe_collection", "probe_ownership"] {
            let item = try function(name)
            check(
                item.cyclicText.contains("createNewBuffer") && item.cyclicText.contains("@swift_release("),
                "\(name): array construction and output release remain in the loop"
            )
        }
        try check(
            function("probe_ownership").cyclicText.contains("@swift_allocObject("),
            "ownership probe retains class allocation in the loop"
        )
        let cow = try function("probe_cow")
        check(
            cow.cyclicText.contains("@swift_retain(") && cow.cyclicText.contains("@swift_isUniquelyReferenced"),
            "explicit copy/mutation retains CoW ownership checks"
        )

        let stored = functions.filter { $0.name.contains("RegisteredCaseV_9operation") && !$0.cyclicText.isEmpty }
        check(
            stored.count == 1 && stored.allSatisfy { indirect($0.cyclicText) },
            "ordinary stored closure retains per-operation indirect dispatch (negative control)"
        )
        for pattern in ["callsiteRegistered", "RegisteredCaseV_8workload"] {
            let candidates = functions.filter { $0.name.contains(pattern) && $0.cyclicText.contains("@sqrt(") }
            check(
                !candidates.isEmpty
                    && candidates.allSatisfy { !indirect($0.body) && !$0.body.contains("@criterion_probe_") },
                "\(pattern): specialized operation loop without indirect or C barrier calls"
            )
        }
        try check(indirect(function("probe_group").cyclicText), "group dispatch occurs in the case loop")
        let async = functions.filter { $0.name.hasPrefix("probe_async") }
        check(
            async.contains { $0.name.hasPrefix("probe_asyncTY") && $0.cyclicText.contains("@sqrt(") },
            "non-suspending async operation retains repeated scalar work"
        )
        let suspending = async.filter { $0.name.hasPrefix("probe_async_suspending") }
        check(
            suspending.contains { $0.body.contains("5yield") } && suspending.contains { $0.body.contains("@sqrt(") },
            "suspending async state machine contains yield and resumed scalar work"
        )
        check(!async.contains { $0.body.contains("@swift_task_create") }, "async loops do not create tasks")

        let directSIL = matches(
            #"(?m)^sil [^\n]*@probe_integer_input_output[^\n]*\{\n([\s\S]*?)^\}"#,
            in: sil
        ).first?[1] ?? ""
        let sourceSIL = matches(
            #"(?m)^sil \[noinline\][^\n]*sourceObserve[^\n]*\{\n([\s\S]*?)^\}"#,
            in: support
        ).first?[1] ?? ""
        check(
            !directSIL.isEmpty && !sourceSIL.isEmpty
                && !directSIL.contains("existential") && !sourceSIL.contains("existential"),
            "generic sinks and specialized scalar loop have no existential containers"
        )
        check(
            sil.contains("init_existential_addr") && ir.contains("@swift_dynamicCast("),
            "explicit Any-erased control introduces existential storage and a dynamic cast"
        )

        #if arch(arm64)
            // LLVM's AArch64 instruction selection can split sqrt's fast path
            // from its errno fallback after -emit-ir. Inspect final assembly too.
            for name in ["probe_source_sink", "probe_output_only", "probe_input_output", "probe_constant"] {
                let body = matches(
                    "(?m)^\(name):[^\\n]*\\n([\\s\\S]*?)^\\s*\\.size\\s+\(name),",
                    in: assembly
                ).first?[1] ?? ""
                let sqrt = body.range(of: "fsqrt")
                let loop = body.range(of: "Inner Loop Header")
                let expectedInside = name == "probe_input_output" || name == "probe_constant"
                check(
                    sqrt != nil && loop != nil && ((sqrt!.lowerBound > loop!.lowerBound) == expectedInside),
                    "\(name): final fsqrt is \(expectedInside ? "inside" : "before") the repetition loop"
                )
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

    static func inspectCore(_ directory: URL) throws {
        let ir = try String(contentsOf: directory.appendingPathComponent("core.ll"), encoding: .utf8)
        let sil = try String(contentsOf: directory.appendingPathComponent("core.sil"), encoding: .utf8)
        let assembly = try String(contentsOf: directory.appendingPathComponent("core.s"), encoding: .utf8)
        let functions = matches(#"(?m)^define [^\n]*@(?:"([^"]+)"|([^ (]+))\([^\n]*\{\n([\s\S]*?)^\}"#, in: ir).map {
            Function(name: $0[1].isEmpty ? $0[2] : $0[1], body: $0[3])
        }
        let byName = Dictionary(uniqueKeysWithValues: functions.map { ($0.name, $0) })
        func references(_ text: String) -> [String] {
            matches(#"@(?:"([^"]+)"|([A-Za-z0-9_.$]+))"#, in: text).map { $0[1].isEmpty ? $0[2] : $0[1] }
        }
        func reachable(_ root: String) -> [Function] {
            var pending = [root]
            var visited: Set<String> = []
            var result: [Function] = []
            while let name = pending.popLast() {
                guard visited.insert(name).inserted, let item = byName[name] else { continue }
                result.append(item)
                pending += references(item.body)
            }
            return result
        }
        func indirect(_ text: String) -> Bool {
            !matches(#"\bcall\b[^@\n]*%[A-Za-z0-9_.$]+\("#, in: text).isEmpty
        }
        var failed = false
        func check(_ condition: Bool, _ description: String) {
            print("\(condition ? "PASS" : "FAIL"): \(description)")
            failed = failed || !condition
        }
        // Swift 6.2 inlines the uptime getter, while 6.3 can retain it. The
        // DispatchTime.now call marks the clock read on both compiler lines.
        func timedLoops(_ root: String) -> [Function] {
            reachable(root).filter { $0.body.contains("Dispatch0A4TimeV3nowACyFZ") && !$0.cyclicText.isEmpty }
        }

        for root in ["core_direct_concrete", "core_registered_concrete", "core_constant"] {
            let loops = timedLoops(root)
            check(
                !loops.isEmpty && loops.allSatisfy { $0.cyclicText.contains("mul i64") },
                "\(root): concrete scalar arithmetic remains in the measured loop"
            )
            check(
                !loops.isEmpty && loops.allSatisfy { !indirect($0.cyclicText) && !$0.body.contains("@criterion_") },
                "\(root): no indirect operation or C barrier calls in the specialized batch"
            )
        }
        for root in ["core_direct", "core_registered_closure"] {
            let loops = timedLoops(root)
            check(
                !loops.isEmpty
                    && loops.contains { indirect($0.cyclicText) && $0.cyclicText.contains("asm sideeffect") },
                "\(root): closure dispatch remains per operation with input/output barriers"
            )
        }
        for root in ["core_registered_array", "core_registered_owned"] {
            let loops = timedLoops(root)
            check(
                !loops.isEmpty && loops.allSatisfy { $0.cyclicText.contains("@swift_release(") },
                "\(root): output release stays in the measured loop"
            )
            let callees = loops.flatMap { loop in references(loop.cyclicText).flatMap { reachable($0) } }
            check(
                loops.contains { $0.cyclicText.contains("createNewBuffer") }
                    || callees.contains { $0.body.contains("createNewBuffer") },
                "\(root): collection construction is in repetition or a callee invoked by it"
            )
            check(loops.allSatisfy { !indirect($0.cyclicText) }, "\(root): operation uses a statically resolved call")
        }
        let owned = timedLoops("core_registered_owned")
        let ownedCallees = owned.flatMap { loop in references(loop.cyclicText).flatMap { reachable($0) } }
        check(
            owned.contains { $0.cyclicText.contains("@swift_allocObject(") }
                || ownedCallees.contains { $0.body.contains("PayloadCMf") && $0.body.contains("@swift_allocObject(") },
            "owned output class allocation remains in repetition or its statically called operation"
        )
        let throwing = timedLoops("core_registered_throwing")
        let throwingCallees = throwing.flatMap { loop in references(loop.cyclicText).flatMap { reachable($0) } }
        check(
            !throwing.isEmpty && throwing.allSatisfy { !indirect($0.cyclicText) }
                && (throwing.contains { $0.cyclicText.contains("mul i64") }
                    || throwingCallees.contains { $0.body.contains("mul i64") && $0.body.contains("swift_willThrow") }),
            "throwing concrete operation stays in repetition with its failure branch"
        )
        for root in [
            "core_direct_concrete",
            "core_registered_concrete",
            "core_registered_array",
            "core_registered_owned",
            "core_registered_throwing",
        ] {
            let loops = timedLoops(root)
            check(
                !loops.isEmpty && loops.allSatisfy { loop in
                    matches("Dispatch0A4TimeV3nowACyFZ", in: loop.body).count == 2
                        && !loop.cyclicText.contains("Dispatch0A4TimeV3nowACyFZ")
                },
                "\(root): clock reads bracket, rather than repeat within, the operation loop"
            )
        }
        check(
            reachable("core_suite").contains {
                $0.cyclicText.contains("mul i64") && $0.body.contains("Dispatch0A4TimeV3nowACyFZ")
            },
            "comparison suite registration retains the concrete timed batch"
        )
        check(
            reachable("core_group").contains {
                $0.cyclicText.contains("mul i64") && $0.body.contains("Dispatch0A4TimeV3nowACyFZ")
            },
            "grouped production API retains the concrete timed batch"
        )
        check(
            matches(#"init_existential_addr[^\n]*\$UInt64"#, in: sil).isEmpty,
            "scalar input/output is not stored in an existential container"
        )

        let typedKernel = byName["core_typed_kernel"]
        check(
            typedKernel != nil && !typedKernel!.body.contains("@swift_allocError("),
            "typed kernel transports its error without existential error allocation"
        )
        check(
            !matches(#"(?m)^sil [^\n]*@core_typed_kernel[^\n]*@error CoreTypedFailure"#, in: sil).isEmpty,
            "typed kernel SIL retains CoreTypedFailure"
        )
        for root in ["core_registered_typed", "core_registered_typed_closure"] {
            let loops = timedLoops(root)
            check(
                !loops.isEmpty && reachable(root).contains { $0.name == "core_typed_kernel" },
                "\(root): typed kernel remains reachable through registered execution"
            )
            check(
                !loops.isEmpty && loops.allSatisfy { !$0.cyclicText.contains("@swift_allocError(") },
                "\(root): repeated success path has no existential error allocation"
            )
            check(
                loops.contains { !matches(#"@swift_allocError\([^\n]*TypedFailure"#, in: $0.body).isEmpty
                    && matches(#"@swift_allocError\([^\n]*TypedFailure"#, in: $0.cyclicText).isEmpty
                },
                "\(root): host callback widens the error only on leaving repetition"
            )
        }
        let loopIR = try String(contentsOf: directory.appendingPathComponent("typed-loop.ll"), encoding: .utf8)
        let loopSIL = try String(contentsOf: directory.appendingPathComponent("typed-loop.sil"), encoding: .utf8)
        let loopBody = matches(
            #"(?m)^define [^\n]*@core_typed_repeat\([^\n]*\{\n([\s\S]*?)^\}"#,
            in: loopIR
        ).first?[1] ?? ""
        let typedLoop = Function(name: "core_typed_repeat", body: loopBody)
        check(
            !loopBody.isEmpty && typedLoop.cyclicText.contains("mul i64") && !loopBody.contains("@swift_allocError("),
            "actual typed repetition helper preserves work without boxing even on failure"
        )
        check(
            !matches(#"(?m)^sil [^\n]*@core_typed_repeat[^\n]*@error LoopFailure"#, in: loopSIL).isEmpty,
            "actual repetition helper SIL preserves the concrete thrown type"
        )

        #if arch(arm64)
            check(
                assembly.contains("\tmul\t") && assembly.contains("//APP"),
                "final AArch64 assembly retains integer arithmetic and asm barriers"
            )
        #endif

        if failed {
            throw InspectionError.changedCodeGeneration
        }
        print("Production core code-generation checks passed.")
        try inspectAsync(directory)
    }

    static func inspectAsync(_ directory: URL) throws {
        let ir = try String(contentsOf: directory.appendingPathComponent("async.ll"), encoding: .utf8)
        let sil = try String(contentsOf: directory.appendingPathComponent("async.sil"), encoding: .utf8)
        let functions = matches(#"(?m)^define [^\n]*@(?:"([^"]+)"|([^ (]+))\([^\n]*\{\n([\s\S]*?)^\}"#, in: ir).map {
            Function(name: $0[1].isEmpty ? $0[2] : $0[1], body: $0[3])
        }
        let byName = Dictionary(uniqueKeysWithValues: functions.map { ($0.name, $0) })
        func references(_ text: String) -> [String] {
            matches(#"@(?:"([^"]+)"|([A-Za-z0-9_.$]+))"#, in: text).map { $0[1].isEmpty ? $0[2] : $0[1] }
        }
        // Async function values reference descriptors; typed protocol calls can
        // reference witness tables. Follow static globals as well as bodies.
        // This is a reference graph, not proof of devirtualized operation calls.
        let globals = Dictionary(
            uniqueKeysWithValues: matches(#"(?m)^@(?:"([^"]+)"|([^ =]+)) = ([^\n]*)"#, in: ir).map {
                ($0[1].isEmpty ? $0[2] : $0[1], references($0[3]))
            }
        )
        func reachable(_ root: String) -> [Function] {
            var pending = [root]
            var visited: Set<String> = []
            var result: [Function] = []
            while let name = pending.popLast() {
                guard visited.insert(name).inserted else { continue }
                if let item = byName[name] {
                    result.append(item)
                    pending += references(item.body)
                } else {
                    pending += globals[name, default: []]
                }
            }
            return result
        }
        var failed = false
        func check(_ condition: Bool, _ description: String) {
            print("\(condition ? "PASS" : "FAIL"): \(description)")
            failed = failed || !condition
        }

        for root in [
            "native_direct",
            "native_registered",
            "native_suspending",
            "native_closure",
            "native_typed",
            "native_typed_closure",
        ] {
            let states = reachable(root)
            let text = states.map(\.body).joined(separator: "\n")
            check(
                text.contains("mul i64") && text.contains("asm sideeffect"),
                "\(root): scalar work and observation survive async registration/dispatch"
            )
            check(
                matches("Dispatch0A4TimeV3nowACyFZ", in: text).count >= 2
                    && states.allSatisfy { !$0.cyclicText.contains("Dispatch0A4TimeV3nowACyFZ") },
                "\(root): batch clocks survive outside cyclic operation blocks"
            )
            if root != "native_direct" && root != "native_registered" {
                check(text.contains("5yield"), "\(root): native suspension/resumption remains")
            }
        }
        for root in ["native_array", "native_owned"] {
            let states = reachable(root)
            let text = states.map(\.body).joined(separator: "\n")
            check(
                text.contains("createNewBuffer") && text.contains("5yield"),
                "\(root): suspended value-returning operation retains collection construction"
            )
            check(
                states.contains { body in
                    guard let sink = body.body.range(of: #"asm sideeffect "", "r,~{memory}""#) else { return false }
                    return body.body[sink.upperBound...].contains("@swift_release(")
                },
                "\(root): output observation is followed by release in a continuation"
            )
        }
        let suiteText = reachable("native_suite").map(\.body).joined(separator: "\n")
        check(
            suiteText.contains("mul i64") && suiteText.contains("asm sideeffect"),
            "async suite registration retains native work and output observation"
        )
        let ownedText = reachable("native_owned").map(\.body).joined(separator: "\n")
        check(
            !matches(#"@swift_allocObject\([^\n]*NativePayloadCMf"#, in: ownedText).isEmpty,
            "async class-returning work retains output class allocation"
        )
        check(
            reachable("native_group").contains { $0.body.contains("mul i64") },
            "mixed group retains native operation bodies"
        )
        check(
            !ir.contains("@swift_task_create") && !ir.contains("DispatchSemaphore"),
            "async public paths create no tasks or blocking semaphore bridges"
        )

        let kernel = functions.filter { $0.name.hasPrefix("native_typed_kernel") }
        check(
            !kernel.isEmpty && kernel.allSatisfy { !$0.body.contains("@swift_allocError(") },
            "native typed kernel and its continuations do not box errors"
        )
        check(
            !matches(#"(?m)^sil [^\n]*@native_typed_kernel[^\n]*@error NativeFailure"#, in: sil).isEmpty,
            "native async kernel SIL retains NativeFailure"
        )
        let loopIR = try String(contentsOf: directory.appendingPathComponent("typed-loop.ll"), encoding: .utf8)
        let loopSIL = try String(contentsOf: directory.appendingPathComponent("typed-loop.sil"), encoding: .utf8)
        let states = matches(
            #"(?m)^define [^\n]*@native_typed_repeat[^\n]*\{\n([\s\S]*?)^\}"#,
            in: loopIR
        ).map { $0[1] }
        check(
            !states.isEmpty && states.contains { $0.contains("mul i64") } && states.contains { $0.contains("5yield") }
                && states.allSatisfy { !$0.contains("@swift_allocError(") },
            "actual async repetition preserves suspended work and concrete error transport"
        )
        check(
            !matches(#"(?m)^sil [^\n]*@native_typed_repeat[^\n]*@error LoopFailure"#, in: loopSIL).isEmpty,
            "actual async helper SIL preserves LoopFailure"
        )

        if failed {
            throw InspectionError.changedCodeGeneration
        }
        print("Production async code-generation checks passed; indirect continuations/witnesses are not excluded.")
    }
}
