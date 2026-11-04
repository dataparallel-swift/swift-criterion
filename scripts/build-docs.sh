#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
native=false
if [[ "${1:-}" == --native ]]; then native=true; shift; fi
if [[ "$(uname -s)" == Darwin && "${native}" == false ]]; then
  exec scripts/run-linux.sh bash scripts/build-docs.sh "$@"
fi
if [[ $# -gt 1 || "${1:-}" == -* ]]; then
  echo 'Usage: scripts/build-docs.sh [--native] [artifact-directory]' >&2
  exit 2
fi
readonly OUTPUT="${1:-.build/docs/$(uname -s)}"
swift build --target CriterionCLI --configuration release --scratch-path "${OUTPUT}/package"
bin_path="$(swift build --configuration release --scratch-path "${OUTPUT}/package" --show-bin-path)"
target="$(swift -print-target-info | awk -F '\"' '/\"triple\"/ {print $4; exit}')"
for module in Criterion CriterionCLI; do
  mkdir -p "${OUTPUT}/symbols/${module}"
  extract_args=(-module-name "${module}" -target "${target}"
    -I "${bin_path}/Modules" -I "${bin_path}/CCriterionSupport.build"
    -minimum-access-level public -output-dir "${OUTPUT}/symbols/${module}")
  if [[ "$(uname -s)" == Darwin ]]; then
    extract_args+=(-sdk "$(xcrun --show-sdk-path)")
  fi
  swift symbolgraph-extract "${extract_args[@]}"
  docc convert "Sources/${module}/${module}.docc" \
    --additional-symbol-graph-dir "${OUTPUT}/symbols/${module}" \
    --fallback-bundle-identifier "swift-criterion.${module}" \
    --output-path "${OUTPUT}/${module}.doccarchive" --warnings-as-errors
  echo "DocC archive: ${OUTPUT}/${module}.doccarchive"
done
