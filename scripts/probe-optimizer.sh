#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
if [[ "$(uname -s)" == Darwin ]]; then
  exec scripts/run-linux.sh bash scripts/probe-optimizer.sh "$@"
fi
if [[ $# -gt 1 || "${1:-}" == -* ]]; then
  echo 'Usage: scripts/probe-optimizer.sh [artifact-directory]' >&2
  exit 2
fi

readonly OUTPUT="${1:-.build/optimizer}"
readonly FIXTURE=Tests/Fixtures/Optimizer
mkdir -p "${OUTPUT}"
readonly OUTPUT_ABSOLUTE="$(cd "${OUTPUT}" && pwd)"

# Keep the exact commands alongside artifacts; never enable whole-program LTO
# silently. The separate C sink is an intentionally opaque baseline.
exec > >(tee "${OUTPUT}/commands.log") 2>&1
set -x
swiftc --version > "${OUTPUT}/environment.txt"
clang --version >> "${OUTPUT}/environment.txt"
uname -a >> "${OUTPUT}/environment.txt"
cat /etc/os-release >> "${OUTPUT}/environment.txt"
git rev-parse HEAD >> "${OUTPUT}/environment.txt"
git status --short >> "${OUTPUT}/environment.txt"
find "${FIXTURE}" -type f -exec sha256sum {} + > "${OUTPUT}/sources.sha256"

flags=(-O -whole-module-optimization -swift-version 6 -I "${FIXTURE}/CProbe/include")
clang -O2 -fPIC -I "${FIXTURE}/CProbe/include" -c "${FIXTURE}/CProbe/CProbe.c" -o "${OUTPUT}/CProbe.o"
swiftc "${flags[@]}" -parse-as-library -module-name ProbeSupport \
  -emit-module -emit-module-path "${OUTPUT}/ProbeSupport.swiftmodule" \
  -emit-library "${FIXTURE}/ProbeSupport.swift" "${OUTPUT}/CProbe.o" \
  -o "${OUTPUT}/libProbeSupport.so"

client_flags=("${flags[@]}" -I "${OUTPUT}" -L "${OUTPUT}" -lProbeSupport)
swiftc "${client_flags[@]}" -parse-as-library -module-name OptimizerProbe \
  -emit-sil "${FIXTURE}/Kernels.swift" > "${OUTPUT}/kernels.sil"
swiftc "${client_flags[@]}" -parse-as-library -module-name OptimizerProbe \
  -emit-ir "${FIXTURE}/Kernels.swift" > "${OUTPUT}/kernels.ll"
swiftc "${client_flags[@]}" -parse-as-library -module-name OptimizerProbe \
  -emit-assembly "${FIXTURE}/Kernels.swift" -o "${OUTPUT}/kernels.s"
swiftc "${flags[@]}" -parse-as-library -module-name ProbeSupport \
  -emit-sil "${FIXTURE}/ProbeSupport.swift" > "${OUTPUT}/support.sil"
swiftc "${flags[@]}" -parse-as-library -module-name ProbeSupport \
  -emit-assembly "${FIXTURE}/ProbeSupport.swift" -o "${OUTPUT}/support.s"
swiftc "${client_flags[@]}" -parse-as-library -module-name OptimizerProbe \
  "${FIXTURE}/Kernels.swift" "${FIXTURE}/Driver.swift" \
  -Xlinker -rpath -Xlinker "${OUTPUT_ABSOLUTE}" -lm -o "${OUTPUT}/probe"
"${OUTPUT}/probe" 1000000 > "${OUTPUT}/runtime.txt"
swiftc -O -parse-as-library "${FIXTURE}/Inspect.swift" -o "${OUTPUT}/inspect"
"${OUTPUT}/inspect" "${OUTPUT}" | tee "${OUTPUT}/inspection.txt"
set +x
echo "Optimizer artifacts and runtime checks: ${OUTPUT}"
