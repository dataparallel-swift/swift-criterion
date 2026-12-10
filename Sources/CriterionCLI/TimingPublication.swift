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
    /// Separate from measurement and process exit so publication failures can
    /// be exercised with real filesystem writes and captured output.
    static func publish(
        _ result: Result,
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
        recover(document, outputURL: result.outputURL, errorOutput: errorOutput)
        return false
    }

    static func recover(
        _ document: BenchmarkDocument,
        outputURL: URL?,
        errorOutput: (String) -> Void
    ) {
        try ResultRecovery.write(
            document.json(),
            label: "Complete benchmark JSON",
            adjacentTo: outputURL,
            errorOutput: errorOutput
        )
    }

    static func recover(
        _ document: BenchmarkTimingRecovery,
        outputURL: URL? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        errorOutput: (String) -> Void
    ) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try ResultRecovery.write(
            encoder.encode(document),
            label: "Incomplete benchmark JSON",
            adjacentTo: outputURL,
            temporaryDirectory: temporaryDirectory,
            errorOutput: errorOutput
        )
    }
}
