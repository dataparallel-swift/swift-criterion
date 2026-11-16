# Memory measurement design

This document explains the memory design and allocator backend for contributors.
The allocator probes described here are implemented. The Swift memory runner,
command interface and persisted memory result format are the next integration
step; they are not available APIs yet.

## Process boundary

Timing and memory use separate executables and separate result documents. Only
memory executables link allocator instrumentation. Instrumentation changes
allocator behavior and scheduling even when collection is inactive, so a flag in
a timing executable is not sufficient isolation.

The initial memory command will run one selected benchmark occurrence per fresh
process. Selection and listing must not construct fixtures. Duplicate names need
an unambiguous occurrence selector; silently selecting the first match is unsafe.
A script can launch multiple commands. A parent orchestrator and combined reports
are deferred. Memory comparisons do not retain both contenders in one process.

Benchmark definitions remain shared with timing. The memory runner will reuse
operation repetition and fixture lifecycle, without timing calibration,
regression, bootstrap analysis or matched rounds. Fixed operation count is an
explicit setting. Warmup count is also recorded, with zero meaning no warmup;
there will be no hidden warmup. Counts describe complete user operations, not
iterations inside the user's operation.

The intended collection sequence is:

1. Validate options and output destination, then resolve one occurrence.
2. Install the allocator backend before constructing the selected input.
3. Run setup and any explicitly requested warmup outside collection.
4. Begin one allocation scope and execute the requested operation count.
5. End the scope on success, operation failure or cancellation.
6. Read process peak RSS before teardown, result encoding or publication.
7. Run teardown, then construct and publish the completed result.

Failure aborts the run after cleanup; an incomplete collection is not a usable
result. Failure to publish must leave completed evidence recoverable, as with
the timing command. The backend itself returns invalidity flags; integration
must convert them into failure rather than publishing suspect numbers.

## Meaning of the measurements

| Measurement | Meaning |
| --- | --- |
| Allocation events | Successful allocation notifications through the covered backend entry points during collection. A successful realloc counts once, even when the address stays the same. |
| Requested bytes | Sum of successful requests, including the full new requested size of each successful realloc. It is allocation traffic, not net growth. |
| Baseline tracked usable heap | Allocator-usable bytes belonging to still-live allocations observed since backend installation, at scope entry. It is not an inventory of the entire process heap. |
| Peak additional tracked usable heap | Maximum observed tracked live heap above its entry value, bounded below by zero. |
| Exit tracked usable heap delta | Signed change from the entry value. Frees of pre-scope tracked allocations can make this negative. |
| Process peak RSS | Whole-process resident high-water mark through the point it is read, including process startup, fixtures, warmup and instrumentation. It is not an operation-only peak or a baseline-subtractable quantity. |
| Logical payload | A caller-defined count of useful data. It cannot be inferred from allocator traffic, usable sizes or RSS. |

Allocation totals are primary evidence. Per-operation event and requested-byte
rates are derived from those totals and the recorded operation count. Heap and
RSS peaks are absolute quantities and must not be divided by the operation
count. Batch overhead is retained rather than estimated away; users can compare
explicit operation counts to investigate amortization.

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

The implemented experimental backend is in `Sources/CCriterionMemory`. It is
compiled only by the isolated probe script; it is not linked into either Swift
library or the timing examples. No public Swift memory product exists yet.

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

The Linux ledger is a fixed-capacity hash table in BSS, with backward-shift
deletion and no allocations of its own. It holds at most 65,536 live pointers;
on the validated 64-bit environment its virtual storage is 1 MiB. Pages touched
by instrumentation contribute to RSS even though they do not contribute to the
tracked application heap. Capacity exhaustion or arithmetic overflow permanently
invalidates evidence for that process. Increasing the ledger size changes the
instrumentation configuration and must be recorded by the eventual result
format. An untracked free does not subtract bytes that were never recorded.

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
checks ledger churn at full capacity and permanent capacity-exhaustion failure.
macOS additionally checks a custom zone, refusal of an existing logger and
replacement of the installed hook.

These establish the backend's observed behavior under the tested conditions.
They do not yet establish Swift runner overhead, Swift output destruction,
async runtime contributions, process RSS collection or memory result persistence.
Those need independent integration fixtures before exposing reusable metrics.
See [the contributor validation guide](DEVELOPMENT.md#check-the-memory-backend)
for commands and [extraction provenance](EXTRACTION.md#memory-backend-provenance)
for source revisions.
