#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

usage() {
  cat <<'USAGE'
Usage: scripts/build-docs.sh [--native] [--serve] [--module MODULE] [artifact-directory]

Build the library and command DocC archives, including navigation indexes.
  --native   Use the host Swift toolchain on macOS (requires Swift 6.2+).
  --serve    Serve an archive on 127.0.0.1 after building; Ctrl-C stops it.
  --module   Archive to serve (default Criterion); requires --serve.

DOCC_PORT selects the server port (default 0: choose an available port).
On macOS the default build runs in Linux, then serving runs on the host.
USAGE
}

native=false
serve=false
module=Criterion
module_selected=false
output=
while [[ $# -gt 0 ]]; do
  case "$1" in
    --native) native=true; shift ;;
    --serve) serve=true; shift ;;
    --module)
      if [[ $# -lt 2 ]]; then echo 'error: --module requires a module name' >&2; exit 2; fi
      module="$2"; module_selected=true; shift 2
      case "${module}" in Criterion|CriterionCLI|CriterionTool) ;; *) echo "error: unknown module '${module}'" >&2; exit 2 ;; esac
      ;;
    --help|-h) usage; exit 0 ;;
    -*) echo "error: unknown option '$1'" >&2; usage >&2; exit 2 ;;
    *)
      if [[ -n "${output}" ]]; then usage >&2; exit 2; fi
      output="$1"; shift
      ;;
  esac
done
if [[ "${module_selected}" == true && "${serve}" == false ]]; then
  echo 'error: --module requires --serve' >&2; exit 2
fi
if [[ "${serve}" == true ]] && ! command -v python3 >/dev/null 2>&1; then
  echo 'error: python3 is required for --serve' >&2; exit 1
fi

build_os="$(uname -s)"
if [[ "${build_os}" == Darwin && "${native}" == false ]]; then build_os=Linux; fi
readonly OUTPUT="${output:-.build/docs/${build_os}}"

if [[ "$(uname -s)" == Darwin && "${native}" == false ]]; then
  # Build in the container, but keep the server on the host's loopback interface.
  container_output="${OUTPUT}"
  if [[ "${container_output}" == /* ]]; then
    case "${container_output}" in
      "${ROOT_DIR}"/*) container_output="${container_output#"${ROOT_DIR}/"}" ;;
      *) echo 'error: container artifact directory must be inside this repository' >&2; exit 2 ;;
    esac
  fi
  scripts/run-linux.sh bash scripts/build-docs.sh "${container_output}"
else
  swift build --configuration release --scratch-path "${OUTPUT}/package"
  bin_path="$(swift build --configuration release --scratch-path "${OUTPUT}/package" --show-bin-path)"
  target="$(swift -print-target-info | awk -F '"' '/"triple"/ {print $4; exit}')"
  for product in Criterion CriterionCLI CriterionTool; do
    catalog_args=(--fallback-bundle-identifier "swift-criterion.${product}")
    if [[ "${product}" != CriterionTool ]]; then
      mkdir -p "${OUTPUT}/symbols/${product}"
      extract_args=(-module-name "${product}" -target "${target}"
        -I "${bin_path}/Modules" -I "${bin_path}/CCriterionSupport.build" -I "${bin_path}/CCriterionMemory.build"
        -Xcc "-I${ROOT_DIR}/Sources/CCriterionSupport/include"
        -minimum-access-level public -output-dir "${OUTPUT}/symbols/${product}")
      if [[ "$(uname -s)" == Darwin ]]; then
        extract_args+=(-sdk "$(xcrun --show-sdk-path)")
      fi
      swift symbolgraph-extract "${extract_args[@]}"
      catalog_args+=(--additional-symbol-graph-dir "${OUTPUT}/symbols/${product}")
    fi
    docc convert "Sources/${product}/${product}.docc" "${catalog_args[@]}" \
      --output-path "${OUTPUT}/${product}.doccarchive" \
      --emit-lmdb-index --transform-for-static-hosting --warnings-as-errors
    echo "DocC archive: ${OUTPUT}/${product}.doccarchive"
  done
fi

if [[ "${serve}" == true ]]; then
  exec python3 scripts/serve-docs.py "${OUTPUT}/${module}.doccarchive" \
    --module "${module}" --port "${DOCC_PORT:-0}"
fi
