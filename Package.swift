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

let package = Package(
    name: "swift-criterion",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Criterion", targets: ["Criterion"]),
        .library(name: "CriterionCLI", targets: ["CriterionCLI"]),
        .library(name: "CriterionMemory", targets: ["CriterionMemory"]),
        .library(name: "CriterionMemoryInterposer", type: .dynamic, targets: ["CCriterionMemory"]),
        .library(name: "CriterionReporting", targets: ["CriterionReporting"]),
        .executable(name: "criterion-plot", targets: ["CriterionPlot"]),
        .executable(name: "criterion-report", targets: ["CriterionReport"]),
        .executable(name: "criterion-compare", targets: ["CriterionCompare"]),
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
                "CriterionAllocation",
                .target(name: "CCriterionMemory", condition: .when(platforms: [.macOS])),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "CriterionMemory",
            dependencies: [
                "Criterion",
                "CCriterionMemory",
                "CriterionAllocation",
            ]
        ),
        .target(
            name: "CriterionAllocation",
            dependencies: ["Criterion", "CCriterionSupport"]
        ),
        .target(
            name: "CriterionReporting",
            dependencies: [
                "Criterion",
            ]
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
        .executableTarget(
            name: "CriterionPlot",
            dependencies: [
                "Criterion",
                "CriterionReporting",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "CriterionReport",
            dependencies: [
                "Criterion",
                "CriterionReporting",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "CriterionCompare",
            dependencies: [
                "CriterionReporting",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "CriterionPackageTests",
            dependencies: [
                "Criterion",
                "CriterionCLI",
                "CriterionReporting",
            ],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
