#!/usr/bin/env bash
# Run the focused Criterion fidelity canaries. See README.md for interpretation.
set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${ROOT_DIR}"

if [[ $# -eq 0 || "$1" == --help ]]; then
  echo "Usage: Examples/Fidelity/collect-canaries.sh OUTPUT [REPETITIONS] [-- TIMING_OPTIONS...]"
  exit 0
fi
output="$1"
shift
repetitions=5
if [[ $# -gt 0 && "$1" != -- ]]; then
  repetitions="$1"
  shift
fi
if [[ ! "${repetitions}" =~ ^[1-9][0-9]*$ || ($# -gt 0 && "$1" != --) ]]; then
  echo "error: expected a positive repetition count and -- before extra timing options" >&2
  exit 2
fi
if [[ $# -gt 0 ]]; then shift; fi

# Exclusive creation keeps a rerun from corrupting the baseline.
mkdir -p "$(dirname "${output}")"
mkdir "${output}"
readonly package_path=Examples/Fidelity/Criterion
readonly scratch_path="${SWIFT_SCRATCH_PATH:-.build/fidelity-canaries}"
swift build --package-path "${package_path}" --scratch-path "${scratch_path}" -c release
if [[ "$(uname -s)" == Linux ]]; then
  swift build --package-path "${package_path}" --scratch-path "${scratch_path}" -c release \
    --product CriterionMemoryInterposer
fi
bin="$(swift build --package-path "${package_path}" --scratch-path "${scratch_path}" -c release --show-bin-path)"
swift --version > "${output}/toolchain.txt"
uname -a > "${output}/host.txt"
git rev-parse HEAD > "${output}/revision.txt"
git status --short > "${output}/worktree.txt"
printf '%q ' "$@" > "${output}/extra-timing-options.txt"
printf '\n' >> "${output}/extra-timing-options.txt"

"${bin}/CanaryPlain" --verify | tee "${output}/verify-plain.txt"
"${bin}/CanaryTiming" --verify | tee "${output}/verify-harness.txt"

# Keep the timing configuration fixed within the collection. Extra flags
# select the worker policy, such as --in-process.
timing_options=(--target-ms 20 --samples 20 --resamples 300)
for ((trial = 1; trial <= repetitions; trial++)); do
  directory="${output}/trial-${trial}"
  mkdir "${directory}"
  echo "Trial ${trial}/${repetitions}"
  order=(alone first after)
  paths=(plain linked-plain closure concrete)
  for ((i = 0; i < ${#order[@]}; i++)); do
    position="${order[(trial + i - 1) % ${#order[@]}]}"
    declaration=first
    filters=(--filter order/)
    case "${position}" in
      alone) filters=(--filter order/churn) ;;
      after) declaration=after ;;
    esac
    FIDELITY_CHURN_ORDER="${declaration}" "${bin}/CanaryTiming" --only-timing \
      "${timing_options[@]}" "$@" "${filters[@]}" --output "${directory}/order-${position}.json" \
      > "${directory}/order-${position}.txt" 2>&1
  done
  for operation in scalar array; do
    for ((i = 0; i < ${#paths[@]}; i++)); do
      path="${paths[(trial + i - 1) % ${#paths[@]}]}"
      log="${directory}/${operation}-${path}.txt"
      case "${path}" in
        plain) "${bin}/CanaryPlain" "${operation}" > "${log}" ;;
        linked-plain) "${bin}/CanaryTiming" --plain "${operation}" > "${log}" ;;
        *)
          "${bin}/CanaryTiming" --only-timing "${timing_options[@]}" "$@" --filter "inline/${operation}/${path}" \
            --output "${directory}/${operation}-${path}.json" > "${log}" 2>&1 ;;
      esac
    done
  done
done

for control in zero known; do
  case "${control}" in
    zero) name=control/dot-8192 ;;
    known) name=alloc/bytes-64-live-1 ;;
  esac
  for operations in 1 10 1000; do
    prefix="${output}/memory-${control}-${operations}"
    "${bin}/Benchmarks" --only-memory --filter "${name}" --operations "${operations}" --warmup 1 \
      --output "${prefix}.json" > "${prefix}.txt" 2>&1
  done
done

"${bin}/CanaryPlain" --summarize "${output}" "${repetitions}" > "${output}/summary.md"
cat "${output}/summary.md"
