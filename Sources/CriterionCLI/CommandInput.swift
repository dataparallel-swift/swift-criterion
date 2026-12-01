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

import ArgumentParser

enum EmbeddedCommandName {
    @TaskLocal static var current: String?

    static func withExecutable<Value>(_ path: String, _ operation: () throws -> Value) rethrows -> Value {
        try $current.withValue(shellName(from: path), operation: operation)
    }

    private static func shellName(from path: String) -> String? {
        // ArgumentParser inserts the name directly into shell registrations and functions.
        let characters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-".utf8
        guard let basename = path.split(separator: "/").last,
              basename.first != "-",
              basename.utf8.allSatisfy({ characters.contains($0) })
        else { return nil }
        return String(basename)
    }
}

/// No declaration matched the selected filters.
struct EmptySelection: Error {
    let message = "no benchmark cases selected"

    init() {}
}

struct CommandArgumentDiagnostic: Error {
    let message: String
    let text: String
    let status: Int32

    init<Options: ParsableCommand>(_ error: any Error, for _: Options.Type) {
        message = Options.message(for: error)
        text = Options.fullMessage(for: error)
        status = Options.exitCode(for: error).rawValue
    }
}

/// Invalid command configuration or worker protocol.
struct BenchmarkCommandError: Error, CustomStringConvertible, Sendable {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
