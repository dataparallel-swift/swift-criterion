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

private struct TargetInfo: Decodable {
    let compilerVersion: String
}

private struct Provenance: Decodable {
    struct Toolchain: Decodable {
        let status: String
        let value: String?
    }

    let toolchain: Toolchain
    let toolchainSource: String?

    func matches(_ compilerVersion: String) -> Bool {
        toolchainSource == "buildStamp" && toolchain.status == "known" && toolchain.value == compilerVersion
    }
}

private struct BundleEvidence: Decodable {
    struct Timing: Decodable {
        let provenance: Provenance
    }

    struct Memory: Decodable {
        struct Record: Decodable {
            let provenance: Provenance

            struct ResidentWorker: Decodable {
                let provenance: Provenance
            }

            let residentWorker: ResidentWorker
        }

        let provenance: Provenance
        let records: [Record]
    }

    let timing: Timing
    let memory: Memory
}

private struct Verdict: Decodable {
    struct Row: Decodable {
        let metric: String
        let status: String
        let reason: String
    }

    let status: String
    let rows: [Row]
}

private func read<T: Decodable>(_ path: String, as type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: URL(fileURLWithPath: path)))
}

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func check(targetInfo: String, baseline: String, candidate: String, verdict: String) throws {
    let expected = try read(targetInfo, as: TargetInfo.self).compilerVersion
    for path in [baseline, candidate] {
        let bundle = try read(path, as: BundleEvidence.self)
        guard bundle.memory.records.count == 1, let record = bundle.memory.records.first else {
            throw CheckFailure(description: "expected one measured memory case in \(path)")
        }
        let provenances = [bundle.timing.provenance, bundle.memory.provenance, record.provenance, record.residentWorker.provenance]
        guard provenances.allSatisfy({ $0.matches(expected) }) else {
            throw CheckFailure(description: "expected parent and worker compiler stamp \(expected) in \(path)")
        }
    }

    let gate = try read(verdict, as: Verdict.self)
    let reasons = Dictionary(grouping: gate.rows, by: \.metric).mapValues { $0.map(\.reason) }
    guard gate.status == "pass",
          gate.rows.allSatisfy({ $0.status == "pass" }),
          reasons == [
              "timing": ["Worker interval is within the budget"],
              "allocationEvents": ["Observed increase is within the budget"],
              "requestedBytes": ["Observed increase is within the budget"],
          ]
    else {
        throw CheckFailure(description: "expected timing and allocation gates to use collected evidence: \(reasons)")
    }
    print("Compiler stamp integration passed: \(expected), timing and allocation verdicts")
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 4 else {
    print("Usage: check-compiler-stamp.swift <target-info> <baseline> <candidate> <verdict>")
    exit(2)
}

do {
    try check(targetInfo: arguments[0], baseline: arguments[1], candidate: arguments[2], verdict: arguments[3])
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
