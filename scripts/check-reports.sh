#!/usr/bin/env bash

set -euo pipefail
readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Linux ]]; then
  exec "${ROOT_DIR}/scripts/run-linux.sh" scripts/check-reports.sh "$@"
fi
cd "${ROOT_DIR}"
readonly SCRATCH="${SWIFT_SCRATCH_PATH:-${ROOT_DIR}/.build/linux/release}"
readonly RENDERER="${VL_CONVERT:-${ROOT_DIR}/.build/tools/vl-convert-1.9.0-$(uname -s)-$(uname -m)/bin/vl-convert}"
if [[ ! -x "${RENDERER}" ]]; then
  echo 'error: install the Linux renderer with scripts/install-vl-convert.sh first' >&2
  exit 1
fi
for product in criterion-report criterion-compare criterion-plot; do
  swift build --configuration release --scratch-path "${SCRATCH}" --product "${product}"
done
bin_path="$(swift build --configuration release --scratch-path "${SCRATCH}" --show-bin-path)"
for product in criterion-report criterion-compare criterion-plot; do
  symbols="$(nm "${bin_path}/${product}")"
  if [[ "${symbols}" == *criterion_memory_install* ]]; then
    echo "error: ${product} links memory instrumentation" >&2
    exit 1
  fi
done
exec swift scripts/check-reports.swift \
  "${bin_path}/criterion-report" "${RENDERER}" "${bin_path}/criterion-compare" "${bin_path}/criterion-plot"
