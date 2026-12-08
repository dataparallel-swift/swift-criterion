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

import CFidelitySupport
#if canImport(Glibc)
    import Glibc
#elseif canImport(Darwin)
    import Darwin
#endif

/// Runs the shared fixed-work protocol when `FIDELITY_KERNEL` is set.
///
/// Both executables call this before benchmark collection. The loop times a
/// fixed operation count with the monotonic clock and folds each output into a
/// digest. It prints one JSON line per sample, then a summary line with the
/// process RSS high-water mark, and returns `true`. It returns `false` without
/// side effects when the variable is absent.
///
/// Environment:
/// - `FIDELITY_KERNEL`: kernel name from ``visitFidelityKernels(_:)``.
/// - `FIDELITY_OPERATIONS`: operations per sample (default: the kernel's).
/// - `FIDELITY_SAMPLES`: timed samples in this process (default: 5).
/// - `FIDELITY_WARMUP`: untimed operations first (default: operations / 10).
/// - `FIDELITY_THREAD`: `current` (default) or `secondary`, which runs the
///   protocol on a newly created thread with an 8 MiB stack.
/// - `FIDELITY_RSS_WINDOW`: on Linux, measure one batch from before input setup
///   through the end of operations using the resettable process RSS counter.
public func runFixedWorkIfRequested(adapter: String) -> Bool {
    guard let kernelName = environmentValue("FIDELITY_KERNEL") else { return false }
    let request = FixedWorkRequest(
        adapter: adapter,
        kernel: kernelName,
        operations: environmentValue("FIDELITY_OPERATIONS").flatMap { Int($0) },
        samples: environmentValue("FIDELITY_SAMPLES").flatMap { Int($0) } ?? 5,
        warmup: environmentValue("FIDELITY_WARMUP").flatMap { Int($0) },
        windowedRSS: environmentValue("FIDELITY_RSS_WINDOW") == "1"
    )

    let found: Bool
    switch environmentValue("FIDELITY_THREAD") ?? "current" {
    case "current":
        found = request.run()
    case "secondary":
        found = runOnSecondaryThread { request.run() }
    case let other:
        fatalError("FIDELITY_THREAD must be current or secondary, not \(other)")
    }
    guard found else { fatalError("unknown fidelity kernel: \(kernelName)") }
    return true
}

/// The catalogued kernel names, in registration order.
public func fidelityKernelNames() -> [String] {
    var collector = DescriptionCollector()
    visitFidelityKernels(&collector)
    return collector.names
}

/// One JSON line per catalogued kernel with its fixed operation count and any
/// exactly known allocation counts, for orchestration and analysis.
public func fidelityKernelDescriptions() -> [String] {
    var collector = DescriptionCollector()
    visitFidelityKernels(&collector)
    return collector.lines
}

private struct DescriptionCollector: FidelityKernelVisitor {
    var names: [String] = []
    var lines: [String] = []

    mutating func visit(_ kernel: some FidelityKernel) {
        names.append(kernel.name)
        let allocations = kernel.expectedAllocations.map(String.init) ?? "null"
        let bytes = kernel.expectedRequestedBytes.map(String.init) ?? "null"
        lines.append(
            #"{"record":"kernel","kernel":"\#(kernel.name)","fixed_operations":\#(kernel.fixedOperations),"#
                + #""expected_allocations":\#(allocations),"expected_requested_bytes":\#(bytes)}"#
        )
    }
}

private struct FixedWorkRequest: Sendable {
    var adapter: String
    var kernel: String
    var operations: Int?
    var samples: Int
    var warmup: Int?
    var windowedRSS: Bool

    func run() -> Bool {
        var runner = FixedWorkRunner(request: self)
        visitFidelityKernels(&runner)
        return runner.found
    }
}

private struct FixedWorkRunner: FidelityKernelVisitor {
    let request: FixedWorkRequest
    var found = false

    mutating func visit(_ kernel: some FidelityKernel) {
        guard kernel.name == request.kernel, !found else { return }
        found = true

        let operations = request.operations ?? kernel.fixedOperations
        if request.windowedRSS {
            runResidentWork(
                kernel,
                adapter: request.adapter,
                operations: operations,
                warmup: request.warmup ?? 1
            )
            return
        }
        let warmup = request.warmup ?? max(1, operations / 10)
        precondition(operations > 0 && request.samples > 0 && warmup > 0, "counts must be positive")

        let input = kernel.makeInput()
        let expected = kernel.digest(kernel.run(input))
        for _ in 1 ..< warmup {
            precondition(kernel.digest(kernel.run(input)) == expected, "warmup digest changed")
        }

        let thread = isMainThread() ? "main" : "secondary"
        for sample in 0 ..< request.samples {
            let (elapsed, combined) = measure(kernel, input: input, operations: operations)
            let consistent = combined == expected &* UInt64(truncatingIfNeeded: operations)
            print(
                #"{"record":"sample","adapter":"\#(request.adapter)","kernel":"\#(kernel.name)","#
                    + #""sample":\#(sample),"operations":\#(operations),"elapsed_ns":\#(elapsed),"#
                    + #""digest":"\#(hex(expected))","consistent":\#(consistent),"thread":"\#(thread)"}"#
            )
        }
        withExtendedLifetime(input) {}
        print(
            #"{"record":"process","adapter":"\#(request.adapter)","kernel":"\#(kernel.name)","#
                + #""warmup":\#(warmup),"samples":\#(request.samples),"#
                + #""threads":\#(threadCount()),"peak_rss_bytes":\#(peakResidentBytes())}"#
        )
    }
}

/// Times `operations` consecutive calls and wrapping-sums their digests.
///
/// The input passes through a compiler barrier on every operation, so a kernel
/// the optimizer can prove read-only is still called each time.
@inline(never)
func measure<K: FidelityKernel>(_ kernel: K, input: K.Input, operations: Int) -> (UInt64, UInt64) {
    withUnsafePointer(to: input) { storage in
        var combined: UInt64 = 0
        let start = monotonicNanoseconds()
        for _ in 0 ..< operations {
            let pointer = fidelity_opaque(storage).assumingMemoryBound(to: K.Input.self)
            combined &+= kernel.digest(kernel.run(pointer.pointee))
        }
        let end = monotonicNanoseconds()
        return (end - start, combined)
    }
}

func monotonicNanoseconds() -> UInt64 {
    #if canImport(Darwin)
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    #else
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
    #endif
}

/// The process resident high-water mark: VmHWM on Linux, ru_maxrss on Darwin.
public func peakResidentBytes() -> UInt64 {
    #if canImport(Darwin)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return UInt64(usage.ru_maxrss)
    #else
        guard let file = fopen("/proc/self/status", "r") else { return 0 }
        defer { fclose(file) }
        var line = [CChar](repeating: 0, count: 256)
        while fgets(&line, Int32(line.count), file) != nil {
            let text = String(decoding: line.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if text.hasPrefix("VmHWM:") {
                let digits = text.dropFirst(6).filter { $0.isNumber }
                return (UInt64(String(digits)) ?? 0) * 1024
            }
        }
        return 0
    #endif
}

func isMainThread() -> Bool {
    #if canImport(Darwin)
        pthread_main_np() != 0
    #else
        // /proc/thread-self resolves to "<pid>/task/<tid>"; the main thread's tid is the pid.
        var buffer = [CChar](repeating: 0, count: 64)
        let length = readlink("/proc/thread-self", &buffer, buffer.count - 1)
        guard length > 0 else { return false }
        let path = String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let parts = path.split(separator: "/")
        return parts.count == 3 && parts[0] == parts[2]
    #endif
}

private func environmentValue(_ name: String) -> String? {
    guard let value = getenv(name) else { return nil }
    let text = String(cString: value)
    return text.isEmpty ? nil : text
}

private func hex(_ value: UInt64) -> String {
    let digits = String(value, radix: 16)
    return "0x" + String(repeating: "0", count: 16 - digits.count) + digits
}

private final class ThreadBody: @unchecked Sendable {
    let body: @Sendable () -> Bool
    var result = false

    init(_ body: @escaping @Sendable () -> Bool) {
        self.body = body
    }
}

private func runOnSecondaryThread(_ body: @escaping @Sendable () -> Bool) -> Bool {
    let box = ThreadBody(body)
    var attributes = pthread_attr_t()
    pthread_attr_init(&attributes)
    pthread_attr_setstacksize(&attributes, 8 << 20)
    defer { pthread_attr_destroy(&attributes) }

    let context = Unmanaged.passRetained(box).toOpaque()
    #if canImport(Darwin)
        var thread: pthread_t?
    #else
        var thread = pthread_t()
    #endif
    let status = pthread_create(&thread, &attributes, { context in
        let raw: UnsafeMutableRawPointer? = context
        let box = Unmanaged<ThreadBody>.fromOpaque(raw!).takeRetainedValue()
        box.result = box.body()
        return nil
    }, context)
    precondition(status == 0, "pthread_create failed: \(status)")
    #if canImport(Darwin)
        pthread_join(thread!, nil)
    #else
        pthread_join(thread, nil)
    #endif
    return box.result
}

/// Reports the calling thread's role on standard error when
/// `FIDELITY_REPORT_THREAD` is set, so harness runs record where setup and
/// measurement happen.
public func reportFidelityThread(adapter: String, kernel: String) {
    guard environmentValue("FIDELITY_REPORT_THREAD") != nil else { return }
    let role = isMainThread() ? "main" : "secondary"
    var line = #"{"record":"thread","adapter":"\#(adapter)","kernel":"\#(kernel)","#
        + #""thread":"\#(role)","threads":\#(threadCount())}"# + "\n"
    line.withUTF8 { _ = write(2, $0.baseAddress, $0.count) }
}

func threadCount() -> Int {
    #if canImport(Darwin)
        0
    #else
        guard let file = fopen("/proc/self/status", "r") else { return 0 }
        defer { fclose(file) }
        var line = [CChar](repeating: 0, count: 256)
        while fgets(&line, Int32(line.count), file) != nil {
            let text = String(decoding: line.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if text.hasPrefix("Threads:") {
                return Int(String(text.dropFirst(8).filter { $0.isNumber })) ?? 0
            }
        }
        return 0
    #endif
}
