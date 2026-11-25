#!/usr/bin/env bash
# Runs kernels in the plain executable with glibc and with jemalloc preloaded,
# on Linux, to separate allocator effects from harness effects.
#
# Usage: Examples/Fidelity/allocator-probe.sh [KERNEL...]
#
#   --processes N   fresh processes per kernel and allocator; default 5
#
# For each kernel this prints jemalloc's small-class allocations per operation
# by size, measured with thread caches off as the difference between runs of
# two and one operations, then the median fixed-loop time of each process
# under both allocators. Defaults to the nested and compressed neighbor kernels
# at cost 0 and 2. Run build.sh with the same toolchain first; the container
# image provides libjemalloc.

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly SWIFT_VERSION="$(swift --version 2>&1 | sed -n '1s/.*Swift version \([0-9][0-9.]*\).*/\1/p')"
readonly PLAIN="${ROOT_DIR}/.build/fidelity/${SWIFT_VERSION}/kernels/release/fidelity-plain"

processes=5
kernels=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --processes) processes="$2"; shift 2 ;;
    --*) sed -n '2,14p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
    *) kernels+=("$1"); shift ;;
  esac
done
if [[ ${#kernels[@]} -eq 0 ]]; then
  kernels=(
    neighbors/nested-cost-0
    neighbors/compressed-cost-0
    neighbors/nested-cost-2
    neighbors/compressed-cost-2
  )
fi

jemalloc="$(find /usr/lib /usr/local/lib -name 'libjemalloc.so.2' 2>/dev/null | sed -n 1p)"
if [[ -z "${jemalloc}" ]]; then
  echo "libjemalloc.so.2 not found; use the image built from Containerfile" >&2
  exit 1
fi

# Prints "size count" for every small jemalloc bin after OPERATIONS timed
# operations and one warmup operation of KERNEL.
bins() {
  FIDELITY_KERNEL="$1" FIDELITY_OPERATIONS="$2" FIDELITY_SAMPLES=1 FIDELITY_WARMUP=1 \
    LD_PRELOAD="${jemalloc}" MALLOC_CONF=tcache:false,stats_print:true \
    "${PLAIN}" 2>&1 >/dev/null |
    awk '
      /^bins:/ && !done { on = 1; next }
      on && $1 !~ /^[0-9]+$/ { on = 0; done = 1 }
      on { print $1, $4 }
    '
}

# Prints the median per-operation time in microseconds of one process.
median_time() {
  FIDELITY_KERNEL="$1" LD_PRELOAD="$2" "${PLAIN}" |
    awk '
      /"record":"sample"/ {
        match($0, /"operations":[0-9]+/)
        operations = substr($0, RSTART + 13, RLENGTH - 13)
        match($0, /"elapsed_ns":[0-9]+/)
        elapsed = substr($0, RSTART + 13, RLENGTH - 13)
        times[++count] = elapsed / operations / 1000
      }
      END {
        for (i = 2; i <= count; i++) {
          value = times[i]
          for (j = i - 1; j > 0 && times[j] > value; j--) {
            times[j + 1] = times[j]
          }
          times[j + 1] = value
        }
        printf "%.1f", times[int((count + 1) / 2)]
      }
    '
}

echo "Swift ${SWIFT_VERSION}; ${jemalloc}"
for kernel in "${kernels[@]}"; do
  echo
  echo "${kernel}"
  echo "  jemalloc small-class allocations per operation:"
  join <(bins "${kernel}" 1 | sort -k1,1) <(bins "${kernel}" 2 | sort -k1,1) |
    awk '$3 > $2 { print $1, $3 - $2 }' |
    sort -n -k1,1 |
    awk '{ printf "    %6d B: %d\n", $1, $2 } END { if (NR == 0) print "    none" }'
  for allocator in glibc jemalloc; do
    preload=
    [[ "${allocator}" == jemalloc ]] && preload="${jemalloc}"
    times=()
    for _ in $(seq "${processes}"); do
      times+=("$(median_time "${kernel}" "${preload}")")
    done
    printf '  %-8s µs/op by process: %s\n' "${allocator}" "${times[*]}"
  done
done
