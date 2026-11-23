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

package enum EmbeddedCommandName {
    @TaskLocal package static var current: String?

    package static func withExecutable<Value>(_ path: String, _ operation: () -> Value) -> Value {
        $current.withValue(shellName(from: path), operation: operation)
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

/// Parses a command that is embedded in a caller's executable.
package enum CommandInput<Options: ParsableCommand> {
    case options(Options)
    case information(String)

    package init(_ arguments: [String], executablePath: String) throws(CommandArgumentDiagnostic) {
        let parsed: Result<Self, CommandArgumentDiagnostic> = EmbeddedCommandName.withExecutable(executablePath) {
            do {
                return try .success(.options(Options.parse(arguments)))
            } catch {
                let diagnostic = CommandArgumentDiagnostic(error, for: Options.self)
                if diagnostic.status == 0 {
                    return .success(.information(diagnostic.text))
                }
                return .failure(diagnostic)
            }
        }
        self = try parsed.get()
    }
}

package struct CommandArgumentDiagnostic: Error {
    package let message: String
    package let text: String
    package let status: Int32

    package init<Options: ParsableCommand>(_ error: any Error, for _: Options.Type) {
        message = Options.message(for: error)
        text = Options.fullMessage(for: error)
        status = Options.exitCode(for: error).rawValue
    }
}
