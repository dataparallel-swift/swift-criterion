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

// The uninstrumented reference: only the shared fixed-work protocol, linked
// against the platform allocator and Swift runtime.

import FidelityKernels

switch CommandLine.arguments.dropFirst().first {
case "--list":
    for name in fidelityKernelNames() {
        print(name)
    }
case "--describe":
    for line in fidelityKernelDescriptions() {
        print(line)
    }
case "--comparisons":
    for comparison in fidelityComparisons {
        print(comparison.group, comparison.baseline, comparison.contender)
    }
default:
    if !runFixedWorkIfRequested(adapter: "plain") {
        print("usage: FIDELITY_KERNEL=<name> fidelity-plain, or fidelity-plain --list | --describe | --comparisons")
    }
}
