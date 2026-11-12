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

import Dispatch
import ProbeSupport

@main
enum Driver {
    /// Non-Sendable state verifies the caller-isolated path. Events establish
    /// synchronous output destruction and async completion, not optimizer opacity.
    final class State {
        var live = 0
        var completed = 0
    }

    final class Token {
        let state: State

        init(_ state: State) {
            self.state = state
            precondition(state.live == 0)
            state.live += 1
            state.completed += 1
        }

        deinit {
            state.live -= 1
        }
    }

    @MainActor
    static func main() async throws {
        let count = Int(CommandLine.arguments.dropFirst().first ?? "100000")!
        precondition(count > 0)
        let input = 49.0
        eliminated(input, count)
        integerEliminated(49, count)
        integerOutputOnly(49, count)
        integerInputOutput(49, count)
        capturedInput(49, count)
        sourceSink(input, count)
        outputOnly(input, count)
        inputOutput(input, count)
        constant(count)
        collection([1, 2, 3, 4], 16)
        ownership([1, 2, 3, 4], 16)
        cow([1, 2, 3, 4], 16)
        group([registered(input), registered(81)], count)
        group([callsiteRegistered(input), protocolRegistered(input)], count)
        erased(input).run(16)
        await asyncScalar(input, count)
        await asyncSuspending(input, 16)

        let state = State()
        runBatch(state, count: 10) { Token($0) }
        precondition(state.live == 0 && state.completed == 10)

        do {
            try await runAsyncBatch(state, count: 10) { state in
                MainActor.assertIsolated()
                await Task.yield()
                MainActor.assertIsolated()
                if state.completed == 15 {
                    throw ProbeFailure.expected
                }
                return Token(state)
            }
            preconditionFailure("throwing operation must stop the batch")
        } catch ProbeFailure.expected {
            precondition(state.live == 0 && state.completed == 15)
        }

        let registeredAsync = AsyncRegisteredCase(state) { value in
            MainActor.assertIsolated()
            await Task.yield()
            MainActor.assertIsolated()
            return Token(value)
        }
        try await registeredAsync.batch(10)
        precondition(state.live == 0 && state.completed == 25)

        // Diagnostic mechanism costs, not benchmark estimates. Print each raw
        // batch duration; there are no thresholds or baseline subtraction.
        for (name, batch) in [
            ("source-sink", sourceSink),
            ("output-only", outputOnly),
            ("input-output", inputOutput),
            ("register-barrier", registerBarrier),
        ] {
            for _ in 0 ..< 7 {
                let start = DispatchTime.now().uptimeNanoseconds
                batch(input, count)
                let duration = DispatchTime.now().uptimeNanoseconds - start
                print("\(name),\(count),\(duration)")
            }
        }
        for _ in 0 ..< 7 {
            let start = DispatchTime.now().uptimeNanoseconds
            mechanismOnly(49, count)
            let duration = DispatchTime.now().uptimeNanoseconds - start
            print("mechanism-only,\(count),\(duration)")
        }

        print("lifetime, caller-isolation, suspension and fail-fast checks passed")
    }

    enum ProbeFailure: Error { case expected }
}
