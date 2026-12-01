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
        _ result: BenchmarkCommandResult,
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

    package static func recover(
        _ document: BenchmarkDocument,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        errorOutput: (String) -> Void
    ) {
        let recovery = temporaryDirectory.appendingPathComponent("criterion-recovery-\(UUID().uuidString).json")
        do {
            try document.write(to: recovery)
            errorOutput("Complete benchmark JSON recovered to: \(recovery.path)")
        } catch {
            errorOutput("error: recovery file could not be saved: \(error)")
            do {
                let json = try document.json()
                errorOutput("----- BEGIN CRITERION RESULT JSON -----")
                errorOutput(String(decoding: json, as: UTF8.self))
                errorOutput("----- END CRITERION RESULT JSON -----")
            } catch {
                errorOutput("error: benchmark JSON could not be encoded: \(error)")
            }
        }
    }
}
