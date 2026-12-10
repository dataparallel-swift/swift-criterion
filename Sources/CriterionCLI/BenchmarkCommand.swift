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

import ArgumentParser
import CCriterionSupport
import Criterion
import Foundation
#if os(macOS)
    import CCriterionMemory
    import Darwin
#else
    import Glibc
#endif

/// Standalone command that collects timing and memory from one suite.
public enum BenchmarkCommand {
    /// Dispatches the command or an internal worker on the caller's isolation.
    /// Each fresh process must reconstruct the same suite. On Linux the allocation
    /// worker loads the separately built `CriterionMemoryInterposer` product
    /// from beside the executable for allocation collection.
    public static func main(
        _ makeSuite: () throws -> BenchmarkSuite,
        metadata: BenchmarkCommandMetadata = .init(),
        isolation: isolated (any Actor)? = #isolation
    ) async {
        let commandLine = CommandLine.arguments
        let arguments = Array(commandLine.dropFirst())
        do {
            if let symbol = criterion_executable_allocator_symbol() {
                throw BenchmarkCommandError(
                    "benchmark executable defines allocator symbol \(String(cString: symbol)). "
                        + "Remove linked allocator overrides from the executable's dependencies. "
                        + "CriterionCLI loads allocation hooks in a separate worker."
                )
            }
            if arguments.first == MemoryCommand.workerFlag {
                #if os(macOS)
                    let allocator: criterion_allocator? = criterion_allocator_v1().pointee
                #else
                    let allocator: criterion_allocator? = nil
                #endif
                try await MemoryCommand.worker(
                    makeSuite, arguments: arguments, linkedAllocator: allocator, metadata: metadata, isolation: isolation
                )
                exit(0)
            }

            try memoryRequire(criterion_allocator_is_preloaded() == 0, "allocator interposer is loaded outside the allocation worker")
            if arguments.first == TimingCommand.workerFlag {
                try await TimingCommand.worker(makeSuite, arguments: arguments, isolation: isolation)
                exit(0)
            }
            if arguments.first == MemoryWorkerRequest.residentFlag {
                try await runResidentWorker(makeSuite, arguments: arguments, metadata: metadata, isolation: isolation)
                exit(0)
            }

            if arguments.first == DiagnosticCommand.workerFlag {
                try await DiagnosticCommand.worker(makeSuite, arguments: arguments, metadata: metadata, isolation: isolation)
                exit(0)
            }

            let options = try EmbeddedCommandName.withExecutable(commandLine[0]) {
                do {
                    return try BenchmarkArguments.parse(arguments)
                } catch {
                    throw CommandArgumentDiagnostic(error, for: BenchmarkArguments.self)
                }
            }
            try await run(
                makeSuite(),
                options: options,
                commandLine: commandLine,
                metadata: metadata,
                isolation: isolation
            )
        } catch let diagnostic as CommandArgumentDiagnostic {
            if diagnostic.status == 0 {
                CommandOutput.standardOutput(diagnostic.text)
            } else {
                CommandOutput.standardError(diagnostic.text)
                exit(diagnostic.status)
            }
        } catch let error as EmptySelection {
            let diagnostic = EmbeddedCommandName.withExecutable(commandLine[0]) {
                CommandArgumentDiagnostic(ValidationError(error.message), for: BenchmarkArguments.self)
            }
            CommandOutput.standardError(diagnostic.text)
            exit(diagnostic.status)
        } catch is TimingCollectionFailed {
            // Timing recovery has already reported the diagnostic and publication outcome.
            exit(1)
        } catch is CancellationError {
            CommandOutput.standardError("error: interrupted")
            exit(1)
        } catch {
            CommandOutput.standardError("error: \(error)")
            exit(1)
        }
    }

    private static func run(
        _ suite: BenchmarkSuite,
        options: BenchmarkArguments,
        commandLine: [String],
        metadata: BenchmarkCommandMetadata,
        isolation: isolated (any Actor)?
    ) async throws {
        if !options.list, !options.smoke, case let .unavailable(reason) = metadata.toolchain {
            CommandOutput.standardError("warning: compiler identification unavailable (\(reason))")
        }
        if options.list, options.mode == .memory || options.mode == .diagnostics {
            try CommandOutput.standardOutput(MemoryCommand.list(suite, options: options))
            return
        }
        if options.mode == .diagnostics {
            try await DiagnosticCommand.run(
                suite, options: options, commandLine: commandLine, metadata: metadata, isolation: isolation
            )
            return
        }
        if options.list || options.smoke || options.mode == .timing {
            let executable: WorkerProcess.Executable? = if options.list || options.smoke || options.inProcess {
                nil
            } else {
                try WorkerProcess.Executable(url: WorkerProcess.currentExecutable())
            }
            try await TimingCommand.finish(TimingCommand.collect(
                suite,
                options: options,
                commandLine: commandLine,
                metadata: metadata,
                output: CommandOutput.standardOutput,
                errorOutput: CommandOutput.standardError,
                executable: executable,
                isolation: isolation
            ))
            return
        }

        let executable = try WorkerProcess.Executable(url: WorkerProcess.currentExecutable())
        let memory = try MemoryCommand.prepare(suite, options: options, executable: executable)
        if options.mode == .memory {
            try await MemoryCommand.finish(collectMemory(
                memory,
                options: options,
                commandLine: commandLine,
                metadata: metadata,
                isolation: isolation
            ))
            return
        }
        try await collectBoth(
            suite,
            memory: memory,
            executable: executable,
            options: options,
            commandLine: commandLine,
            metadata: metadata,
            isolation: isolation
        )
    }

    private static func collectMemory(
        _ plan: MemoryCommand.Plan,
        options: BenchmarkArguments,
        commandLine: [String],
        metadata: BenchmarkCommandMetadata,
        isolation: isolated (any Actor)?
    ) async throws -> MemoryCommand.Result {
        let command = Task {
            try await MemoryCommand.collect(
                plan,
                options: options,
                commandLine: commandLine,
                metadata: metadata,
                output: CommandOutput.standardOutput,
                errorOutput: CommandOutput.standardError,
                isolation: isolation
            )
        }
        return try await WorkerProcess.waitForCommand(command)
    }

    private static func collectBoth(
        _ suite: BenchmarkSuite,
        memory plan: MemoryCommand.Plan,
        executable: WorkerProcess.Executable,
        options: BenchmarkArguments,
        commandLine: [String],
        metadata: BenchmarkCommandMetadata,
        isolation: isolated (any Actor)?
    ) async throws {
        let destination = options.output.map { URL(fileURLWithPath: $0) }
        if let destination {
            try BenchmarkFilePublication.preflight(to: destination, overwrite: options.overwrite)
        }
        // Both collectors return evidence without publishing separate files.
        var passOptions = options
        passOptions.output = nil
        passOptions.overwrite = false

        CommandOutput.standardOutput("Timing")
        let timing = try await TimingCommand.collect(
            suite,
            options: passOptions,
            commandLine: commandLine,
            metadata: metadata,
            output: CommandOutput.standardOutput,
            errorOutput: CommandOutput.standardError,
            executable: executable,
            recoveryOutputURL: destination,
            isolation: isolation
        )
        // Listing and smoke exit before entering combined collection.
        let timingDocument = timing.document!
        let memory: MemoryCommand.Result
        do {
            CommandOutput.standardOutput("Memory")
            memory = try await collectMemory(
                plan,
                options: passOptions,
                commandLine: commandLine,
                metadata: metadata,
                isolation: isolation
            )
        } catch {
            TimingCommand.recover(timingDocument, errorOutput: CommandOutput.standardError)
            throw error
        }
        let bundle = BenchmarkResultBundle(timing: timingDocument, memory: memory.document)
        if !memory.succeeded {
            recover(bundle)
            exit(1)
        }
        if let destination {
            do {
                try BenchmarkFilePublication.write(bundle.json(), to: destination, overwrite: options.overwrite)
                CommandOutput.standardOutput("JSON: \(destination.path)")
            } catch {
                CommandOutput.standardError("error: \(BenchmarkPublicationError(destination: destination, underlying: error))")
                recover(bundle)
                exit(1)
            }
        }
    }

    private static func recover(_ bundle: BenchmarkResultBundle) {
        let data: Data
        do {
            data = try bundle.json()
        } catch {
            CommandOutput.standardError("error: benchmark bundle could not be encoded: \(error)")
            return
        }
        let recovery = FileManager.default.temporaryDirectory.appendingPathComponent(
            "criterion-bundle-recovery-\(UUID().uuidString).json"
        )
        do {
            try BenchmarkFilePublication.write(data, to: recovery)
            CommandOutput.standardError("Benchmark bundle JSON recovered to: \(recovery.path)")
        } catch {
            CommandOutput.standardError("error: recovery file could not be saved: \(error)")
            CommandOutput.standardError("----- BEGIN CRITERION BUNDLE JSON -----")
            CommandOutput.standardError(String(decoding: data, as: UTF8.self))
            CommandOutput.standardError("----- END CRITERION BUNDLE JSON -----")
        }
    }

    /// Runs the command with an existing suite. The factory overload can defer
    /// suite construction until after command routing and worker configuration.
    public static func main(
        _ suite: BenchmarkSuite,
        metadata: BenchmarkCommandMetadata = .init(),
        isolation: isolated (any Actor)? = #isolation
    ) async {
        await main({ suite }, metadata: metadata, isolation: isolation)
    }

    /// Runs the command for an array of independent definitions.
    public static func main(
        _ benchmarks: [Benchmark],
        metadata: BenchmarkCommandMetadata = .init(),
        isolation: isolated (any Actor)? = #isolation
    ) async {
        await main({ try BenchmarkSuite(benchmarks: benchmarks) }, metadata: metadata, isolation: isolation)
    }
}
