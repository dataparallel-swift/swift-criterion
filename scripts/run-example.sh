#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Linux ]]; then
  exec "${ROOT_DIR}/scripts/run-linux.sh" scripts/run-example.sh "$@"
fi

example=Standalone
product=TimingBenchmarks
while [[ $# -gt 0 ]]; do
  case "$1" in
    --advanced) example=Comparisons; shift ;;
    --memory) product=MemoryBenchmarks; shift ;;
    *) break ;;
  esac
done

build_options=(--package-path "${ROOT_DIR}/Examples/${example}" \
  --configuration release --scratch-path "${ROOT_DIR}/.build/example-${example}")
if [[ "${product}" == MemoryBenchmarks ]]; then
  swift build "${build_options[@]}" --product TimingBenchmarks
fi
exec swift run "${build_options[@]}" "${product}" "$@"
