#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly VERSION="$(<"${ROOT_DIR}/.swiftformat-version")"
readonly TOOL_DIR="${ROOT_DIR}/.build/tools/swiftformat-${VERSION}-$(uname -s)-$(uname -m)"

if [[ ! -d "${TOOL_DIR}" ]]; then
  mkdir -p "$(dirname "${TOOL_DIR}")"
  git clone --depth 1 --branch "${VERSION}" \
    https://github.com/nicklockwood/SwiftFormat.git "${TOOL_DIR}"
fi

swift build --package-path "${TOOL_DIR}" --configuration release --product swiftformat
test "$("${TOOL_DIR}/.build/release/swiftformat" --version)" = "${VERSION}"
printf 'Installed SwiftFormat %s for scripts/format.sh\n' "${VERSION}"
