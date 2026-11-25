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

import CanaryWork
import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments {
case ["--verify"]:
    verifyScalar(canaryScalar(scalarInput))
    verifyArray(canaryArray(arrayInput))
    print("verified plain scalar and array outputs")
case let args where args.count == 3 && args[0] == "--summarize":
    guard let repetitions = Int(args[2]), repetitions > 0 else {
        fatalError("expected a positive repetition count")
    }
    try summarize(URL(fileURLWithPath: args[1], isDirectory: true), repetitions: repetitions)
case let args where args.count == 1:
    guard let canary = InlineCanary(rawValue: args[0]) else {
        fatalError("expected scalar or array")
    }
    print(canary.plainMedian())
default:
    fatalError("usage: CanaryPlain scalar|array|--verify|--summarize DIRECTORY REPETITIONS")
}
