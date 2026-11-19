# Understand memory measurements

Interpret allocation traffic separately from heap growth and process residency.

Allocation events count successful covered allocation requests. Requested bytes
sum their full requested sizes, including reallocations. Repeated allocations of
short-lived storage can produce substantial traffic with little live heap.
Results retain totals; per-operation rates divide only those traffic totals.

Linux/glibc additionally tracks allocator-usable sizes for allocations observed
since instrumentation installation. Baseline is the tracked live heap at entry;
peak additional heap is its greatest increase above entry; exit delta can be
negative when operations release pre-scope storage. This excludes unobserved
allocation paths, allocator metadata and transient realloc working storage.
These metrics are explicitly unavailable on the current macOS backend.

Process peak RSS is the whole-process resident high-water mark through scope
exit. It includes startup, definitions, setup, warmup and instrumentation. It is
neither an operation-only peak nor a quantity to divide by operation count or
subtract as a baseline. Results record bytes and the platform source. Linux uses the current image's
`/proc/self/status` VmHWM, avoiding pre-exec peaks retained by getrusage; macOS
uses getrusage ru_maxrss. Linux RSS accounting is approximate, as documented by
the [Linux manual](https://man7.org/linux/man-pages/man5/proc_pid_status.5.html);
it is not exact physical-memory attribution.

Input is reused; referenced state is not reset. Outputs are observed and released
inside collection. Retaining output graphs needs a separate policy, not provided
by this initial runner. Allocations from all observed process threads contribute,
including async runtime activity. A benchmark must await/join its own work before
returning. No task-local attribution or automatic overhead subtraction is applied.

The Linux ledger grows with live allocations; its pages count toward process
RSS. Failed ledger growth, arithmetic overflow, hook replacement and invalid
scope transitions reject evidence. macOS uses a
private allocator hook and refuses an already-owned hook. Other allocators and
competing allocator profilers/sanitizers are unsupported. Validate each consumer
and supported platform before relying on results.
