#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

readonly VERSION="$(<"${ROOT_DIR}/.swiftformat-version")"
readonly LOCAL_TOOL="${ROOT_DIR}/.build/tools/swiftformat-${VERSION}-$(uname -s)-$(uname -m)/.build/release/swiftformat"
if [[ -x "${LOCAL_TOOL}" ]]; then
  formatter="${LOCAL_TOOL}"
else
  formatter=swiftformat
fi

if ! command -v "${formatter}" >/dev/null 2>&1; then
  echo "error: SwiftFormat ${VERSION} required; run scripts/install-swiftformat.sh" >&2
  exit 1
fi
if [[ "$("${formatter}" --version)" != "${VERSION}" ]]; then
  echo "error: SwiftFormat ${VERSION} required; run scripts/install-swiftformat.sh" >&2
  exit 1
fi

paths=()
for path in Package.swift Plugins Sources Tests Examples scripts; do
  if [[ -e "${ROOT_DIR}/${path}" ]]; then
    paths+=("${ROOT_DIR}/${path}")
  fi
done
if [[ ${#paths[@]} -eq 0 ]]; then
  echo "format: no Swift package files yet"
  exit 0
fi

"${formatter}" --cache ignore "${paths[@]}" "$@"
