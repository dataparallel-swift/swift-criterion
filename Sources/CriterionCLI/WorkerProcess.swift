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
import Foundation
#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

enum WorkerProcess {
    enum Error: Swift.Error, CustomStringConvertible {
        case timeout(Int)
        case executableNotFound
        case executableUnavailable(String)
        /// Task cancellation, such as a signal to the parent, stopped the worker.
        case interrupted
        /// The worker's recorded diagnostic.
        case failed(String)
        /// The worker stopped without a result or diagnostic.
        case exited(status: Int32, signaled: Bool)

        var description: String {
            switch self {
            case let .timeout(seconds): "worker exceeded \(seconds) s and was terminated"
            case .executableNotFound: "cannot locate the running executable"
            case let .executableUnavailable(path): "cannot inspect worker executable at \(path)"
            case .interrupted: "interrupted"
            case let .failed(message): message
            case let .exited(status, signaled): "worker exited with \(signaled ? "signal" : "status") \(status)"
            }
        }
    }

    /// A run with this failure has no publishable document, even in memory mode.
    struct ExecutableChanged: Swift.Error, CustomStringConvertible {
        let path: String
        let label: String

        var description: String {
            "\(label) changed during collection at \(path)"
        }
    }

    struct Executable {
        let url: URL
        private let identity: FileIdentity
        private let label: String

        init(url: URL, label: String = "worker executable") throws {
            guard let identity = FileIdentity(url) else { throw Error.executableUnavailable(url.path) }
            self.url = url
            self.identity = identity
            self.label = label
        }

        func validate() throws {
            guard FileIdentity(url) == identity else { throw ExecutableChanged(path: url.path, label: label) }
        }

        var path: String {
            url.path
        }
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modificationSeconds: Int
        let modificationNanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard url.path.withCString({ fstatat(AT_FDCWD, $0, &info, 0) }) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            #if canImport(Darwin)
                let modification = info.st_mtimespec
            #else
                let modification = info.st_mtim
            #endif
            modificationSeconds = modification.tv_sec
            modificationNanoseconds = modification.tv_nsec
        }
    }

    struct Exit {
        let status: Int32
        let exited: Bool
    }

    private struct Failure: Codable {
        let message: String
    }

    /// Writes a request, runs one worker and decodes the result it writes.
    /// A failed worker reports its diagnostic through `recordFailure`.
    static func exchange<Response: Decodable>(
        _ request: some Encodable,
        as _: Response.Type,
        executable: Executable,
        flag: String,
        requestURL: URL,
        resultURL: URL,
        environment: [String: String]? = nil,
        timeout: Int? = nil
    ) async throws -> Response {
        try JSONEncoder().encode(request).write(to: requestURL, options: .withoutOverwriting)
        let exit: Exit
        do {
            exit = try await run(
                executable: executable, arguments: [flag, requestURL.path], environment: environment, timeout: timeout
            )
        } catch is CancellationError {
            throw Error.interrupted
        } catch {
            try executable.validate()
            throw error
        }
        try executable.validate()

        guard exit.exited && exit.status == 0 else {
            if let data = try? Data(contentsOf: failureURL(resultURL)),
               let failure = try? JSONDecoder().decode(Failure.self, from: data)
            {
                throw Error.failed(failure.message)
            }
            // Foundation starts each worker in its own process group, so terminal
            // signals reach only the parent, whose cancellation reports them.
            throw Error.exited(status: exit.status, signaled: !exit.exited)
        }
        return try JSONDecoder().decode(Response.self, from: Data(contentsOf: resultURL))
    }

    /// Records a worker's diagnostic for the parent's `exchange`. A diagnostic is
    /// not a partial measurement, and crashes may leave none.
    ///
    /// - Returns: Whether the parent can read the diagnostic.
    @discardableResult
    static func recordFailure(_ error: any Swift.Error, resultURL: URL) -> Bool {
        let description = String(describing: error)
        let message = description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "worker failed without a description (\(type(of: error)))"
            : description
        let data = try? JSONEncoder().encode(Failure(message: message))
        return (try? data?.write(to: failureURL(resultURL), options: .withoutOverwriting)) != nil
    }

    private static func failureURL(_ resultURL: URL) -> URL {
        resultURL.appendingPathExtension("failure")
    }

    private static func run(
        executable: Executable,
        arguments: [String],
        environment: [String: String]?,
        timeout: Int? = nil
    ) async throws -> Exit {
        let process = Process()
        process.executableURL = executable.url
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        try Task.checkCancellation()
        try executable.validate()
        try process.run()
        let deadline = timeout.map { ContinuousClock.now + .seconds($0) }
        do {
            // Poll so waiting can be cancelled, including when macOS resumes
            // this task on a different thread from the one that launched it.
            while process.isRunning {
                if let deadline, let timeout, ContinuousClock.now >= deadline {
                    throw Error.timeout(timeout)
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            try Task.checkCancellation()
        } catch {
            if process.isRunning {
                process.terminate()
                for _ in 0 ..< 25 where process.isRunning {
                    usleep(10000)
                }
                if process.isRunning {
                    _ = kill(process.processIdentifier, SIGKILL)
                }
            }
            while process.isRunning {
                usleep(1000)
            }
            throw error
        }

        return Exit(status: process.terminationStatus, exited: process.terminationReason == .exit)
    }

    /// The running executable's resolved path, whatever argv[0] says. On Linux it
    /// comes from `/proc/self/exe`.
    static func currentExecutable() throws -> URL {
        guard let url = Bundle.main.executableURL else { throw Error.executableNotFound }
        return url
    }

    private static let cancellationSignals = [SIGINT, SIGTERM, SIGHUP]

    /// Use only at an executable entry point. Workers call `resetSignals` before
    /// measuring, so a parent can terminate them on cancel. A signal ignored at
    /// launch, such as SIGHUP under `nohup`, stays ignored. An already observed
    /// parent task can forward its cancellation without replacing the handlers.
    /// Failure recovery runs before restoring the parent's dispositions.
    static func waitForCommand<T: Sendable>(
        _ task: Task<T, any Swift.Error>,
        isolation _: isolated (any Actor)? = #isolation,
        handleSignals: Bool = true,
        onFailure: ((any Swift.Error) -> Void)? = nil
    ) async throws -> T {
        let signals = handleSignals ? cancellationSignals : []
        let handlers = signals.map { number in
            let previous = signal(number, SIG_IGN)
            // Signal sources fire even for ignored signals, so skip them entirely.
            let ignored = unsafeBitCast(previous, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
            let source = ignored ? nil : DispatchSource.makeSignalSource(signal: number, queue: .global())
            source?.setEventHandler { task.cancel() }
            source?.resume()
            return (number: number, previous: previous, source: source)
        }
        defer {
            for handler in handlers {
                handler.source?.cancel()
                signal(handler.number, handler.previous)
            }
        }
        do {
            return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        } catch {
            onFailure?(error)
            throw error
        }
    }

    /// Use only at a worker's entry point, before measuring. Restores default
    /// handling of cancellation signals and unblocks them, so that the parent's
    /// termination or a signal to the worker alone stops it. Other signals keep the
    /// executable's own settings and, on Linux, the blocks of the Dispatch thread
    /// that launched the worker. Unblocking on the calling thread suffices: a
    /// process-directed signal reaches any thread that does not block it.
    static func resetSignals() {
        var signals = sigset_t()
        sigemptyset(&signals)
        for number in cancellationSignals {
            signal(number, SIG_DFL)
            sigaddset(&signals, number)
        }
        pthread_sigmask(SIG_UNBLOCK, &signals, nil)
    }
}
