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
if [[ "$(uname -s)" == Linux ]]; then
  readonly UNIFIED_SYMBOLS="$(nm --defined-only "${BIN_DIR}/Benchmarks")"
  readonly DEPENDENCIES="$(readelf -d "${BIN_DIR}/Benchmarks")"
  if [[ "${UNIFIED_SYMBOLS}" == *criterion_memory_install* || "${DEPENDENCIES}" == *libCriterionMemoryInterposer* ]] ||
    grep -Eq ' (malloc|free|calloc|realloc|posix_memalign|aligned_alloc|memalign)$' <<< "${UNIFIED_SYMBOLS}"; then
    echo 'error: benchmark executable links allocator overrides' >&2
    exit 1
  fi
  "${CC:-clang}" -fPIC -shared -pthread -DCRITERION_ALLOCATOR_REVISION=0 \
    -I Sources/CCriterionSupport/include Sources/CCriterionMemory/CCriterionMemory.c \
    -o "${BIN_DIR}/libStaleCriterionMemoryInterposer.so"
fi
"${BIN_DIR}/Benchmarks" --smoke --filter allocate
swift scripts/check-memory-integration.swift "${BIN_DIR}/Benchmarks"
echo 'Memory/timing allocator link isolation passed'
