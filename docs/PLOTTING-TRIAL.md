# External plotting renderer trial

This experimental report is for contributors choosing the reporting backend.
It records a renderer feasibility trial, not an implemented public plotting API.

## Conclusion

`vl-convert` is a viable initial SVG renderer. Criterion can prepare diagnostic
data and Vega-Lite specifications without implementing SVG geometry, axes or
text layout. Those same specifications can later support browser reports.
Plot generation should precede HTML report composition; multi-run aggregation
and automatic timing/memory association remain outside the initial plot scope.

## Environment and inputs

The trial used upstream `vl-convert` 1.9.0 release binaries on macOS ARM64 and
Linux ARM64 in `docker.io/library/swift:6.3.3-noble`, with Vega-Lite explicitly
selected as 6.1. The executable defaults to 5.21 despite the release README
mentioning newer versions; executable help is authoritative for this binary.
No Node, Python package or Rust compiler was needed to run the renderer.
A disposable Python generator prepared trial inputs; it is not a proposed
package dependency or production evidence decoder.

Downloads came from the [upstream release](https://github.com/vega/vl-convert/releases/tag/v1.9.0).
SHA-256 values were checked against release metadata:

| Archive | SHA-256 |
| --- | --- |
| `vl-convert_osx-arm64.zip` | `794a4182f3717a4730eb0dc8c08f290880a6a56c010f7335e32ceda7a1a3178e` |
| `vl-convert_linux-aarch64.zip` | `99a5f96436efbb46fa469b88c28c9c9d864c02c283f18c38fd2b730eeb0ea320` |

A synthetic 40-batch dataset exercised batch-time scatter with an OLS line,
residuals versus operation count, batch averages in sample order, ECDF and KDE.
A sixth panel exercised zero and constant values. Batch counts vary from 100 to
500 operations; the synthetic fitted slope is 20.012 ns/op and intercept
556.225 ns. This is fabricated diagnostic evidence, not a performance result.
Gaussian KDE points were prepared before rendering with bandwidth approximately
0.719887 ns/op. This trial does not select the production bandwidth rule.

Separate ECDF specifications used samples from the checked-in `available.json`,
`zero.json` and `partial-bootstrap.json` fixtures. Integer timing strings were
decoded before deriving batch averages. This does not validate a future Swift
plot-preparation implementation or establish KDE handling for degenerate inputs.

## Checks and observations

- Native macOS SVG and PNG exports succeeded. Linux SVG and PNG exports also
  succeeded; Linux rendering ran with Podman `--network none` and inline data.
- Linux rendered all three persisted-fixture ECDFs, including repeated and
  zero-valued observations. SVG compilation emitted no warnings.
- The diagnostic PNGs from both platforms were visually inspected for axes,
  labels, units and visible marks. An initial dense ECDF axis motivated an
  explicit tick-count setting.
- SVG outputs parse as XML, include unit labels and contain no NaN/Infinity
  values. Pixel-identical output across systems is not established.
- The same diagnostic specification exports with `vl2html --bundle`; the
  approximately 935 KB file has no external script tags and retains tooltip
  encodings. The user subsequently confirmed successful loading and tooltips in Safari,
  Chrome and Zen. They reported that small hover targets were difficult to use;
  production specifications add transparent point and line targets. The offline
  SVG checks do not establish offline browser behaviour.

The principal issue was font availability. An initial macOS PNG requesting
uninstalled DejaVu Sans contained marks but no text. Supplying Arial through
`--font-dir` restored labels on both platforms. The font was copied locally
from macOS for this trial only and is not distributed. Native and Linux font
weight selection still differed. Production validation should supply a fixed,
redistributable font family with the required weights. SVG viewers also need
access to the selected fonts unless a separate embedding strategy is adopted.

The renderer reads user configuration by default. The trial supplied an empty
configuration file explicitly, avoiding settings from `~/.config/vl-convert`.
All trial data were inline; no external datasets or web fonts were needed.

## Repeating conversions

After downloading the matching archive and marking `bin/vl-convert` executable,
use an explicit renderer version, compiler version, configuration and font set:

```sh
vl-convert vl2svg --input plot.vl.json --output plot.svg \
  --vl-version 6.1 --config empty-config.json --font-dir fonts --show-warnings
vl-convert vl2html --input plot.vl.json --output plot.html \
  --vl-version 6.1 --config empty-config.json --bundle
```

`empty-config.json` contains `{}`. Specifications contain both chart definitions
and inline plot data. Users can edit them and rerender independently of benchmark
execution. The [upstream documentation](https://github.com/vega/vl-convert/tree/v1.9.0)
explains installation and font handling.

Trial downloads, input specifications and rendered artifacts are disposable
local files under `.build/vl-convert-trial/`; they are not package products.
The feasibility result supports implementing single-run diagnostic exports next.
The resulting implementation is described in [plotting setup](PLOTTING.md) and
the public plotting guide; the measurements above remain the trial evidence.
