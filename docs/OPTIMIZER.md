# Optimizer preservation experiments

This report is for contributors choosing measurement boundaries and operation
APIs. It records experiments on Swift 6.3.3, not a public API contract or a
guarantee for arbitrary Swift programs. The fixture is independent of Criterion's
production targets. The selected implementation direction is a generic opaque
input load and a borrowed output pointer sink, using small Clang inline assembly
helpers. Output observation alone is insufficient.

## Reproduce the evidence

Run from the repository root:

```sh
scripts/probe-optimizer.sh
```

The script runs directly on Linux and uses the normal Linux container on macOS.
An optional argument selects an artifact directory; container paths must be
inside the repository mount to survive container removal. It requires Swift,
Clang, Git and standard Linux tools, without additional package dependencies.

The experiment was run on 2026-11-03 with the accompanying experiment sources.
Settings:

| Setting | Value |
| --- | --- |
| Container | `docker.io/library/swift:6.3.3-noble`, Ubuntu 24.04.5 |
| Target | `aarch64-unknown-linux-gnu`, Podman VM on macOS |
| Swift | 6.3.3 release, language mode 6 |
| Swift optimization | `-O -whole-module-optimization`, default cross-module optimization |
| Clang | 21.0.0, LLVM revision `82cdc19fa54d566969527b56f587ea8ea30bef51` |
| Separate C sink | `clang -O2 -fPIC`; no link-time optimization |
| Module boundary | separately built `ProbeSupport` shared library; client imports its Swift module |

The script saves compiler/OS information and Git state in `environment.txt`,
source hashes in `sources.sha256`, exact commands in `commands.log`, optimized
SIL, LLVM IR and assembly, runtime checks/raw durations, and `inspection.txt`
under `.build/optimizer/`. Generated artifacts stay ignored. The committed
fixture and this report preserve the experiment; rerunning regenerates artifacts.

The inspector checks arithmetic in cyclic LLVM basic blocks, ownership calls,
existential containers, dispatch and final AArch64 square-root instruction
placement. A changed compiler can legitimately require revising a negative
control. Other architectures require manual final-instruction review; the script
prints that limitation. These checks supplement inspection rather than prove
all optimizer transformations safe.

## Input opacity and output observation

The scalar probes use wrapping integer multiplication/xor and
`Double.squareRoot() + 1`. Array mapping returns a new array; an ownership probe
returns a class containing that array. Another operation explicitly copies an
input array and appends to it. All loops repeat one declared operation.

| Mechanism | Observed optimized behavior |
| --- | --- |
| Discard integer output | Arithmetic and repetition loop disappear. |
| Existing generic noninlined Swift/C sink | Output is materialized and consumed each time, but scalar square root is hoisted. |
| Inline C pointer output sink | Integer arithmetic and scalar square root are still hoisted. |
| Opaque input pointer plus inline output sink | Integer arithmetic and square root remain inside repetition, including a literal input of 49. |
| Typed word-register input/output barriers | Repeated scalar work survives without generic pointer materialization; this is not a mechanism for arbitrary Swift values. |
| Opaque Void input, workload uses an immutable capture | Captured integer computation is hoisted; unrelated captures are not obscured. |

For example, final AArch64 code for the generic integer path contains this loop
(register names and surrounding checks omitted):

```asm
loop:
    // input pointer passes through empty read/write-register asm
    ldr input, [opaque_pointer]
    mul result, input, multiplier
    eor result, result, result, lsr #17
    str result, [output_slot]
    // output pointer passes through empty input-register asm + memory clobber
    subs remaining, remaining, #1
    b.ne loop
```

The output-only control instead computes `mul`/`eor` before the loop, which
repeatedly stores the same result. Simply finding the sink or arithmetic symbol
in a binary would miss this failure. Square root also needs final assembly
inspection: LLVM can split its hardware fast path from the exceptional libm
fallback after emitting the inspected IR. The unused Double control can retain
one evaluation for libm effects; the integer control demonstrates complete
elimination without that complication.

The input helper returns its pointer through empty volatile assembly with a
read/write register operand and a memory clobber. Runtime pointer bits do not
change; only compiler knowledge changes. Loading through the returned pointer
obscures the value without pretending to mutate Swift's immutable storage.
The output helper supplies a pointer through an input register operand and a
memory clobber. Neither helper is a hardware memory fence or a deep traversal.
Both helpers inline in the specialized direct probes, leaving no C calls there.

Safety depends on keeping the pointer inside `withUnsafePointer`'s dynamic
scope, preserving its original binding and alignment, and actually returning
the same address. The async path loads an owned value during the synchronous
borrow; no unsafe pointer crosses an `await`. A production implementation must
retain these invariants and inspect code after integrating the timer and errors.

Work that depends on immutable captures, globals, or constants independent of
the supplied input can still fold or hoist. Authors should put the workload's
data in the declared input. No generic sink promises to prevent every internal
algebraic simplification or preserve operations whose returned value does not
depend on them. Representative consumer kernels still need compiler inspection.

## Types, ownership and mechanism costs

The source harness's `borrowing some Any` is generic. Its SIL takes an
`@in_guaranteed` type parameter; neither that helper nor the specialized scalar
loop constructs an existential container. The explicit `(Any) -> Any` control
does construct containers and dynamically casts its input. An existential
container does not necessarily mean a heap allocation: a Double fits inline.

Generic pointer observation still has costs. The scalar path materializes input
and output stack slots, reloads the opaque input, stores each result and receives
stack-protector checks. A borrowed sink does not make these costs disappear.
The typed register control avoids those generic slots but requires a specific
representation and is not selected as the general implementation.

Array construction, element writes, and output release remain in the repeated
map probe. The class probe retains class allocation and release in repetition.
The explicit copy/append probe retains reference ownership and CoW uniqueness
checks. The map probe does not introduce a per-operation input retain, but that
is a finding for this specialization, not a universal ownership guarantee.

Each output's harness-owned reference is released before the next operation
and before the batch returns. Runtime token checks verify this for synchronous
and suspending async operations, including a throwing async batch. Timing will
include observation and release. Any deferred work inherent in a user's output
type is not made synchronous by the harness.

The driver also prints seven sequential raw batch durations per mechanism at
one million repetitions. In the recorded run the identity-only generic barrier
loop ranged from 0.222 to 0.243 ns/repetition; the generic scalar path ranged
from 0.443 to 0.466 ns/repetition. These are diagnostic batch averages in an
uncontrolled VM, without confidence intervals or randomized comparison order.
They are not individual-call latencies, portable costs, or proof of a mechanism's
speed advantage. The sink-only controls perform different optimized work.
No baseline is subtracted: per-operation machinery contributes to a fitted
slope and cannot be removed by an OLS intercept.

## Registration and specialization

The fixture keeps inputs and outputs concrete and erases an entire batch into
`(Int) -> Void`. This avoids existential value storage, but it does not alone
make a stored operation closure statically callable:

| Definition path | Repeated operation body |
| --- | --- |
| Direct generic library call | Specialized scalar loop, no indirect operation call. |
| Generic initializer captures an operation closure | Specialized value types, but an indirect operation call remains per repetition; barrier helper calls also remain in this probe. |
| Caller forms a batch closure around the generic loop | Scalar body specializes into the loop. |
| Generic initializer captures a concrete `Workload` conformer | Scalar body specializes into the loop. |
| Group iterates registered cases | One batch dispatch per case; each case retains the behavior of its construction path. |
| Explicit Any-erased operation | Existential storage, dynamic cast and operation dispatch. |

`@inlinable` and `@inline(__always)` on the ordinary initializer and loop did
not remove the stored operation dispatch. The call-site batch control is an
experiment, not a request for users to write harness repetition loops. A macro
could produce a similar expansion, but this experiment does not justify adding
a macro dependency. A concrete workload protocol demonstrates a specialization
route at the cost of a more elaborate definition API.

Retain the closure-based definition direction and batch-level registry erasure,
while making the remaining per-operation closure cost explicit. Before freezing
the production definition API, decide whether a concrete-workload overload earns
its additional surface area. Do not claim closure registration matches direct
kernel code generation. Repeat these checks through real deferred setup,
throwing timing loops and group execution during implementation.

## Async execution

Both a nonsuspending async scalar and a `Task.yield()` operation retain work.
The latter emits an async continuation state machine with scalar work after
resumption and another yield for the next repetition. There is no task creation
in the inspected loops. Task-frame allocation is distinct from creating a Task.

The prototype accepts an explicit `isolated (any Actor)? = #isolation` parameter
and a `nonisolated(nonsending) (Input) async throws -> Output` operation type.
The stored async batch and operation also use `nonisolated(nonsending)`.
Compilation and runtime checks accept a plain non-Sendable reference input and
output from a main-actor caller, without `@unchecked Sendable`, a blocking bridge
or a per-operation Task. An isolated parameter alone was insufficient with the
ordinary async function type in language mode 6. The explicit function-type
spelling matters; merely selecting Swift 6.3 does not enable every upcoming
concurrency feature. See [SE-0461](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md).

This establishes a viable direct/registered caller-isolation path. Production
async registration, cancellation, setup isolation, result context and arbitrary
actor support still need their implementation tests. It does not establish
cost equivalence between synchronous and async operations.

## Production integration

The synchronous core now promotes the selected helpers into CCriterionSupport
and offers `BenchmarkOperation` alongside the closure API. The original probes
above remain historical evidence for their simpler boundaries. Run the integrated
check against the current package with:

```sh
scripts/check-core-codegen.sh
```

It builds Criterion in release mode and emits a separately compiled public API
client's SIL, LLVM IR and assembly under `.build/core-codegen/`, with commands,
environment information and source hashes. It follows the deferred setup
factory's references into the prepared batch callbacks and checks clock placement,
loop arithmetic, direct/indirect calls and ownership. This establishes repeated
work in representative kernels; it is not a performance comparison.

On Swift 6.3.3/Linux aarch64, with the same release flags as the original probes:

| Production path | Observed result |
| --- | --- |
| Direct nonescaping closure | The callback composition retains per-operation indirect dispatch. Nonescaping does not itself guarantee specialization. |
| Registered closure with deferred setup | Per-operation indirect dispatch remains. |
| Direct or registered concrete scalar operation | Arithmetic remains in the measured loop; no indirect operation or C barrier calls. A literal fixture also remains opaque. |
| Registered concrete array/class output | Statically resolved operations repeat inside timing; array construction and class allocation remain in repetition or its called operation, with output release inside the measured loop. |
| Registered concrete throwing operation | Repetition retains the operation and its data-dependent failure branch; no indirect operation call. |
| Ordinary group | Prepared concrete batches retain their specialization through group construction and execution. |

The direct closure result differs from the simpler direct generic-loop experiment:
the production engine accepts warmup and timed callbacks whose captures still
include the operation function. The concrete overload provides specialization
without exposing the batch count or requiring a macro. Larger kernels can retain
direct calls instead of fully inlining; their allocation/ownership behavior must
be inspected through the callee as well as the loop.

Forcing `@inline(__always)` onto the public factories was rejected experimentally:
it generated specialized transparent thunks with no-inline call-site attributes,
retaining barrier and operation calls even for concrete scalar work. Ordinary
`@inlinable` factories plus specialized kernel helpers produced the checked loops.
Rerun the checks before altering those boundaries. Production collection and
analysis policy is explained in [MEASUREMENT.md](MEASUREMENT.md).

Typed-error probes cover a payload-carrying `CoreTypedFailure` through both
registered API forms. The kernel's SIL retains its concrete error type, and
its LLVM body has no `swift_allocError`. The timed callback boxes that specific
error on its failure exit, outside cyclic repetition blocks. A second probe
compiles alongside Criterion's actual sources and calls the real internal
repetition helper: its SIL returns `@error LoopFailure`, while its optimized
loop retains arithmetic and has no existential error allocation even on failure.
This checks the operation/loop boundary separately from the host callback.
Host typed-throw reporting hooks still exist; these Linux CPU checks establish
error-type preservation, not allocation-free GPU code or device support.

### Native async integration

`AsyncKernels.swift` exercises direct and registered native async operations,
mixed groups, nonsuspending and yielding scalar work, array/class outputs and
payload-carrying typed errors. The same core-check command emits `async.sil`,
`async.ll` and `async.s` alongside the sync artifacts. `TypedLoop.swift` also
calls the actual internal async repetition helper while compiled into Criterion.

On Swift 6.3.3/Linux aarch64, work, native yield continuations, output construction
and post-observation release survive. Clock reads remain outside cyclic operation
blocks; async states contain no task-creation calls or semaphore bridge. Typed
kernel/helper SIL preserves NativeFailure/LoopFailure, and their continuation
bodies have no existential error-allocation calls, including failure exits.
Coroutine frames and error-reporting hooks can still have runtime costs.

The async inspector follows static references through function descriptors and
witness tables. That proves presence/reachability, not devirtualized calls. Some
concrete typed operations retain witness dispatch; indirect continuations and
ownership costs also remain. The runtime tests independently check operation
counts, same-task identity, actor preservation and output release before the next
operation. Neither evidence establishes sync/async performance equivalence or
allocation-free device code. The original sync checks continue to pass after
adding mixed definitions and sharing calibration policy.

### Suite registration

The production checks also register explicit synchronous and native async
comparison suites. The sync fixture retains its concrete timed batch; the async
reference graph retains arithmetic and output observation across continuation
bodies. These two checks bring the current suite to 63 checks (35 sync and 28
async). They establish work preservation for these fixtures, not devirtualization
of arbitrary registered kernels or identical timing across dispatch routes.

## Compiler anomaly and references

Passing `(Any) -> Any` to the generic operation helper crashed Swift 6.3.3
during SILGen with `Invalid conformance in type-checked AST`. The ordinary
negative erasure control therefore uses an explicit loop. A minimal optional
reproducer is retained separately and excluded from normal probe compilation:

```sh
scripts/run-linux.sh swiftc -O -swift-version 6 -parse-as-library -emit-sil \
  Tests/Fixtures/Optimizer/AnyReabstraction.swift
```

This command is expected to fail on the recorded compiler. It is evidence for
avoiding that erased path, not evidence that generic `some Any` means existential
boxing. No upstream issue was filed as part of this work.

The baseline sink uses a generic noninlined Swift helper and a C pointer sink.

[Google Benchmark's guide](https://github.com/google/benchmark/blob/main/docs/user_guide.md#preventing-optimization)
also explains why observing a result does not prevent folding or reusing an
expression. Its [typed assembly helpers](https://github.com/google/benchmark/blob/main/include/benchmark/utils.h)
provide register/memory operands rather than an Any-like value container.
Swift discussions about [empty sinks](https://forums.swift.org/t/compiler-swallows-blackhole/64305)
and [preventing hoisting](https://forums.swift.org/t/how-to-implement-a-swift-analogue-of-benchmark-donotoptimize/78241)
motivate checking the supported compiler rather than treating an annotation as
a guarantee. Their historical workarounds are not this experiment's evidence.
