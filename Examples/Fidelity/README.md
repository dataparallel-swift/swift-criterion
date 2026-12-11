# Measurement fidelity experiment

Measure how Criterion changes the execution of the same workload. The fixture
runs deterministic kernels in a plain executable and under Criterion. It
compares timing and resident memory against plain execution, and checks
allocation counts against the workload’s known behavior.

The full experiment runs on Linux. On macOS, use the Noble Swift container.
Start with the focused canaries for a shorter check.

## Run the focused canaries

```sh
scripts/run-linux.sh -- Examples/Fidelity/collect-canaries.sh .build/fidelity/canaries-before
```

Choose a new output directory for each run. Pass a repetition count after the
directory to override the five timing trials. Pass extra timing CLI options after
`--` when comparing worker policies; `-- --in-process` collects each command in
one process. Keep the other settings and the toolchain fixed across a
before-and-after run. The same script can run directly with the native macOS
toolchain.

- **Suite order.** Run 1,000-byte churn alone, first in a two-benchmark suite,
  and after the 256² heat stencil that allocates fresh grids. Compare the
  per-process ranges and the worker identities. The three positions should
  agree within run-to-run variation when the timing command isolates cases.
- **Inlining and ownership.** Compare an inlinable integer operation and a
  copy-and-mutate array operation. Each runs in a separately linked plain loop,
  the same loop inside the timing executable, a registered closure, and a
  concrete operation. The plain loops report a median of five equal-sized
  batches. Criterion reports its regression slope. An independent diagnostic
  invocation checks the outputs, array input integrity, invocation counts, and
  release of an output token before the next call or teardown.
- **Allocation counts.** Compare raw totals with source-derived expectations
  for the allocation-free dot product and known 64-byte churn at 1, 10, and
  1,000 operations. A constant excess identifies scope overhead. Growth with
  operation count identifies additional per-operation traffic.

The script keeps raw JSON, process logs, toolchain and revision information, and
a `summary.md` with medians, process ranges, and raw allocation totals. For
compiler attribution, disassemble the two canary executables from the release
build. Inspect the caller loops for the two operations in each executable.

```sh
bin=$(swift build --package-path Examples/Fidelity/Criterion \
  --scratch-path .build/fidelity-canaries -c release --show-bin-path)
objdump -d "$bin/CanaryPlain" | swift demangle > plain-disassembly.txt
objdump -d "$bin/CanaryTiming" | swift demangle > timing-disassembly.txt
```

Look for `plainScalarBatch`, `plainArrayBatch`, and `canarySuite`. The
registered concrete batch functions can also carry `ScalarOperation` or
`ArrayOperation` in their names. Follow the closure callbacks into the
repetition loop to check indirect calls, and check the array path for uniqueness
checks and release.

### Check matched rounds

After building the canaries, collect the matched dot products and their
independently measured references from the same executable.

```sh
"$bin/CanaryTiming" --only-timing --filter matched/ --worker-repetitions 10 \
  --target-ms 20 --samples 20 --resamples 300 --observe-environment -o matched.json
```

`matched/equal` pairs two 4,096-element dot products. `matched/double` measures
a 4,096-element baseline against an 8,192-element contender. Each pair should
share a worker and record a complete round per sample. Compare the equal-work
ratio with 1 and the doubled-work ratio with the ratio of the two independent
reference medians. Ratios divide baseline by contender, so doubled work
should produce a value near 0.5. Use the worker ranges and the recorded first
batch thread roles when interpreting differences.

## Run the full experiment

```sh
scripts/run-fidelity.sh
```

This builds a Podman image per toolchain from [Containerfile](Containerfile),
builds both packages, collects observations in fresh processes in a seeded
random order, and writes `summary.md` and `observations.csv` under
`.build/fidelity/results/<UTC time>/`. Useful variations:

```sh
# One toolchain, fewer repetitions, a subset of kernels.
scripts/run-fidelity.sh --swift 6.3.3 -- --repetitions 3 --kernels "tree/objects-14 tree/arena-14"

# Reanalyze existing results.
swift build -c release --package-path Examples/Fidelity/Kernels --product fidelity-analyze
Examples/Fidelity/Kernels/.build/release/fidelity-analyze .build/fidelity/results/<run>

# Compare glibc with jemalloc in the plain executable, after a build.
scripts/run-linux.sh --image localhost/swift-fidelity:6.2.4 -- Examples/Fidelity/allocator-probe.sh
```

`collect.sh --kinds` limits a run to some kinds of observation and
`--configurations` to some harness configurations; `--help` on either script
lists its options. On native Linux the scripts use the installed
toolchain and do not switch versions.

## Layout

| Path | Contents |
| --- | --- |
| [Kernels](Kernels) | `FidelityKernels`, the shared workloads and fixed-work loop; `fidelity-plain`, the uninstrumented reference; `fidelity-launch`, which records a child's elapsed time and resource usage; `fidelity-analyze`. It has no dependencies. |
| [Criterion](Criterion) | The `Benchmarks` executable registers every kernel and each decision pair as a comparison. This package also contains the canary executables. |
| [build.sh](build.sh), [collect.sh](collect.sh) | Container-side build and collection for one toolchain. |
| [allocator-probe.sh](allocator-probe.sh) | Runs kernels in the plain executable with glibc and with jemalloc preloaded, printing jemalloc's allocations per size class and each process's time. |

Each kernel's `run` method is compiled once per package without inlining, so
collection can check whether the executables contain the same machine code.
Outputs are scalars, and each kernel's digest must agree across executables.

## What is collected

| Kind | Process | Question |
| --- | --- | --- |
| `fixed` | The shared fixed-work loop runs in the plain executable on the main or a secondary thread, and in the Criterion benchmark executable before measurement starts. | How does linking Criterion affect the workload? |
| `harness` | Criterion measures one kernel per command with default settings. | How does Criterion’s timing estimate compare with the plain loop? |
| `memory` | Criterion's memory command with the kernel's fixed operation count. | Are allocation counts and bytes exact? |
| `rss` | Optional Linux sweep. Runs the fixed-work loop in the plain and Criterion executables, and the normal Criterion RSS worker. | How much does executable and worker startup change the RSS baseline and increase? |
| `compare` | Criterion matched-round comparisons of each decision pair. | Does the comparison agree with separate measurements? |
| `suite` | Criterion measures the full kernel suite. Use `-- --in-process` in the canaries to test single-process timing. | Do earlier benchmarks change later ones? |

Every run directory keeps its metadata, stdout and stderr, external resource
usage and harness result files; `environment/` records the toolchain, kernel,
glibc, CPU, linkage, kernel code hashes, and the shuffled plan and its balance.

Run the windowed RSS sweep with `-- --kinds rss` on `run-fidelity.sh`.
All three modes use one fixed-count batch and one warmup operation. Set
`FIDELITY_WARMUP=0` in the collection environment to exercise zero warmup.
The analyzer writes the entry, increase and whole-process peak alongside the
other records in `observations.csv`. Use the separate `fixed` kind to check
kernel digests.

## Add a kernel

Conform a type to `FidelityKernel` in `Kernels/Sources/FidelityKernels`, mark
its `run` method `@inline(never)`, and visit it from `visitFidelityKernels`.
Add a correctness test with an independent answer, and add a pair to
`fidelityComparisons` when it represents a design decision. Every adapter picks
it up without further changes.
