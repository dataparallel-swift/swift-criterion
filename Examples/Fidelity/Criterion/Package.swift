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
    name: "FidelityCriterion",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "swift-criterion", path: "../../.."),
        .package(name: "FidelityKernels", path: "../Kernels"),
    ],
    targets: [
        .executableTarget(
            name: "Benchmarks",
            dependencies: [
                "FidelityDefinitions",
                .product(name: "CriterionCLI", package: "swift-criterion"),
            ]
        ),
        .target(
            name: "FidelityDefinitions",
            dependencies: [
                .product(name: "Criterion", package: "swift-criterion"),
                .product(name: "FidelityKernels", package: "FidelityKernels"),
            ]
        ),
        .executableTarget(
            name: "MemoryLinkProbe",
            dependencies: [
                .product(name: "CriterionMemory", package: "swift-criterion"),
                .product(name: "FidelityKernels", package: "FidelityKernels"),
            ]
        ),
        .target(
            name: "CanaryWork",
            dependencies: [
                .product(name: "CFidelitySupport", package: "FidelityKernels"),
            ]
        ),
        .executableTarget(
            name: "CanaryPlain",
            dependencies: ["CanaryWork"]
        ),
        .executableTarget(
            name: "CanaryTiming",
            dependencies: [
                "CanaryWork",
                .product(name: "Criterion", package: "swift-criterion"),
                .product(name: "CriterionCLI", package: "swift-criterion"),
                .product(name: "FidelityKernels", package: "FidelityKernels"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
