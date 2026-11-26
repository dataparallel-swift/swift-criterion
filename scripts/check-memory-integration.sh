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
if [[ "$(uname -s)" == Linux ]]; then
  swift build --package-path Tests/Fixtures/MemoryConsumer -c release --scratch-path "${SCRATCH}" \
    --product CriterionMemoryInterposer
fi
readonly BIN_DIR="$(swift build --package-path Tests/Fixtures/MemoryConsumer -c release --scratch-path "${SCRATCH}" --show-bin-path)"
readonly MEMORY_SYMBOLS="$(nm "${BIN_DIR}/MemoryConsumer")"
if [[ "${MEMORY_SYMBOLS}" != *criterion_memory_install* ]]; then
  echo 'error: current-process memory consumer does not link the allocator backend' >&2
  exit 1
fi
if [[ "$(uname -s)" == Linux ]]; then
  readonly UNIFIED_SYMBOLS="$(nm "${BIN_DIR}/Benchmarks")"
  if [[ "${UNIFIED_SYMBOLS}" == *criterion_memory_install* ]]; then
    echo 'error: unified executable links the Linux interposer' >&2
    exit 1
  fi
  "${CC:-clang}" -fPIC -shared -pthread -DCRITERION_ALLOCATOR_REVISION=0 \
    -I Sources/CCriterionAllocator/include Sources/CCriterionMemory/CCriterionMemory.c \
    -o "${BIN_DIR}/libStaleCriterionMemoryInterposer.so"
fi
"${BIN_DIR}/Benchmarks" timing --smoke --filter allocate
swift scripts/check-memory-integration.swift "${BIN_DIR}/MemoryConsumer"
echo 'Memory/timing allocator link isolation passed'
