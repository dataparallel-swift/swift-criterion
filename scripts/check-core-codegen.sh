#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
if [[ "$(uname -s)" == Darwin ]]; then
  exec scripts/run-linux.sh bash scripts/check-core-codegen.sh "$@"
fi
if [[ $# -gt 1 || "${1:-}" == -* ]]; then
  echo 'Usage: scripts/check-core-codegen.sh [artifact-directory]' >&2
  exit 2
fi
readonly OUTPUT="${1:-.build/core-codegen}"
readonly FIXTURE=Tests/Fixtures/Optimizer
mkdir -p "${OUTPUT}"
exec > >(tee "${OUTPUT}/commands.log") 2>&1
set -x
swift --version > "${OUTPUT}/environment.txt"
clang --version >> "${OUTPUT}/environment.txt"
uname -a >> "${OUTPUT}/environment.txt"
git rev-parse HEAD >> "${OUTPUT}/environment.txt"
git status --short >> "${OUTPUT}/environment.txt"
find Sources "${FIXTURE}" -type f -exec sha256sum {} + > "${OUTPUT}/sources.sha256"
swift build --configuration release --scratch-path "${OUTPUT}/package"
bin_path="$(swift build --configuration release --scratch-path "${OUTPUT}/package" --show-bin-path)"
support_headers="${ROOT_DIR}/Sources/CCriterionSupport/include"
flags=(-O -whole-module-optimization -swift-version 6 -parse-as-library
  -I "${bin_path}/Modules" -I "${support_headers}")
swiftc "${flags[@]}" -module-name CoreCodegen -emit-sil "${FIXTURE}/CoreKernels.swift" > "${OUTPUT}/core.sil"
swiftc "${flags[@]}" -module-name CoreCodegen -emit-ir "${FIXTURE}/CoreKernels.swift" > "${OUTPUT}/core.ll"
swiftc "${flags[@]}" -module-name CoreCodegen -emit-assembly "${FIXTURE}/CoreKernels.swift" -o "${OUTPUT}/core.s"
swiftc "${flags[@]}" -module-name AsyncCodegen -emit-sil "${FIXTURE}/AsyncKernels.swift" > "${OUTPUT}/async.sil"
swiftc "${flags[@]}" -module-name AsyncCodegen -emit-ir "${FIXTURE}/AsyncKernels.swift" > "${OUTPUT}/async.ll"
swiftc "${flags[@]}" -module-name AsyncCodegen -emit-assembly "${FIXTURE}/AsyncKernels.swift" -o "${OUTPUT}/async.s"
# A same-module probe uses the actual internal helper, without a host throws
# conversion, to audit typed error transport separately from batch reporting.
loop_flags=(-O -whole-module-optimization -swift-version 6 -parse-as-library
  -module-name Criterion -package-name swift_criterion -I "${support_headers}")
swiftc "${loop_flags[@]}" -emit-ir Sources/Criterion/*.swift "${FIXTURE}/TypedLoop.swift" > "${OUTPUT}/typed-loop.ll"
swiftc "${loop_flags[@]}" -emit-sil Sources/Criterion/*.swift "${FIXTURE}/TypedLoop.swift" > "${OUTPUT}/typed-loop.sil"
swiftc -O -parse-as-library "${FIXTURE}/Inspect.swift" -o "${OUTPUT}/inspect"
"${OUTPUT}/inspect" "${OUTPUT}" --core | tee "${OUTPUT}/inspection.txt"
set +x
echo "Production core code-generation artifacts: ${OUTPUT}"
