#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Linux ]]; then
  exec "${ROOT_DIR}/scripts/run-linux.sh" scripts/run-example.sh "$@"
fi

example=Standalone
if [[ "${1:-}" == --advanced ]]; then
  example=Comparisons
  shift
fi

build_interposer=true
for argument in "$@"; do
  case "${argument}" in
    --only-timing|--list|--smoke|--help|-h|--generate-completion-script*)
      build_interposer=false ;;
  esac
done

build_options=(--package-path "${ROOT_DIR}/Examples/${example}" \
  --configuration release --scratch-path "${ROOT_DIR}/.build/example-${example}")
if [[ "${build_interposer}" == true ]]; then
  swift build "${build_options[@]}" --product CriterionMemoryInterposer
fi
exec swift run "${build_options[@]}" Benchmarks "$@"
