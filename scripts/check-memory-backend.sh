#!/usr/bin/env bash
set -euo pipefail
readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" == "--linux" ]]; then
  shift
  exec "${ROOT_DIR}/scripts/run-linux.sh" scripts/check-memory-backend.sh "$@"
fi
if [[ $# -ne 0 ]]; then
  echo "usage: scripts/check-memory-backend.sh [--linux]" >&2
  exit 2
fi
cd "${ROOT_DIR}"
readonly PLATFORM="$(uname -s)"
readonly BUILD_DIR="${ROOT_DIR}/.build/memory-backend/${PLATFORM}"
mkdir -p "${BUILD_DIR}"
"${CC:-clang}" --version > "${BUILD_DIR}/environment.txt"
uname -a >> "${BUILD_DIR}/environment.txt"
flags=(-D_POSIX_C_SOURCE=200809L -std=c11 -O2 -fno-builtin -Wall -Wextra -Werror -pthread)
if [[ "${PLATFORM}" == Darwin ]]; then flags+=(-D_DARWIN_C_SOURCE); fi
flags+=(-I Sources/CCriterionSupport/include)
rss_flags=()
if [[ "${PLATFORM}" == Linux ]]; then rss_flags+=(-Wl,--wrap=open); fi
"${CC:-clang}" "${flags[@]}" ${rss_flags[@]+"${rss_flags[@]}"} \
  Sources/CCriterionSupport/ProcessResidentMemory.c Tests/Fixtures/Memory/ResidentWindow.c \
  -o "${BUILD_DIR}/resident-window-probe"
"${BUILD_DIR}/resident-window-probe"
sources=(Sources/CCriterionMemory/CCriterionMemory.c Sources/CCriterionSupport/ProcessResidentMemory.c Tests/Fixtures/Memory/Probe.c)
"${CC:-clang}" "${flags[@]}" -I Sources/CCriterionMemory/include "${sources[@]}" -o "${BUILD_DIR}/probe"
"${CC:-clang}" "${flags[@]}" -I Sources/CCriterionMemory/include \
  Tests/Fixtures/Memory/Arithmetic.c -o "${BUILD_DIR}/arithmetic-probe"
"${BUILD_DIR}/arithmetic-probe"
for fixture in noop malloc free-errno calloc aligned realloc in-place realloc-null realloc-zero \
  failures baseline retained rss zero protocol churn threads fork fork-accounting; do
  "${BUILD_DIR}/probe" "${fixture}"
done
if [[ "${PLATFORM}" == Linux ]]; then
  "${CC:-clang}" "${flags[@]}" -DCRITERION_MEMORY_INITIAL_SLOTS=8 \
    -I Sources/CCriterionMemory/include "${sources[@]}" -o "${BUILD_DIR}/growth-probe"
  "${BUILD_DIR}/growth-probe" capacity-churn
  "${BUILD_DIR}/growth-probe" growth
  "${CC:-clang}" "${flags[@]}" -DCRITERION_MEMORY_INITIAL_SLOTS=8 -DCRITERION_MEMORY_MAX_SLOTS=64 \
    -I Sources/CCriterionMemory/include "${sources[@]}" -o "${BUILD_DIR}/capacity-probe"
  "${BUILD_DIR}/capacity-probe" capacity
elif [[ "${PLATFORM}" == Darwin ]]; then
  "${BUILD_DIR}/probe" zones
  "${BUILD_DIR}/probe" conflict
  "${BUILD_DIR}/probe" hook-changed
else
  echo "error: no validated backend for ${PLATFORM}" >&2
  exit 1
fi
