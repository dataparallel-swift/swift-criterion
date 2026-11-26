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
import CCriterionAllocator
import Criterion
import CriterionCommandSupport
import CriterionMemoryCommand
import CriterionTimingCommand
#if os(macOS)
    import CCriterionMemory
    import Darwin
#else
    import Glibc
#endif

/// Build evidence stamped by the benchmark executable.
public typealias BenchmarkCommandMetadata = CriterionCommandSupport.BenchmarkCommandMetadata

/// Standalone command with timing and memory subcommands over one suite.
public enum BenchmarkCommand {
    /// Dispatches the command or an internal worker on the caller's isolation.
    /// Each fresh process must reconstruct the same suite. On Linux the memory
    /// subcommand loads the separately built `CriterionMemoryInterposer` product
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
                throw CriterionMemoryCommand.BenchmarkCommandError(
                    "benchmark executable defines allocator symbol \(String(cString: symbol)). "
                        + "Remove CriterionMemory and any linked allocator overrides from the executable's dependencies. "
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

            let mode: Mode? = try EmbeddedCommandName.withExecutable(commandLine[0]) {
                do {
                    var command = try Root.parseAsRoot(arguments.isEmpty ? ["--help"] : arguments)
                    switch command {
                    case let options as BenchmarkArguments: return .timing(options)
                    case let options as MemoryArguments: return .memory(options)
                    default:
                        try command.run()
                        return nil
                    }
                } catch {
                    throw CommandArgumentDiagnostic(error, for: Root.self)
                }
            }

            guard let mode else { return }
            let suite = try makeSuite()
            switch mode {
            case let .timing(options):
                let result = try await TimingCommand.collect(
                    suite,
                    options: options,
                    commandLine: commandLine,
                    metadata: metadata,
                    output: CommandOutput.standardOutput,
                    errorOutput: CommandOutput.standardError,
                    standalone: true,
                    isolation: isolation
                )
                TimingCommand.finish(result)
            case let .memory(options):
                let command = Task {
                    try await MemoryCommand.collect(
                        suite,
                        options: options,
                        executableURL: WorkerProcess.currentExecutable(),
                        commandLine: commandLine,
                        metadata: metadata,
                        output: CommandOutput.standardOutput,
                        errorOutput: CommandOutput.standardError,
                        isolation: isolation
                    )
                }
                try await MemoryCommand.finish(WorkerProcess.waitForCommand(command))
            }
        } catch let diagnostic as CommandArgumentDiagnostic {
            if diagnostic.status == 0 {
                CommandOutput.standardOutput(diagnostic.text)
            } else {
                CommandOutput.standardError(diagnostic.text)
                exit(diagnostic.status)
            }
        } catch let error as EmptySelection {
            CommandOutput.standardError(Root.diagnostic(error, executable: commandLine[0]))
            exit(ExitCode.validationFailure.rawValue)
        } catch let error as CriterionTimingCommand.BenchmarkCommandError {
            CommandOutput.standardError(error.diagnostic.text)
            exit(error.diagnostic.status)
        } catch let error as CriterionMemoryCommand.BenchmarkCommandError {
            MemoryCommand.fail(error)
        } catch is CancellationError {
            CommandOutput.standardError("error: interrupted")
            exit(1)
        } catch {
            CommandOutput.standardError("error: \(error)")
            exit(1)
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

private enum Mode {
    case timing(BenchmarkArguments)
    case memory(MemoryArguments)
}

private struct Root: ParsableCommand {
    static var configuration: CommandConfiguration {
        CommandConfiguration(
            commandName: EmbeddedCommandName.current ?? "benchmarks",
            abstract: "Measure benchmark timing and memory in isolated processes.",
            subcommands: [BenchmarkArguments.self, MemoryArguments.self]
        )
    }

    /// Formats a selection failure like ArgumentParser's validation errors. Those
    /// carry the parsed subcommand; an error after parsing would show root usage.
    static func diagnostic(_ error: EmptySelection, executable: String) -> String {
        EmbeddedCommandName.withExecutable(executable) {
            let names = [configuration.commandName, error.command.configuration.commandName].compactMap { $0 }
            let usage = usageString(for: error.command).replacingOccurrences(of: "\n", with: "\n       ")
            return "Error: \(error.message)\nUsage: \(usage)\n"
                + "  See '\(names.joined(separator: " ")) --help' for more information."
        }
    }
}
