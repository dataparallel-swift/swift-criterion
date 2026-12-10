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

/// Writes recovery evidence without replacing the requested output or an earlier recovery.
enum ResultRecovery {
    static func write(
        _ encode: @autoclosure () throws -> Data,
        label: String,
        adjacentTo destination: URL?,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        errorOutput: (String) -> Void = CommandOutput.standardError
    ) {
        let json: Data
        do {
            json = try encode()
        } catch {
            errorOutput("error: \(label) could not be encoded: \(error)")
            return
        }
        if let destination {
            do {
                let recovery = try writeSidecar(json, adjacentTo: destination)
                errorOutput("\(label) recovered to: \(recovery.path)")
                return
            } catch {
                errorOutput("error: recovery file could not be saved beside \(destination.path): \(error)")
            }
        }
        let recovery = temporaryDirectory.appendingPathComponent("criterion-recovery-\(UUID().uuidString).json")
        do {
            try BenchmarkFilePublication.write(json, to: recovery)
            errorOutput("\(label) recovered to: \(recovery.path)")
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
