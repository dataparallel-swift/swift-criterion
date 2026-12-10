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
import PackagePlugin

@main
struct CriterionCompilerStamp: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let generator = try context.tool(named: "CriterionCompilerStampGenerator").url
        let output = context.pluginWorkDirectoryURL.appendingPathComponent("CriterionBuildCompiler.swift")
        func unavailable(_ reason: String) -> [String] {
            Diagnostics.warning(reason)
            return [output.path, "--unavailable", reason]
        }
        let arguments: [String]
        let inputs: [URL]
        if let override = ProcessInfo.processInfo.environment["SWIFT_EXEC"], !override.isEmpty {
            arguments = unavailable("SWIFT_EXEC overrides the build compiler. Supply a manual compiler build stamp")
            inputs = []
        } else if let compiler = try? context.tool(named: "swiftc").url {
            arguments = [output.path, "--compiler", compiler.path]
            inputs = [compiler]
        } else {
            arguments = unavailable("SwiftPM did not provide swiftc to CriterionCompilerStamp")
            inputs = []
        }
        return [.buildCommand(
            displayName: "Generate Criterion compiler stamp for \(target.name)",
            executable: generator,
            arguments: arguments,
            inputFiles: inputs,
            outputFiles: [output]
        )]
    }
}
