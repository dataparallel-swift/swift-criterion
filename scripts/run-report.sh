#!/usr/bin/env bash

set -euo pipefail
readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Linux ]]; then
  exec "${ROOT_DIR}/scripts/run-linux.sh" scripts/run-report.sh "$@"
fi
cd "${ROOT_DIR}"
readonly TOOL="${ROOT_DIR}/.build/tools/vl-convert-1.9.0-$(uname -s)-$(uname -m)/bin/vl-convert"
# Use the pinned local converter unless the caller explicitly chooses another.
renderer_args=()
explicit=false
for arg in "$@"; do
  if [[ "${arg}" == --renderer ]]; then explicit=true; fi
done
if [[ "$#" -ge 2 && "${explicit}" == false && -x "${TOOL}" ]]; then renderer_args=(--renderer "${TOOL}"); fi
exec swift run --configuration release \
  --scratch-path "${SWIFT_SCRATCH_PATH:-${ROOT_DIR}/.build/linux/release}" \
  criterion report "$@" "${renderer_args[@]}"
