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
struct CriterionEmbeddedAllocator: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target _: Target) throws -> [Command] {
        let root = context.package.directoryURL
        let script = root.appendingPathComponent("Plugins/CriterionEmbeddedAllocator/generate.sh")
        let memory = root.appendingPathComponent("Sources/CCriterionMemory")
        let support = root.appendingPathComponent("Sources/CCriterionSupport/include")
        let source = memory.appendingPathComponent("CCriterionMemory.c")
        let output = context.pluginWorkDirectoryURL.appendingPathComponent("EmbeddedAllocator.swift")
        let clang = try context.tool(named: "clang").url
        return [.buildCommand(
            displayName: "Embed Criterion's Linux allocator",
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [script.path, clang.path, support.path, source.path, output.path],
            inputFiles: [
                script,
                clang,
                source,
                memory.appendingPathComponent("include/CCriterionMemory.h"),
                support.appendingPathComponent("CCriterionAllocator.h"),
            ],
            outputFiles: [output]
        )]
    }
}
