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
swift build --configuration release --scratch-path "${SCRATCH}" --product criterion
bin_path="$(swift build --configuration release --scratch-path "${SCRATCH}" --show-bin-path)"
readonly TOOL="${bin_path}/criterion"
readonly SYMBOLS="$(nm "${TOOL}")"
if [[ "${SYMBOLS}" == *criterion_memory_install* ]]; then
  echo 'error: criterion links memory instrumentation' >&2
  exit 1
fi
exec swift scripts/check-reports.swift "${TOOL}" "${RENDERER}"
