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
import Testing

@Test func libraryProductsCanBeConsumedByAStandaloneExecutable() throws {
    let testsDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let fixture = testsDirectory.appendingPathComponent("Fixtures/PackageConsumer")
    let scratch = FileManager.default.temporaryDirectory
        .appendingPathComponent("criterion-consumer-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }

    // Build as an independent client, rather than importing package-internal
    // targets with @testable. A private scratch path avoids the outer test
    // process's SwiftPM build lock and works on Linux and native macOS.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
        "swift", "run",
        "--package-path", fixture.path,
        "--configuration", "release",
        "--scratch-path", scratch.path,
        "PackageConsumer",
    ]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(decoding: data, as: UTF8.self)

    try #require(process.terminationStatus == 0, "Consumer build/run failed:\n\(output)")
    #expect(output.contains("Criterion and CriterionCLI imported successfully"))
}
