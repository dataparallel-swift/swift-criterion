#!/usr/bin/env bash
# Collects fidelity observations for the current toolchain, on Linux.
#
# Usage: Examples/Fidelity/collect.sh OUTPUT [options]
#
#   --repetitions N   fresh processes per (kind, configuration, kernel); default 10
#   --suite-repetitions N  whole-suite processes per harness; default 5
#   --seed N          shuffle seed for the run order; default 1
#   --kernels LIST    space-separated kernel names; default: every kernel
#   --kinds LIST      subset of: fixed harness memory compare suite rss; default: all except rss
#   --configurations LIST  subset of configurations, such as "criterion/timing
#                     plain/main"; default: all
#
# Every run is a fresh process, executed in one seeded random order across
# kinds, configurations, kernels and repetitions; environment/plan-balance.txt
# records each group's mean position. Each run directory records its metadata,
# the child's stdout/stderr, external rusage from fidelity-launch and any harness
# result files. OUTPUT must not already hold runs. Run build.sh with the same
# toolchain first.

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly EXAMPLE_DIR="${ROOT_DIR}/Examples/Fidelity"
readonly SWIFT_VERSION="$(swift --version 2>&1 | sed -n '1s/.*Swift version \([0-9][0-9.]*\).*/\1/p')"
readonly SCRATCH="${ROOT_DIR}/.build/fidelity/${SWIFT_VERSION}"
readonly PLAIN="${SCRATCH}/kernels/release/fidelity-plain"
readonly LAUNCH="${SCRATCH}/kernels/release/fidelity-launch"
readonly BENCHMARKS="${SCRATCH}/criterion/release/Benchmarks"

if [[ $# -lt 1 || "$1" == --* ]]; then
  sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 2
fi
readonly OUTPUT="$1"
shift
repetitions=10
suite_repetitions=5
seed=1
kernels=
kinds="fixed harness memory compare suite"
configurations=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repetitions) repetitions="$2"; shift 2 ;;
    --suite-repetitions) suite_repetitions="$2"; shift 2 ;;
    --seed) seed="$2"; shift 2 ;;
    --kernels) kernels="$2"; shift 2 ;;
    --kinds) kinds="$2"; shift 2 ;;
    --configurations) configurations="$2"; shift 2 ;;
    *) echo "error: unknown option $1" >&2; exit 2 ;;
  esac
done

if [[ -d "${OUTPUT}/runs" ]]; then
  echo "error: ${OUTPUT} already holds runs; choose a new output directory" >&2
  exit 2
fi
mkdir -p "${OUTPUT}/runs" "${OUTPUT}/environment"
if [[ -z "${kernels}" ]]; then
  kernels="$("${PLAIN}" --list | tr '\n' ' ')"
fi
"${PLAIN}" --describe > "${OUTPUT}/environment/kernels.jsonl"
"${PLAIN}" --list > "${OUTPUT}/environment/kernel-names.txt"
"${PLAIN}" --comparisons > "${OUTPUT}/environment/comparisons.txt"

# Environment and linkage manifest.
{
  echo "swift_version=${SWIFT_VERSION}"
  echo "seed=${seed}"
  echo "repetitions=${repetitions}"
  echo "suite_repetitions=${suite_repetitions}"
  echo "kinds=${kinds}"
  echo "rss_warmup=${FIDELITY_WARMUP:-1}"
  echo "kernels=${kernels}"
  echo "started=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "${OUTPUT}/environment/settings.txt"
swift --version > "${OUTPUT}/environment/swift-version.txt" 2>&1
uname -a > "${OUTPUT}/environment/uname.txt"
ldd --version > "${OUTPUT}/environment/glibc.txt"
cat /etc/os-release > "${OUTPUT}/environment/os-release.txt"
cat /proc/cpuinfo > "${OUTPUT}/environment/cpuinfo.txt"
nproc > "${OUTPUT}/environment/nproc.txt"
getconf PAGE_SIZE > "${OUTPUT}/environment/page-size.txt"
cat /sys/devices/system/cpu/online > "${OUTPUT}/environment/online-cpus.txt"
grep '^Cpus_allowed_list:' /proc/self/status > "${OUTPUT}/environment/affinity.txt"
cat /sys/kernel/mm/transparent_hugepage/enabled > "${OUTPUT}/environment/thp.txt" 2>/dev/null || true
env | sort | grep -v -E '^(HOSTNAME|PWD|OLDPWD|SHLVL|_)=' > "${OUTPUT}/environment/env.txt"
dpkg -l libjemalloc2 2>/dev/null | tail -1 > "${OUTPUT}/environment/jemalloc.txt" || true
{
  for executable in \
    "${PLAIN}" \
    "${BENCHMARKS}" \
    "${SCRATCH}/criterion/release/libCriterionMemoryInterposer.so"; do
    echo "== ${executable#"${SCRATCH}/"}"
    readelf -d "${executable}" | grep NEEDED | sed 's/.*Shared library: //'
    nm -D --defined-only "${executable}" | grep -E ' (malloc|free|calloc|realloc|posix_memalign|swift_retain|swift_release)$' || true
  done
} > "${OUTPUT}/environment/linkage.txt"

# Kernel machine code must be identical in every executable. Hash every
# FidelityKernels function, including specialized clones that run methods
# branch to. Normalization removes only what depends on where an executable
# placed code and data: instruction addresses, absolute branch targets (the
# symbol and offset are kept), and the page and page-offset operands of
# adrp-based address formation, which also hides adrp operands' nearest-symbol
# names. Constants, stack offsets and field offsets are compared as emitted.
{
  for executable in \
    "${PLAIN}" \
    "${BENCHMARKS}"; do
    objdump -d --no-show-raw-insn "${executable}" | awk '
      /^[0-9a-f]+ <[$]s15FidelityKernels[^>]*>:$/ {
        name = substr($2, 2, length($2) - 3)
        body = ""
        split("", page)
        next
      }
      name != "" && /^$/ { print name, body; name = ""; next }
      name != "" {
        sub(/^[ \t]*[0-9a-f]+:[ \t]*/, "")
        sub(/[ \t]*\/\/.*$/, "")
        gsub(/[ \t]+/, " ")
        mnemonic = $1
        operands = substr($0, length(mnemonic) + 2)
        split(operands, field, ", ")
        destination = field[1]
        if (mnemonic == "adrp") {
          page[destination] = 1
          body = body ";adrp " destination ", <page>"
          next
        }
        gsub(/[0-9a-f]+ </, "<")
        base = ""
        if (match(operands, /\[x[0-9]+, #/)) {
          base = substr(operands, RSTART + 1, RLENGTH - 4)
        } else if (mnemonic == "add" && field[3] ~ /^#/) {
          base = field[2]
        }
        if (base in page) {
          gsub(/#(0x[0-9a-f]+|[0-9]+)/, "#lo12")
        }
        if (mnemonic !~ /^st/ && destination in page) {
          delete page[destination]
        }
        body = body ";" $0
      }' | while read -r symbol body; do
      echo "${executable#"${SCRATCH}/"} ${symbol} $(printf '%s' "${body}" | md5sum | cut -c1-16)"
    done
  done
} > "${OUTPUT}/environment/kernel-code.txt"

# Plan: one line per run, "kind configuration kernel repetition".
plan="${OUTPUT}/environment/plan.txt"
: > "${plan}.unshuffled"
for repetition in $(seq 1 "${repetitions}"); do
  for kind in ${kinds}; do
    case "${kind}" in
      fixed)
        for kernel in ${kernels}; do
          for configuration in plain/main plain/secondary criterion/timing; do
            echo "fixed ${configuration} ${kernel} ${repetition}"
          done
        done
        ;;
      harness)
        for kernel in ${kernels}; do
          echo "harness criterion/timing ${kernel} ${repetition}"
        done
        ;;
      memory)
        for kernel in ${kernels}; do
          echo "memory criterion/memory ${kernel} ${repetition}"
        done
        ;;
      rss)
        for kernel in ${kernels}; do
          for configuration in plain/main criterion/fixed-rss criterion/worker-rss; do
            echo "rss ${configuration} ${kernel} ${repetition}"
          done
        done
        ;;
      compare)
        # Only comparisons whose members are both selected.
        while read -r group baseline contender; do
          if [[ " ${kernels} " == *" ${baseline} "* && " ${kernels} " == *" ${contender} "* ]]; then
            echo "compare criterion/timing compare/${group} ${repetition}"
          fi
        done < "${OUTPUT}/environment/comparisons.txt"
        ;;
      suite)
        if [[ ${repetition} -le ${suite_repetitions} ]]; then
          echo "suite criterion/timing all ${repetition}"
        fi
        ;;
    esac
  done >> "${plan}.unshuffled"
done
if [[ -n "${configurations}" ]]; then
  awk -v keep=" ${configurations} " 'index(keep, " " $2 " ")' "${plan}.unshuffled" > "${plan}.selected"
  mv "${plan}.selected" "${plan}.unshuffled"
fi
if [[ ! -s "${plan}.unshuffled" ]]; then
  echo "error: no runs match the selected kinds, configurations and kernels" >&2
  exit 2
fi
# Seeded uniform shuffle: sort by a pseudo-random key from awk's seeded
# generator, with the line number breaking ties.
awk -v seed="${seed}" 'BEGIN { srand(seed) } { printf "%.12f\t%d\t%s\n", rand(), NR, $0 }' "${plan}.unshuffled" |
  sort -t "$(printf '\t')" -k1,1n -k2,2n | cut -f3- > "${plan}"
rm "${plan}.unshuffled"

# Mean plan position per repetition and per kind/configuration; a uniform order
# puts each near (N+1)/2, with standard error about N/sqrt(12 n).
awk '
  { total++; position[$4] += NR; count[$4]++; group = $1 " " $2; gposition[group] += NR; gcount[group]++ }
  END {
    expected = (total + 1) / 2
    printf "runs %d, expected mean position %.1f\n", total, expected
    for (r in position) {
      error = total / sqrt(12 * count[r])
      printf "repetition %s: mean %.1f, %.1f standard errors\n", r, position[r] / count[r], (position[r] / count[r] - expected) / error
    }
    for (g in gposition) {
      error = total / sqrt(12 * gcount[g])
      printf "%s: mean %.1f, %.1f standard errors\n", g, gposition[g] / gcount[g], (gposition[g] / gcount[g] - expected) / error
    }
  }' "${plan}" > "${OUTPUT}/environment/plan-balance.txt"

fixed_operations() {
  grep -F "\"kernel\":\"$1\"," "${OUTPUT}/environment/kernels.jsonl" | sed -E 's/.*"fixed_operations":([0-9]+).*/\1/'
}

total="$(wc -l < "${plan}")"
index=0
while read -r kind configuration kernel repetition; do
  index=$((index + 1))
  directory="${OUTPUT}/runs/$(printf '%05d' "${index}")"
  mkdir -p "${directory}"
  printf '{"record":"run","index":%d,"kind":"%s","configuration":"%s","kernel":"%s","repetition":%d,"started":"%s"}\n' \
    "${index}" "${kind}" "${configuration}" "${kernel}" "${repetition}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "${directory}/run.json"
  printf '[%d/%d] %s %s %s #%s\n' "${index}" "${total}" "${kind}" "${configuration}" "${kernel}" "${repetition}"

  status=0
  (
    exec > "${directory}/stdout.txt" 2> "${directory}/stderr.txt"
    export FIDELITY_REPORT_THREAD=1
    case "${kind}/${configuration}" in
      fixed/plain/main)
        FIDELITY_KERNEL="${kernel}" "${LAUNCH}" "${directory}/external.jsonl" -- "${PLAIN}" ;;
      fixed/plain/secondary)
        FIDELITY_KERNEL="${kernel}" FIDELITY_THREAD=secondary "${LAUNCH}" "${directory}/external.jsonl" -- "${PLAIN}" ;;
      fixed/criterion/timing)
        FIDELITY_KERNEL="${kernel}" "${LAUNCH}" "${directory}/external.jsonl" -- "${BENCHMARKS}" ;;
      harness/criterion/timing | compare/criterion/timing)
        "${LAUNCH}" "${directory}/external.jsonl" -- "${BENCHMARKS}" --only-timing --filter "${kernel}" --output "${directory}/criterion.json" ;;
      memory/criterion/memory)
        "${LAUNCH}" "${directory}/external.jsonl" -- "${BENCHMARKS}" --only-memory \
          --filter "${kernel}" \
          --operations "$(fixed_operations "${kernel}")" \
          --output "${directory}/criterion-memory.json" ;;
      rss/plain/main | rss/criterion/fixed-rss)
        executable="${PLAIN}"
        if [[ "${configuration}" == criterion/fixed-rss ]]; then executable="${BENCHMARKS}"; fi
        FIDELITY_KERNEL="${kernel}" FIDELITY_RSS_WINDOW=1 FIDELITY_THREAD=current \
          FIDELITY_OPERATIONS="$(fixed_operations "${kernel}")" FIDELITY_WARMUP="${FIDELITY_WARMUP:-1}" \
          "${LAUNCH}" "${directory}/external.jsonl" -- "${executable}" ;;
      rss/criterion/worker-rss)
        # Report formatting from the thread diagnostic would be measured as part of setup.
        unset FIDELITY_REPORT_THREAD
        occurrence="$(awk -v name="${kernel}" '$0 == name { print NR; exit }' "${OUTPUT}/environment/kernel-names.txt")"
        "${LAUNCH}" "${directory}/external.jsonl" -- "${BENCHMARKS}" --only-memory \
          --occurrence "${occurrence}" --operations "$(fixed_operations "${kernel}")" \
          --warmup "${FIDELITY_WARMUP:-1}" --output "${directory}/criterion-memory.json" ;;
      suite/criterion/timing)
        # Select independent kernels in declaration order.
        "${LAUNCH}" "${directory}/external.jsonl" -- "${BENCHMARKS}" --only-timing \
          --filter control/ \
          --filter heat/ \
          --filter alloc/ \
          --filter tree/ \
          --filter arc/ \
          --filter neighbors/ \
          --output "${directory}/criterion.json" ;;
      *)
        echo "error: no runner for ${kind} ${configuration}" >&2
        exit 2 ;;
    esac
  ) || status=$?
  if [[ ${status} -ne 0 ]]; then
    echo "  run failed with status ${status}; see ${directory}/stderr.txt" >&2
    echo "${index} ${kind} ${configuration} ${kernel} ${repetition} status=${status}" >> "${OUTPUT}/failures.txt"
  fi
done < "${plan}"

date -u +%Y-%m-%dT%H:%M:%SZ > "${OUTPUT}/environment/finished.txt"
