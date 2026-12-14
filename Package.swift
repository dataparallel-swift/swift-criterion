// swift-tools-version: 6.2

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

import PackageDescription

// The generator uses the Linux build host's C toolchain. macOS uses libmalloc.
#if os(Linux)
    let allocatorTargets: [Target] = [.plugin(name: "CriterionEmbeddedAllocator", capability: .buildTool())]
    let allocatorPlugins: [Target.PluginUsage] = [.plugin(name: "CriterionEmbeddedAllocator")]
    let allocatorSettings: [SwiftSetting] = [.define("CRITERION_EMBEDDED_ALLOCATOR", .when(platforms: [.linux]))]
#else
    let allocatorTargets: [Target] = []
    let allocatorPlugins: [Target.PluginUsage] = []
    let allocatorSettings: [SwiftSetting] = []
#endif

let package = Package(
    name: "swift-criterion",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Criterion", targets: ["Criterion"]),
        .library(name: "CriterionCLI", targets: ["CriterionCLI"]),
        .plugin(name: "CriterionCompilerStamp", targets: ["CriterionCompilerStamp"]),
        .executable(name: "criterion", targets: ["CriterionTool"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.8.2"),
    ],
    targets: [
        .target(
            name: "Criterion",
            dependencies: [
                "CCriterionSupport",
            ]
        ),
        .target(
            name: "CriterionCLI",
            dependencies: [
                "Criterion",
                "CCriterionSupport",
                .target(name: "CCriterionMemory", condition: .when(platforms: [.macOS])),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: allocatorSettings,
            plugins: allocatorPlugins
        ),
        .target(
            name: "CCriterionSupport"
        ),
        .target(
            name: "CCriterionMemory",
            dependencies: ["CCriterionSupport"],
            cSettings: [
                .define("_POSIX_C_SOURCE", to: "200809L"),
                .define("_DARWIN_C_SOURCE", .when(platforms: [.macOS])),
            ]
        ),
        .plugin(
            name: "CriterionCompilerStamp",
            capability: .buildTool(),
            dependencies: ["CriterionCompilerStampGenerator"]
        ),
        .executableTarget(
            name: "CriterionTool",
            dependencies: [
                "Criterion",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "CriterionCompilerStampGenerator"
        ),
        .testTarget(
            name: "CriterionPackageTests",
            dependencies: [
                "Criterion",
                "CriterionCLI",
                "CriterionTool",
            ],
            resources: [.copy("Fixtures")]
        ),
    ] + allocatorTargets,
    swiftLanguageModes: [.v6]
)
