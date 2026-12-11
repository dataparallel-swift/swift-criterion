#!/usr/bin/env bash

set -euo pipefail
readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Linux ]]; then
  exec "${ROOT_DIR}/scripts/run-linux.sh" scripts/run-report.sh "$@"
fi
cd "${ROOT_DIR}"
readonly TOOL="${ROOT_DIR}/.build/tools/vl-convert-1.9.0-$(uname -s)-$(uname -m)/bin/vl-convert"
# Prefer the locally installed renderer during PATH lookup.
if [[ -x "${TOOL}" ]]; then export PATH="${TOOL%/*}:${PATH}"; fi
exec swift run --configuration release \
  --scratch-path "${SWIFT_SCRATCH_PATH:-${ROOT_DIR}/.build/linux/release}" \
  criterion report "$@"
