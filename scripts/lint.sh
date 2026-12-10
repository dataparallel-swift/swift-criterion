#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

readonly VERSION="$(<"${ROOT_DIR}/.swiftlint-version")"
readonly LOCAL_TOOL="${ROOT_DIR}/.build/tools/swiftlint-${VERSION}-$(uname -s)-$(uname -m)/swiftlint"
if [[ -x "${LOCAL_TOOL}" ]]; then
  linter="${LOCAL_TOOL}"
else
  linter=swiftlint
fi

if ! command -v "${linter}" >/dev/null 2>&1 || [[ "$("${linter}" version)" != "${VERSION}" ]]; then
  echo "error: SwiftLint ${VERSION} required; run scripts/install-swiftlint.sh" >&2
  exit 1
fi

paths=()
for path in Package.swift Plugins Sources Tests Examples scripts; do
  if [[ -e "${ROOT_DIR}/${path}" ]]; then
    paths+=("${ROOT_DIR}/${path}")
  fi
done
if [[ ${#paths[@]} -eq 0 ]]; then
  echo "lint: no Swift package files yet"
  exit 0
fi

"${linter}" lint --config "${ROOT_DIR}/.swiftlint.yml" --strict --no-cache --quiet \
  "${paths[@]}" "$@"
