#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly EXAMPLE_DIR="${ROOT_DIR}/Examples/Fidelity"

usage() {
  cat <<'EOF'
Usage: scripts/run-fidelity.sh [options] [-- collect options]

Builds and runs the fidelity experiment in Examples/Fidelity, then analyzes it.
On macOS each toolchain runs in its own Podman image built from
Examples/Fidelity/Containerfile; on Linux only the installed toolchain runs.

  --swift "VERSIONS"   Noble Swift versions to run (default: "6.3.3 6.2.4").
  --output DIR         Results directory (default: .build/fidelity/results/<UTC time>).
  --skip-build         Reuse existing builds under .build/fidelity/<version>.
  --help               Show this help.

Options after -- go to Examples/Fidelity/collect.sh, for example
`-- --repetitions 3 --kernels "tree/objects-14 tree/arena-14"`.
EOF
}

versions="6.3.3 6.2.4"
output=
build=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --swift) versions="$2"; shift 2 ;;
    --output) output="$2"; shift 2 ;;
    --skip-build) build=0; shift ;;
    --help) usage; exit 0 ;;
    --) shift; break ;;
    *) echo "error: unknown option '$1'" >&2; usage >&2; exit 2 ;;
  esac
done
output="${output:-.build/fidelity/results/$(date -u +%Y%m%dT%H%M%SZ)}"

cd "${ROOT_DIR}"
host="$(uname -s)"
if [[ "${host}" == Linux ]]; then
  versions="$(swift --version 2>&1 | sed -n '1s/.*Swift version \([0-9][0-9.]*\).*/\1/p')"
  if [[ -z "${versions}" ]]; then
    echo "error: cannot determine the installed Swift version" >&2
    exit 1
  fi
fi
mkdir -p "${output}"
seed=1
for version in ${versions}; do
  runner=()
  if [[ "${host}" == Darwin ]]; then
    image="localhost/swift-fidelity:${version}"
    podman build --quiet --build-arg "SWIFT_VERSION=${version}" --tag "${image}" \
      --file "${EXAMPLE_DIR}/Containerfile" "${EXAMPLE_DIR}" > /dev/null
    runner=(scripts/run-linux.sh --image "${image}" --)
  fi
  if [[ ${build} -eq 1 ]]; then
    ${runner[@]+"${runner[@]}"} Examples/Fidelity/build.sh
  fi
  # Each toolchain gets its own shuffle; collect options may override the seed.
  ${runner[@]+"${runner[@]}"} Examples/Fidelity/collect.sh "${output}/${version}" --seed "${seed}" "$@"
  seed=$((seed + 1))
done

swift build \
  --configuration release \
  --package-path "${EXAMPLE_DIR}/Kernels" \
  --product fidelity-analyze
"${EXAMPLE_DIR}/Kernels/.build/release/fidelity-analyze" "${output}"
