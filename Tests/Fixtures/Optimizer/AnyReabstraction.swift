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

/// Intentionally excluded from the normal probe compilation. Optional compiler
/// regression reproducer; see docs/OPTIMIZER.md. No C support is required.
public func genericCall<Input>(_ input: Input, operation: (Input) -> some Any) {
    _ = operation(input)
}

public func erasedCall(_ input: Any, operation: (Any) -> Any) {
    genericCall(input, operation: operation)
}
