# Memory measurement design

This document explains the memory design and allocator backend for contributors.
The allocator probes, fixed-count Swift runner, parent/worker command and memory
result format are implemented. Public command contracts live in CriterionCLI. See the [benchmark executable tutorial](../Sources/CriterionCLI/CriterionCLI.docc/StandaloneBenchmarks.md).

## Process boundary

Timing and memory use separate workers and result documents. On Linux the
parent extracts the embedded allocator library into a private run directory
and probes an executable mapping before either collection phase. It keeps
the staged file for the run and preloads it only for allocation workers. This
keeps glibc wrappers out of timing and RSS workers, including at startup. On
macOS the unified executable installs the system allocator logger only in the
allocation worker.

The memory command launches two fresh workers for each supported occurrence.
The command launches itself in both worker modes. Filters may select
multiple benchmarks. Duplicate names remain separate occurrences. A manifest
check resolves exactly one occurrence in each worker before setup.
Report composition can present timing and memory documents together. Saved memory comparison uses two runs as
described in [result methods](RESULTS.md#comparing-saved-memory-runs).

The parent collects separate worker results; its allocations and RSS are not
worker measurements. Worker result transport must be separate from benchmark
stdout/stderr. Workers run sequentially. Failure stops scheduling and produces
an incomplete document containing earlier complete pairs and the failed
occurrence. Publication follows timing's preflight and recovery policy.
Comparison declaration index and baseline/contender roles are retained.

On Linux the shared library exports a versioned function table. The allocation
worker checks its origin and the origin of every covered allocator entry
point before installing the backend. The launcher records the library's file
identity alongside the executable and rejects changes during a run. After
the loader has loaded the interposer, the worker restores the original
preload environment before it constructs the suite, so subprocesses started
by a benchmark inherit the caller's environment.

Benchmark definitions remain shared with timing. The memory runner reuses
operation repetition and fixture lifecycle, without timing calibration,
regression, bootstrap analysis or matched rounds. Fixed operation count is an
explicit setting. Warmup count is also recorded; it defaults to one operation so
first-use allocations are excluded, and zero disables it. There is no hidden
warmup. Counts describe complete user operations, not iterations inside the
user's operation.

Both workers prepare the same definition, run the shared fixed-count lifecycle,
and return evidence after successful teardown. They recreate the fixture and
use the same operation count, warmup count and caller isolation supplied by their
respective entry points. The allocation worker installs the backend before setup
and brackets only the operations in one scope. It closes the scope on success
or failure. The RSS worker reads the high-water mark after operations and before
teardown, with the fixture still live. The command joins the two replies before
display or publication. Backend invalidity rejects the allocation result.

## Meaning of the measurements

| Measurement | Meaning |
| --- | --- |
| Allocation events | Successful allocation notifications through the covered backend entry points during collection. A successful realloc counts once, even when the address stays the same. |
| Requested bytes | Sum of successful requests, including the full new requested size of each successful realloc. It is allocation traffic, not net growth. |
| Baseline tracked usable heap | Allocator-usable bytes belonging to still-live allocations observed since backend installation, at scope entry. It is not an inventory of the entire process heap. |
| Peak additional tracked usable heap | Maximum observed tracked live heap above its entry value, bounded below by zero. |
| Exit tracked usable heap delta | Signed change from the entry value. Frees of pre-scope tracked allocations can make this negative. |
| Process peak RSS | Whole-process resident high-water mark of the RSS worker, including startup, fixtures and warmup through the end of the operation batch. |
| RSS window baseline | The RSS worker's high-water mark immediately after reset, following suite construction and selection. |
| Peak RSS increase | Highest observed RSS in the window minus its baseline, covering setup, warmup and the operation batch. |
| Logical payload (not collected) | A caller-defined count of useful data. It cannot be inferred from allocator traffic, usable sizes or RSS. |

Allocation totals are primary evidence. Per-operation event and requested-byte
rates are derived from those totals and the recorded operation count. Heap and
RSS peaks are absolute quantities and must not be divided by the operation
count. Batch overhead is retained rather than estimated away; users can compare
explicit operation counts to investigate amortization.

### Resident memory window

The Linux RSS worker saves `VmHWM`, writes `5` to `/proc/self/clear_refs`
and reads the new high-water mark just before entering the fixed-count
lifecycle. Linux resets the counter to current RSS. The worker samples the
peak again just after the operations with the fixture still live. The
whole-process peak is the maximum of the readings across the reset. The
write changes the high-water mark observed by code inside the RSS worker.

The increase describes the process as it entered this window. It includes
anonymous, file-backed and shared pages, and can include runtime work.
Reusing pages already resident when the window opens can make the increase
smaller than in a standalone program starting from a different baseline.
Linux RSS accounting is approximate and batched. Small increases can read
as zero, particularly with more CPUs or larger pages.

When procfs prevents resetting or the window observations are unusable,
the worker records an unavailable reason and reports the whole-process peak
when it can be read. macOS reports its process peak from `ru_maxrss`. The
window is unavailable because macOS lacks an equivalent resettable RSS
counter.

Tracked heap follows completed allocation notifications, not the allocator's
internal transient working set. Moving realloc can briefly hold old and new
storage internally; the ledger does not expose that transient peak. It excludes
allocator metadata and fragmentation outside usable size, stack, direct mmap,
code/file mappings, GPU storage and allocation paths the backend does not see.

Prerequisite input must stay alive through scope exit. Releasing pre-scope state
can offset new heap growth, so the runner retains its input and callers control
lifetimes within reference graphs. Each operation's returned output is observed
and released inside collection, matching the timing operation boundary. Measuring
retained output graphs requires a separate explicit policy, which is deferred.
Setup work can itself be measured by putting construction in the operation.

## Backend coverage

The backend is in `Sources/CCriterionMemory`. On a glibc Linux build host,
the `CriterionEmbeddedAllocator` build-tool plugin compiles the C source with
Clang and generates Swift source containing the shared object's bytes. The
shared object has no Swift runtime dependency. The plugin uses the host C
toolchain and embeds only a matching ARM64 or x86-64 glibc payload. Use a
container targeting the deployment architecture for relocated builds. On macOS
the command links the system logger backend. An isolated consumer package
exercises both worker paths.

| Backend | Allocation traffic | Tracked usable heap |
| --- | --- | --- |
| Linux/glibc | malloc, calloc, realloc, free, posix_memalign, aligned_alloc and memalign wrappers | Available for allocations seen by those wrappers after installation |
| macOS | Successful allocation notifications delivered to the private libmalloc malloc_logger callback, including the tested default and custom-zone paths | Unavailable |
| Other allocators/platforms | Unavailable | Unavailable |

The Linux backend forwards to glibc-private entry points, avoiding recursive
symbol lookup during allocation. It is not a musl or replacement-allocator
backend. Calls made internally by libc or through unwrapped interfaces need not
pass through these wrappers. In particular, valloc, pvalloc, direct custom-zone
function-pointer calls, and replacement allocators have no coverage claim.

The macOS backend derives from swift-tracy's interception mechanism, without a
Tracy dependency. Its callback does not allocate, invoke Swift, or dereference
freed pointers. It counts only successful allocation notifications. The
[Apple allocator source](https://github.com/apple-oss-distributions/libmalloc/blob/main/src/malloc.c)
shows realloc notifications after the underlying zone operation: the old
pointer cannot safely be queried at that point. Accurate live-heap inventory
therefore needs a separate validated mechanism. Zero-valued heap fields with a
false capability flag mean unavailable, not a zero-byte measurement.

An existing macOS logger is refused, not replaced or chained. Replacing the hook
after installation invalidates collection. This backend uses private APIs and
requires validation on each supported environment. The current evidence covers
Linux/glibc aarch64 in the Noble container and Darwin 25.6.0 arm64; it does not
establish support for every macOS version or architecture.

## Accounting and concurrency

A mutex serializes scope transitions and counter changes. On Linux it also
serializes the underlying allocator calls with ledger updates, preventing a
freed address being reused by another hooked allocation before removal. This is
profiling instrumentation, not a source of valid timing observations.

The Linux ledger is an open-addressing hash table with Fibonacci hashing and
backward-shift deletion. It starts with 4,096 slots (64 KiB) in BSS and doubles
into `mmap`'d storage whenever it would exceed half full, so it never calls the
allocator it instruments and probes stay short. Rehashing is linear in live
entries but happens only on doubling; one million live allocations cost about
0.07 µs per malloc or free in the validated container. The table holds up to
2^30 slots. Its pages count toward the allocation worker’s RSS, at roughly 32 bytes per live
allocation, even though they are outside the tracked application heap. The
result records the final slot count.

If the ledger cannot grow, or a counter overflows, evidence is permanently
invalid for that process, and ledger work stops so an invalid run fails promptly.
The test-only `CRITERION_MEMORY_TEST_LEDGER_LIMIT` environment variable caps the
slot count to exercise that path; a malformed value refuses installation. An
untracked free does not subtract bytes that were never recorded.

Installation is process-lifetime and must occur before setup while application
workers are quiescent. Scopes cannot overlap. The backend does not support
sanitizer or competing allocator-profiler combinations. Counter callbacks include
observed allocations from all process threads. Async execution and runtime
workers can contribute; no task-local attribution is promised. Work belonging to
the operation must finish before scope exit. Joining workers before scope exit
makes the notification boundary explicit; memory fences alone cannot turn an
unfinished allocator call into a completed event.

## Validation boundary

The isolated C fixtures test known requests, successful/failed/in-place realloc,
zero-size requests, aligned allocation, pre-install frees, pre-scope lifetimes,
retention, scope misuse, concurrent counts and overflow rejection. Linux also
builds the ledger with an 8-slot initial table to force repeated growth, dense
collisions and backward-shift deletion over permuted frees, and with a 64-slot
cap to check permanent capacity failure.
macOS additionally checks a custom zone, refusal of an existing logger and
replacement of the installed hook.

These establish the backend's observed behavior under the tested conditions.
Independent Swift fixtures cover known allocation increments, output destruction,
scope cleanup after throws/cancellation, signed pre-scope frees, touched setup RSS,
manifest checks, fresh-process identity, duplicate selection, result persistence
and publication recovery. Collection retains dispatch/runtime traffic rather than
subtracting a constant; no-op probes record representative overhead in the logbook.
Linux reads the current executable image's VmHWM from /proc/self/status in
kibibytes and multiplies by 1024; Darwin getrusage ru_maxrss is already bytes.
Linux getrusage was rejected after a fixture exposed a pre-exec high-water mark
inherited from its launcher. VmHWM uses the current mm's high-water accounting;
see [Linux task memory reporting](https://github.com/torvalds/linux/blob/v6.12/fs/proc/task_mmu.c).
Linux RSS counters are approximate; see the [Linux manual](https://man7.org/linux/man-pages/man5/proc_pid_status.5.html).
These are platform/kernel resident-accounting metrics, not exact physical-memory
attribution. The read happens after operations and before teardown.
See [the contributor validation guide](DEVELOPMENT.md#check-the-memory-backend)
for commands and [extraction provenance](EXTRACTION.md#memory-backend-provenance)
for source revisions.

## Execution and persistence boundaries

The prepared benchmark already captures an untimed repetition closure and its
teardown. Package-only `withFixedOperationsAsync` keeps that fixture alive and
shares warmup, repetition and cleanup between both memory passes. The RSS read
lives in the uninstrumented C support target. The runner inherits caller
isolation and checks for cancellation at phase boundaries.

The command writes a private version 1 request containing
full declaration manifest, global occurrence selector, effective counts and result
path. Each child validates the manifest before setup and writes only its own
evidence after cleanup. Parent and benchmark stdout/stderr stay separate from
protocol JSON. Child crashes, invalid replies, cancellation and a worker
exceeding `--timeout` abort scheduling. The parent terminates a cancelled or
timed-out child, escalating to SIGKILL after a bounded SIGTERM grace period.
The temporary transport survives until the aggregate is assembled.

Memory schema 1 has kind `criterion-memory` and method
`fixedCount-allProcessThreads-observeRelease-splitRSS-v1`. Completed records
carry allocation evidence and provenance in `result` and `provenance`.
`residentWorker` holds peak RSS, its platform source, process ID,
provenance and the [window evidence](RESULTS.md#resident-memory-evidence).
Worker provenance records the public command line. The reader
requires two fresh process and run identities for every measured occurrence.
Full-width unsigned metrics and
signed heap deltas are canonical decimal strings. Bounded counts and selectors
are JSON-safe numbers. Timing uses its own [document schema](RESULTS.md).
