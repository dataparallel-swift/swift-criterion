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
        try stampCommands(
            targetName: target.name,
            workDirectory: context.pluginWorkDirectoryURL,
            generator: context.tool(named: "CriterionCompilerStampGenerator").url,
            compiler: try? context.tool(named: "swiftc").url
        )
    }

    private func stampCommands(
        targetName: String,
        workDirectory: URL,
        generator: URL,
        compiler: URL?
    ) -> [Command] {
        let output = workDirectory.appendingPathComponent("CriterionBuildCompiler.swift")
        func unavailable(_ reason: String) -> [String] {
            Diagnostics.warning(reason)
            return [output.path, "--unavailable", reason]
        }
        let arguments: [String]
        let inputs: [URL]
        if let override = ProcessInfo.processInfo.environment["SWIFT_EXEC"], !override.isEmpty {
            arguments = unavailable("SWIFT_EXEC overrides the build compiler. Supply a manual compiler build stamp")
            inputs = []
        } else if let compiler {
            arguments = [output.path, "--compiler", compiler.path]
            inputs = [compiler]
        } else {
            arguments = unavailable("The build system did not provide swiftc to CriterionCompilerStamp")
            inputs = []
        }
        return [.buildCommand(
            displayName: "Generate Criterion compiler stamp for \(targetName)",
            executable: generator,
            arguments: arguments,
            inputFiles: inputs,
            outputFiles: [output]
        )]
    }
}

#if canImport(XcodeProjectPlugin)
    import XcodeProjectPlugin

    extension CriterionCompilerStamp: XcodeBuildToolPlugin {
        func createBuildCommands(context: XcodePluginContext, target: XcodeTarget) throws -> [Command] {
            try stampCommands(
                targetName: target.displayName,
                workDirectory: context.pluginWorkDirectoryURL,
                generator: context.tool(named: "CriterionCompilerStampGenerator").url,
                compiler: try? context.tool(named: "swiftc").url
            )
        }
    }
#endif
