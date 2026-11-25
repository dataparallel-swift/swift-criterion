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

/// Shared workloads for the fidelity experiment. The library has no
/// dependencies, so the plain and Criterion executables each
/// build the same kernel source with their own dependency graph.
let package = Package(
    name: "FidelityKernels",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CFidelitySupport", targets: ["CFidelitySupport"]),
        .library(name: "FidelityKernels", targets: ["FidelityKernels"]),
        .executable(name: "fidelity-plain", targets: ["FidelityPlain"]),
        .executable(name: "fidelity-launch", targets: ["FidelityLaunch"]),
        .executable(name: "fidelity-analyze", targets: ["FidelityAnalyze"]),
    ],
    targets: [
        .target(
            name: "CFidelitySupport"
        ),
        .target(
            name: "FidelityKernels",
            dependencies: [
                "CFidelitySupport",
            ]
        ),
        .executableTarget(
            name: "FidelityPlain",
            dependencies: [
                "FidelityKernels",
            ]
        ),
        .executableTarget(
            name: "FidelityLaunch"
        ),
        .executableTarget(
            name: "FidelityAnalyze"
        ),
        .testTarget(
            name: "FidelityKernelsTests",
            dependencies: [
                "FidelityKernels",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
