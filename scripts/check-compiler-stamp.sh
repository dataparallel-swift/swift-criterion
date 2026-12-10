#!/usr/bin/env bash
set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
if [[ "${1:-}" == --native ]]; then
  shift
elif [[ "$(uname -s)" != Linux ]]; then
  exec scripts/run-linux.sh scripts/check-compiler-stamp.sh "$@"
fi
if [[ $# -ne 0 ]]; then echo 'Usage: scripts/check-compiler-stamp.sh [--native]' >&2; exit 2; fi

readonly SCRATCH="${SWIFT_SCRATCH_PATH:-.build/compiler-stamp-check/$(uname -s)}"
readonly FIXTURE="Tests/Fixtures/PackageConsumer"
mkdir -p "${SCRATCH}"
results="$(mktemp -d "${SCRATCH}/results.XXXXXX")"
swiftc -print-target-info > "${results}/compiler.json"

for side in baseline candidate; do
  build=(swift build -c release --package-path "${FIXTURE}" --scratch-path "${SCRATCH}/${side}")
  "${build[@]}" --product CommandConsumer
  if [[ "$(uname -s)" == Linux ]]; then
    "${build[@]}" --product CriterionMemoryInterposer
  fi
  bin_dir="$("${build[@]}" --show-bin-path)"
  "${bin_dir}/CommandConsumer" --filter first --samples 10 --target-ms 1 --resamples 50 \
    --worker-repetitions 10 --operations 10 -o "${results}/${side}.json"
done

tool_build=(swift build -c release --scratch-path "${SCRATCH}/tool")
"${tool_build[@]}" --product criterion
tool_dir="$("${tool_build[@]}" --show-bin-path)"
# The budgets probe evidence plumbing, independent of small timing or allocator fluctuations.
"${tool_dir}/criterion" compare "${results}/baseline.json" "${results}/candidate.json" \
  --max-slowdown-percent 1000 --max-extra-allocations-per-operation 8 \
  --max-extra-bytes-per-operation 1024 --json > "${results}/verdict.json"
swift scripts/check-compiler-stamp.swift "${results}/compiler.json" "${results}/baseline.json" \
  "${results}/candidate.json" "${results}/verdict.json"
