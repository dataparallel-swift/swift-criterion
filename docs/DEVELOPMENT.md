# Development and validation

This guide is for contributors building and checking swift-criterion. Swift
6.3 or newer is required for the package. Release builds and tests on Linux are
authoritative; native macOS development supports macOS 14 or newer with a
suitable Swift toolchain. The Criterion and CriterionCLI modules are buildable;
measurement and executable entry-point APIs are not implemented yet.

## Linux build and test

```sh
scripts/build-linux.sh
scripts/test-linux.sh
```

The package test builds and runs a standalone consumer of both library products
in release mode, using a temporary independent scratch directory. This verifies
product resolution, module imports and executable linking; it is not a timing
or statistical-correctness test. The test invokes the selected `swift` on PATH
and needs a writable system temporary directory.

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

With Swift 6.3 or newer selected:

```sh
swift build --configuration release --scratch-path .build/macos/release
swift test --configuration release --scratch-path .build/macos/release
```

Use a separate scratch directory from Linux. The `build-linux.sh` and
`test-linux.sh` entry points always select Linux, even on a macOS host.

## Optimizer probes

```sh
scripts/probe-optimizer.sh
```

This builds separate support/client modules on Linux, runs lifecycle and async
checks, and inspects optimized SIL, LLVM IR and assembly. Artifacts and raw
diagnostic durations go to `.build/optimizer/`; an optional argument chooses
another artifact directory. The fixtures are outside the production targets.
See the [experiment report](OPTIMIZER.md) for settings, findings, architecture
limits and the separate intentionally failing compiler reproducer. Rerun these
checks when changing operation boundaries or toolchains; they are not part of
the ordinary package test command.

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

To exercise the runner and build/test wrappers independently of library source:

```sh
scripts/test-tooling.sh
```

This checks argument errors, configuration forwarding, logging and failure exit
status, then builds and tests an isolated Swift package on Linux in release mode.
The fixture is created below `.build/` and removed on exit. Run this on the host;
on macOS it exercises the Podman path, while on Linux it runs directly.
