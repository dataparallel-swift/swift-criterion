#!/usr/bin/env bash
# Builds every fidelity adapter with the current toolchain, on Linux.
#
# Usage: Examples/Fidelity/build.sh
#
set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly EXAMPLE_DIR="${ROOT_DIR}/Examples/Fidelity"
readonly SWIFT_VERSION="$(swift --version 2>&1 | sed -n '1s/.*Swift version \([0-9][0-9.]*\).*/\1/p')"
readonly SCRATCH="${ROOT_DIR}/.build/fidelity/${SWIFT_VERSION}"

if [[ "$(uname -s)" != Linux ]]; then
  echo "error: build.sh runs inside the Linux benchmark container" >&2
  exit 1
fi

swift build \
  --configuration release \
  --package-path "${EXAMPLE_DIR}/Kernels" \
  --scratch-path "${SCRATCH}/kernels"
swift build \
  --configuration release \
  --package-path "${EXAMPLE_DIR}/Criterion" \
  --scratch-path "${SCRATCH}/criterion"
swift build \
  --configuration release \
  --package-path "${EXAMPLE_DIR}/Criterion" \
  --scratch-path "${SCRATCH}/criterion" \
  --product CriterionMemoryInterposer
