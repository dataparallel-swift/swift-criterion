// swift-tools-version: 6.3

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
        .library(name: "CriterionTimingCLI", targets: ["CriterionTimingCLI"]),
        .library(name: "CriterionMemoryCLI", targets: ["CriterionMemoryCLI"]),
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
            ]
        ),
        .target(
            name: "CriterionMemoryCLI",
            dependencies: [
                "Criterion",
                "CriterionMemory",
                "CriterionCommandSupport",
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
            name: "CriterionCommandSupport",
            dependencies: [
                "Criterion",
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
        .testTarget(
            name: "CriterionPackageTests",
            dependencies: [
                "Criterion",
                "CriterionTimingCLI",
            ],
            resources: [.copy("Fixtures")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
