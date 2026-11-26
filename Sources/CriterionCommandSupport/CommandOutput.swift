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

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Best-effort terminal output from the command parent. Failed writes must let
/// collection, worker cleanup and JSON publication proceed.
package enum CommandOutput {
    package static func standardOutput(_ text: String) {
        writeLine(text, to: STDOUT_FILENO)
    }

    package static func standardError(_ text: String) {
        writeLine(text, to: STDERR_FILENO)
    }

    private static func writeLine(_ text: String, to descriptor: Int32) {
        #if canImport(Darwin)
            // Darwin can deliver SIGPIPE to another thread. Suppress it on this
            // descriptor only for the write, so workers inherit the original flag.
            let original = fcntl(descriptor, F_GETNOSIGPIPE)
            guard original >= 0 else { return }
            if original == 0 {
                guard fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0 else { return }
            }
            defer {
                if original == 0 { _ = fcntl(descriptor, F_SETNOSIGPIPE, 0) }
            }
            _ = writeAll(text, to: descriptor)
        #else
            var pipeSignal = sigset_t()
            sigemptyset(&pipeSignal)
            sigaddset(&pipeSignal, SIGPIPE)
            var originalMask = sigset_t()
            guard pthread_sigmask(SIG_BLOCK, &pipeSignal, &originalMask) == 0 else { return }
            defer { pthread_sigmask(SIG_SETMASK, &originalMask, nil) }

            var pending = sigset_t()
            guard sigpending(&pending) == 0 else { return }
            let pipeSignalWasPending = sigismember(&pending, SIGPIPE) == 1
            let error = writeAll(text, to: descriptor)

            // Consume the signal raised by this write before restoring the mask.
            // Leave a previously pending SIGPIPE available to the caller.
            if error == EPIPE, !pipeSignalWasPending,
               sigpending(&pending) == 0, sigismember(&pending, SIGPIPE) == 1
            {
                var received: Int32 = 0
                sigwait(&pipeSignal, &received)
            }
        #endif
    }

    private static func writeAll(_ text: String, to descriptor: Int32) -> Int32 {
        var line = text + "\n"
        return line.withUTF8 { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = write(descriptor, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                guard written == -1 else { return EIO }
                let error = errno
                if error == EINTR { continue }
                return error
            }
            return 0
        }
    }
}
