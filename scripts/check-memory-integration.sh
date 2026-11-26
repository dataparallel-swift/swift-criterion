#!/usr/bin/env bash
set -euo pipefail
readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
if [[ "${1:-}" == --native ]]; then
  shift
elif [[ "$(uname -s)" != Linux ]]; then
  exec scripts/run-linux.sh scripts/check-memory-integration.sh "$@"
fi
if [[ $# -ne 0 ]]; then echo 'Usage: scripts/check-memory-integration.sh [--native]' >&2; exit 2; fi
readonly SCRATCH=".build/memory-consumer/$(uname -s)"
swift build --package-path Tests/Fixtures/MemoryConsumer -c release --scratch-path "${SCRATCH}"
readonly BIN_DIR="$(swift build --package-path Tests/Fixtures/MemoryConsumer -c release --scratch-path "${SCRATCH}" --show-bin-path)"
readonly MEMORY_SYMBOLS="$(nm "${BIN_DIR}/MemoryConsumer")"
readonly TIMING_SYMBOLS="$(nm "${BIN_DIR}/TimingBenchmarks")"
if [[ "${MEMORY_SYMBOLS}" != *criterion_memory_install* || "${TIMING_SYMBOLS}" == *criterion_memory_install* ]]; then
  echo 'error: memory/timing allocator link isolation failed' >&2
  exit 1
fi
"${BIN_DIR}/TimingBenchmarks" --smoke --filter allocate
swift scripts/check-memory-integration.swift "${BIN_DIR}/MemoryConsumer"
echo 'Memory/timing allocator link isolation passed'
