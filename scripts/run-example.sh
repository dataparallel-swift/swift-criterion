#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$(uname -s)" != Linux ]]; then
  exec "${ROOT_DIR}/scripts/run-linux.sh" scripts/run-example.sh "$@"
fi

exec swift run --package-path "${ROOT_DIR}/Examples/Standalone" \
  --configuration release --scratch-path "${ROOT_DIR}/.build/example" TimingBenchmarks "$@"
