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
        .library(name: "CriterionMemory", targets: ["CriterionMemory"]),
        .library(name: "CriterionReporting", targets: ["CriterionReporting"]),
        .library(name: "CriterionTimingCLI", targets: ["CriterionTimingCLI"]),
        .library(name: "CriterionMemoryCLI", targets: ["CriterionMemoryCLI"]),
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
            name: "CriterionTimingCLI",
            dependencies: [
                "Criterion",
                "CriterionCommandSupport",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "CriterionMemoryCLI",
            dependencies: [
                "Criterion",
                "CriterionMemory",
                "CriterionCommandSupport",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "CriterionMemory",
            dependencies: [
                "Criterion",
                "CCriterionMemory",
            ]
        ),
        .target(
            name: "CriterionReporting",
            dependencies: [
                "Criterion",
            ]
        ),
        .target(
            name: "CriterionCommandSupport",
            dependencies: [
                "Criterion",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .target(
            name: "CCriterionSupport"
        ),
        .target(
            name: "CCriterionMemory",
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
                "CriterionReporting",
                "CriterionTimingCLI",
            ],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
