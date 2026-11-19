# Set up and validate plotting

This contributor how-to covers the external renderer and repository scripts.
For chart usage and interpretation, see the
[public plotting guide](../Sources/CriterionReporting/CriterionReporting.docc/PlottingResults.md).

## Install the pinned renderer

```sh
scripts/install-vl-convert.sh
```

The helper downloads `vl-convert` 1.9.0 for macOS/Linux ARM64 or x86_64,
checks the release SHA-256, and retains upstream license notices beside the
executable under `.build/tools/`. It requires curl, unzip and a SHA-256 utility;
no Rust, Node or Python installation is required. An already downloaded matching
archive can be supplied with `VL_CONVERT_ARCHIVE=/path/to/release.zip`.

The package adapter checks the renderer version and explicitly selects bundled
Vega-Lite 6.1. The schema URL alone does not select the compiler version.
It also supplies an empty renderer configuration instead of reading the user's
global config. The charts use Liberation Sans, bundled in the renderer under the
SIL Open Font License. SVG/browser font selection can still differ across viewers;
users can edit the specification to select their preferred fonts and style.

On macOS, the repository's Swift scripts execute in the Linux container. Install
the Linux renderer there too; one way to avoid a network client in the container
is to download its archive on the host first:

```sh
curl -fL https://github.com/vega/vl-convert/releases/download/v1.9.0/vl-convert_linux-aarch64.zip \
  -o .build/vl-convert-linux.zip
scripts/run-linux.sh env VL_CONVERT_ARCHIVE=.build/vl-convert-linux.zip \
  scripts/install-vl-convert.sh
```

Use the `linux-64` archive instead on an x86_64 container. Native macOS rendering
can use the host binary with specifications exported by the container; a native
Swift build requires Swift 6.3 or newer.

## Export and validate

```sh
scripts/run-plot.sh timing.json plots
scripts/run-plot.sh timing.json . --kind ecdf
scripts/run-plot.sh timing.json editable-plots --format spec
scripts/check-plots.sh
```

The wrapper builds the release plotting executable and selects the locally
installed renderer, unless `--renderer` is supplied. No renderer is needed for
specification-only exports. The integration check requires the installed Linux
renderer and exercises actual rendering, selection, invalid input, output
preservation and renderer failure. Release unit tests cover numerical plot data.
Rendering uses inline data and works without network access after installation.

## Internal boundary

`CriterionReporting` depends only on `Criterion`. It prepares six plot kinds and
wraps external conversion; `CriterionPlot` handles arguments, file selection,
publication and manifest progress. Each invocation uses a fresh export UUID to
namespace every output in an existing or new directory. Planned filenames are
checked with lstat, including dangling symlinks; a write probe checks the actual
directory, and exclusive final writes protect against subsequent conflicts.
The manifest is replaced atomically only after this invocation first creates it
exclusively. Neither target depends on the memory backend.
The measurement products acquire no plotting runtime dependency. HTML report
composition, cross-run analysis and timing/memory association are separate work.

Gaussian KDE uses `h = 0.9 * min(positive sample SD, positive IQR / 1.349) * n^-0.2`.
Zero scales are excluded; a constant distribution is explicitly unavailable.
A 256-point grid covers the observed range plus three bandwidths on either side.
The ECDF retains ties, starts at zero and reaches one. It also supports constant
and zero distributions. Raw-sample residuals use centered integer differences
before conversion, preserving small differences near large UInt64 total times.
Plotting never pools batches across occurrences or recomputes comparison ratios.

The [renderer feasibility report](PLOTTING-TRIAL.md) records the initial experiment.
