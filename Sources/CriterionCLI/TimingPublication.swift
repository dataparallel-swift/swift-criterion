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

extension TimingCommand {
    /// Separate from measurement and process exit so both recovery paths can be
    /// exercised with real filesystem failures and captured output in tests.
    static func publish(
        _ result: Result,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        output: (String) -> Void,
        errorOutput: (String) -> Void
    ) -> Bool {
        do {
            if let destination = try result.publish() {
                output("JSON: \(destination.path)")
            }
            return true
        } catch {
            errorOutput("error: \(error)")
        }

        guard let document = result.document else { return false }
        recover(document, temporaryDirectory: temporaryDirectory, errorOutput: errorOutput)
        return false
    }

    static func recover(
        _ document: BenchmarkDocument,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        errorOutput: (String) -> Void
    ) {
        recover(document, status: "Complete", temporaryDirectory: temporaryDirectory, errorOutput: errorOutput)
    }

    static func recover(
        _ document: BenchmarkTimingRecovery,
        outputURL: URL? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        errorOutput: (String) -> Void
    ) {
        recover(
            document, status: "Incomplete", adjacentTo: outputURL,
            temporaryDirectory: temporaryDirectory,
            errorOutput: errorOutput
        )
    }

    private static func recover(
        _ document: some Encodable,
        status: String,
        adjacentTo destination: URL? = nil,
        temporaryDirectory: URL,
        errorOutput: (String) -> Void
    ) {
        let json: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            json = try encoder.encode(document)
        } catch {
            errorOutput("error: benchmark JSON could not be encoded: \(error)")
            return
        }
        if let destination {
            do {
                let recovery = try writeSidecar(json, adjacentTo: destination)
                errorOutput("\(status) benchmark JSON recovered to: \(recovery.path)")
                return
            } catch {
                errorOutput("error: recovery file could not be saved beside \(destination.path): \(error)")
            }
        }
        let recovery = temporaryDirectory.appendingPathComponent("criterion-recovery-\(UUID().uuidString).json")
        do {
            try BenchmarkFilePublication.write(json, to: recovery)
            errorOutput("\(status) benchmark JSON recovered to: \(recovery.path)")
        } catch {
            errorOutput("error: recovery file could not be saved: \(error)")
            errorOutput("----- BEGIN CRITERION RESULT JSON -----")
            errorOutput(String(decoding: json, as: UTF8.self))
            errorOutput("----- END CRITERION RESULT JSON -----")
        }
    }

    private static func writeSidecar(_ json: Data, adjacentTo destination: URL) throws -> URL {
        let directory = destination.deletingLastPathComponent()
        let stem = destination.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let suffix = index == 1 ? "" : "-\(index)"
            let path = directory.appendingPathComponent("\(stem).partial\(suffix).json")
            do {
                try BenchmarkFilePublication.write(json, to: path)
                return path
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                // Retry the atomic new-only write with the next name.
                index += 1
            }
        }
    }
}
