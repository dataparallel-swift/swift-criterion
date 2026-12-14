# Development and validation

This guide is for contributors building and checking swift-criterion. Swift 6.2
or newer is required for the package. Release builds and tests on Linux are
authoritative; native macOS development supports macOS 14 or newer with a
suitable Swift toolchain. Criterion implements sync/native async measurement,
matched-round suite collection and standalone command-line execution.

## Compiler compatibility

The minimum supported compiler is Swift 6.2, in Swift 6 language mode. The
commands below reproduce the Linux tests in [hosted validation](#hosted-validation).
The default Linux image is pinned to 6.3.3. Use the compiler and SDK pairs in
[Native macOS](#native-macos) for native compatibility checks. Give each
compiler its own scratch directory for `swift test` and its own output
directory for the code-generation check.

```sh
scripts/run-linux.sh --swift 6.2.4 --scratch-path .build/linux/swift-6.2.4 -- scripts/test-linux.sh
scripts/run-linux.sh --swift 6.3.3 --scratch-path .build/linux/swift-6.3.3 -- scripts/test-linux.sh
scripts/run-linux.sh --swift 6.4.3 --scratch-path .build/linux/swift-6.4.3 -- scripts/test-linux.sh
scripts/run-linux.sh --swift 6.2.4 -- scripts/check-core-codegen.sh .build/core-codegen-6.2.4
scripts/run-linux.sh --swift 6.3.3 -- scripts/check-core-codegen.sh .build/core-codegen-6.3.3
```

On native Linux, select the corresponding installed compiler before running
each command. The runner's `--swift` option selects a container only on macOS.
To check the minimum supported compiler, select Swift 6.2.0 with a separate
scratch directory.

Code-generation checks matter alongside functional tests because benchmark
fidelity depends on specialization and optimizer barriers.

## Hosted validation

The [Validate workflow](../.github/workflows/validate.yml) runs on pushes and
pull requests to `main` and can also be started manually.

| Runner | Toolchain | Checks |
| --- | --- | --- |
| Ubuntu 24.04 x86-64 | Swift 6.2.4 on Noble | Release build and tests, compiler stamps |
| Ubuntu 24.04 x86-64 | Swift 6.3.3 on Noble | Release build and tests, compiler stamps, preflight, DocC, memory backend and integration, plots and reports with the pinned renderer |
| Ubuntu 24.04 x86-64 | Swift 6.4.3 on Noble | Release build and tests, compiler stamps, DocC |
| macOS 26 x86-64 | Xcode 26.6, Apple Swift 6.3.3 and macOS 26.5 SDK | Native release build and tests, DocC, memory backend and integration, compiler stamps |

Each compiler uses a fresh checkout and its own build directory. The workflow
uses the local validation scripts listed below. Its result checks use small
controlled fixtures. Use a dedicated machine for performance measurements.

## Linux build and test

```sh
scripts/build-linux.sh
scripts/test-linux.sh
```

The package test builds and runs a standalone consumer of the timing library products
in release mode, using a temporary independent scratch directory. This verifies
product resolution, imports, linking, smoke execution and calibrated
collection. It also exercises mixed async execution, caller isolation with
non-Sendable input and typed error payloads through the public products, then
round-trips a mixed result document. Result tests cover provenance/schema
validation, altered derived values, explicit matched-round eligibility and
atomic publication without overwrite. See the [result model](RESULTS.md) for
the evidence boundary. Other release tests check statistical fixtures,
deterministic scheduling, validation, fixture/output lifetimes and
failure/cancellation. They use known data and counts instead of speed
thresholds. The intermediate comparison example is built independently and its
answer tests check sync/async reductions against an arithmetic formula. Process
tests cover command selection, smoke/full execution, JSON publication and
nonzero fail-fast exit. The consumer tests invoke `swift` on PATH and needs a
writable system temporary directory.

On Linux these invoke the installed Swift toolchain directly. On macOS they
require a running Podman machine and use `docker.io/library/swift:6.3.3-noble`.
Only this repository is mounted into the container, at `/workspace`; no sibling
checkout is required. These are development containers, not a benchmark-machine
configuration or a claim of reproducible performance.

The general runner accepts options before its command:

```sh
scripts/run-linux.sh -- swift --version
scripts/run-linux.sh --configuration debug -- scripts/test-linux.sh
scripts/run-linux.sh --swift 6.3.3 --log .build/logs/build.log -- scripts/build-linux.sh
scripts/run-linux.sh --scratch-path .build/experiment -- scripts/test-linux.sh
```

`--image IMAGE` selects a complete container image name instead of `--swift`.
Neither option changes an installed toolchain on native Linux. `--log` tees
stdout and stderr to a host path and preserves command failure. Arguments after
the command are passed through unchanged.

Environment overrides are `SWIFT_IMAGE`, `CONTAINER_HOSTNAME`,
`SWIFT_BUILD_CONFIGURATION` and `SWIFT_SCRATCH_PATH`. Configuration defaults to
`release`, and the build/test scratch directory defaults to
`.build/linux/<configuration>`. Relative scratch paths resolve from the
repository root; absolute paths must be valid inside the container when using
Podman. `ASAN_OPTIONS` and `TSAN_OPTIONS` are forwarded when set.

## Native macOS

With Swift 6.2 or newer selected:

```sh
swift build --configuration release --scratch-path .build/macos/release
swift test --configuration release --scratch-path .build/macos/release
```

Swiftly selects the Swift toolchain. SwiftPM usually finds the SDK with
`xcrun --sdk macosx --show-sdk-path`, using the active Xcode or Command Line
Tools installation. If that SDK is newer than the compiler can read, select
an installed compatible SDK with `SDKROOT`, or set `DEVELOPER_DIR` to the
developer directory of an older Xcode installation. Use Swift 6.2.4 with the
macOS 26.0 SDK and Swift 6.3.3 with the macOS 26.5 SDK for the older native
checks. An `unknown argument: '-target-arch-variant'` error with either compiler
and SDK 27.2 indicates this mismatch.

For example, point `SDKROOT` at the installed 26.0 SDK when testing Swift
6.2.4. The environment also applies to the fixtures' subprocess builds.

```sh
sdk=/path/to/MacOSX26.0.sdk
SDKROOT="$sdk" swiftly run +6.2.4 swift test --configuration release \
  --scratch-path .build/macos/swift-6.2.4-sdk26.0
SDKROOT="$sdk" swiftly run +6.2.4 scripts/check-memory-integration.sh --native
```

Give each native compiler and SDK pair its own `--scratch-path` for
`swift build` and `swift test`. The `build-linux.sh` and `test-linux.sh` entry
points always select Linux, even on a macOS host.

## Optimizer probes

```sh
scripts/probe-optimizer.sh
scripts/check-core-codegen.sh
```

This builds separate support/client modules on Linux, runs lifecycle and async
checks, and inspects optimized SIL, LLVM IR and assembly. Artifacts and raw
diagnostic durations go to `.build/optimizer/`; an optional argument chooses
another artifact directory. The fixtures are outside the production targets.
See the [experiment report](OPTIMIZER.md) for settings, findings, architecture
limits and the separate intentionally failing compiler reproducer. Rerun these
checks when changing operation boundaries or toolchains; they are not part of
the ordinary package test command.

The core check builds the actual package, then compiles a client of the public
API across that module boundary. It verifies deferred registration, concrete
and closure paths, throwing work, array/class output ownership, grouped
construction and clock placement. Artifacts go to `.build/core-codegen/` by
default. It emits native async client artifacts as well, tracing
descriptors/witnesses and checking suspension, typed errors, output ownership
and absence of harness-created tasks. Same-module probes inspect the actual
sync/async typed repetition helpers.

## API documentation

```sh
scripts/build-docs.sh
```

This builds the public library modules in release mode, extracts their
symbol graphs from the compiled modules, checks the async closure
declarations, and converts the DocC catalogs with warnings treated as
errors. Archives include the LMDB navigator index used by Xcode and static
HTML for browser viewing. Open a `.doccarchive` in Xcode's documentation
viewer, or serve it locally:

```sh
scripts/build-docs.sh --serve
scripts/build-docs.sh --serve --module CriterionCLI
```

The script prints a localhost URL and runs until Ctrl-C. Python 3 is required
for serving. `DOCC_PORT=8080 scripts/build-docs.sh --serve` chooses a fixed
port; by default an available port is selected automatically. This serves the
built archive, without live rebuilding. Rerun the command after documentation
changes.

On macOS, builds use Linux by default and the preview server runs on the host,
without container port forwarding. `scripts/build-docs.sh --native` selects the
host toolchain instead, which must satisfy the package's Swift 6.2 floor.
Default artifacts are separate per build OS under `.build/docs/`, and an
optional path selects another directory. Container builds require that
directory to be within the repository. Use Swift 6.3 or newer on Linux
because the Swift 6.2 DocC converter fails with file-not-found errors.
The toolchain must include `docc` and `swift symbolgraph-extract`.

The `CriterionTool` archive documents the `criterion` subcommands. Preview it
with `scripts/build-docs.sh --serve --module CriterionTool`. The library and
benchmark command API references are in the `Criterion` and `CriterionCLI`
archives.

## Formatting and preflight

The formatter and linter versions are pinned in `.swiftformat-version` and
`.swiftlint-version`. Install them locally if matching executables are not
already on PATH:

```sh
scripts/install-swiftformat.sh
scripts/install-swiftlint.sh
```

The SwiftFormat installer builds the pinned tag with the selected host Swift
toolchain. SwiftLint downloads a platform binary and verifies its SHA-256
against `scripts/swiftlint-checksums.txt`; these digests are from the GitHub
release metadata for the pinned version. Update the version and checksums
together. Both installers use `.build/tools/` and need network access.

```sh
scripts/format.sh
scripts/preflight.sh
```

Preflight does not modify files. It checks SwiftFormat, the focused SwiftLint
rules, Bash syntax, and Git diff whitespace. It includes untracked, nonignored
files in the whitespace check. It requires Bash, Git, ripgrep, and the pinned
formatter/linter; it does not run Swift builds or tests. Before source targets
exist, formatting and linting check whichever package paths are present.

SwiftFormat wraps argument, parameter and collection lists before their first
item and rejects semicolon-joined statements. It only splits a list into one
item per line when the first item shares the opening line, so three layout
conventions are left to review: keep one item per line in vertical lists, wrap
lines longer than about 120 columns by hand, and separate the phases of longer
bodies (validation, setup, work, cleanup, result) with a blank line. Short
guard, `if` and `case` bodies may stay on one line.

To exercise the runner and build/test wrappers independently of library source:

```sh
scripts/test-tooling.sh
```

This checks argument errors, configuration forwarding, logging and failure exit
status, then builds and tests an isolated Swift package on Linux in release
mode. The fixture is created below `.build/` and removed on exit. Run this on
the host; on macOS it exercises the Podman path, while on Linux it runs
directly.

## Run the standalone example

```sh
scripts/run-example.sh --list
scripts/run-example.sh --smoke
scripts/run-example.sh --samples 10 --target-ms 10 --resamples 200 --output .build/example-results.json
```

The script builds release code in the authoritative Linux environment. Run the
built binary directly on your benchmark machine for curated measurements; the
container wrapper is development tooling. The introductory Standalone example
is a single closure-based executable. `--advanced` selects the Comparisons
package, sharing a definition module between a thin main and correctness tests.
SwiftFormat and SwiftLint include `Examples/`. `scripts/build-docs.sh`
validates the public catalogs with warnings as errors.

## Result format fixtures

After an intentional result-schema change, run
`scripts/regenerate-result-fixtures.sh`, review the JSON diff, then run
`scripts/test-linux.sh`. See [Result
documents](RESULTS.md#maintaining-the-format) for the fixture coverage and
encoding conventions.

## Check the memory backend

Run the isolated allocator fixtures in the authoritative Linux environment:

```sh
scripts/check-memory-backend.sh --linux
```

On macOS, also run the native backend:

```sh
scripts/check-memory-backend.sh
```

The script compiles optimized C with Clang, warnings as errors and builtins
disabled so the compiler cannot remove or combine the allocator probes. Each
fixture runs in a fresh executable process under `.build/memory-backend/`.
It does not link allocator hooks into Swift tests or timing executables. The
native command requires a working C toolchain; `CC` can select an alternative
compiler. Do not run these probes with sanitizers or another allocator profiler.

See [the memory explanation](MEMORY.md) for coverage and interpretation. These
are backend checks, not an executable benchmark interface.

## Check Swift memory integration

Run `scripts/check-memory-integration.sh` for the authoritative Linux release
consumer and subprocess checks. On macOS `--native` uses the selected host Swift
6.2+ toolchain. These checks run separately from ordinary timing tests so allocator
interposition cannot alter their behavior. The driver uses Swift/Foundation and
requires no Python installation. Keep the C backend checks as an independent gate.

The introductory example builds one `Benchmarks` executable.
`scripts/run-example.sh` builds the Linux interposer for memory collection.
Pass `--only-memory` or `--only-timing` for one kind of evidence. Pass
`--advanced` first to select the comparison example. Use
`scripts/build-docs.sh --serve --module CriterionCLI` for the unified guide.

## Check compiler stamps

Run `scripts/check-compiler-stamp.sh` to validate the opt-in SwiftPM plugin
through two independently built consumer executables. It checks the saved
parent and worker stamps against the selected compiler's target info and
runs timing and allocation gates on the collected bundles. Pass `--native`
on macOS to validate the selected Xcode toolchain.

## Check hardware counter coverage

On an ARM Linux host with permitted process-local performance events, choose
one PMU's logical CPUs. Pin the integration check to that mask and request the
hardware canaries:

```sh
taskset -c "$PMU_CPUS" env CRITERION_TEST_HARDWARE=1 scripts/check-memory-integration.sh
```

The check compares retired instructions for the same fixed loop work in a
serial worker, dispatch workers, and a suspending Swift task group. It covers
cold and warmed executions and checks that a subprocess's instructions are
excluded. The cache and branch checks compare compact and scattered dependent
loads and predictable and pseudorandom branch outcomes. The checks require
fully scheduled groups. Run again with a one-CPU mask to stress preemption.
