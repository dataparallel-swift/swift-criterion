#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly VERSION="$(<"${ROOT_DIR}/.swiftlint-version")"
readonly TOOL_DIR="${ROOT_DIR}/.build/tools/swiftlint-${VERSION}-$(uname -s)-$(uname -m)"

case "$(uname -s)/$(uname -m)" in
  Darwin/arm64|Darwin/x86_64)
    asset=portable_swiftlint.zip
    checksum=(shasum -a 256)
    ;;
  Linux/aarch64|Linux/arm64)
    asset=swiftlint_linux_arm64.zip
    checksum=(sha256sum)
    ;;
  Linux/x86_64)
    asset=swiftlint_linux_amd64.zip
    checksum=(sha256sum)
    ;;
  *)
    echo "error: no pinned SwiftLint binary for this platform" >&2
    exit 1
    ;;
esac

mkdir -p "${TOOL_DIR}"
cd "${TOOL_DIR}"
expected="$(awk -v asset="${asset}" '$2 == asset { print $1 }' "${ROOT_DIR}/scripts/swiftlint-checksums.txt")"
if [[ -z "${expected}" ]]; then
  echo "error: missing checksum for ${asset}" >&2
  exit 1
fi
curl --fail --location --retry 3 \
  "https://github.com/realm/SwiftLint/releases/download/${VERSION}/${asset}" \
  --output "${asset}"
printf '%s  %s\n' "${expected}" "${asset}" | "${checksum[@]}" --check
unzip -o "${asset}"
test "$(./swiftlint version)" = "${VERSION}"
printf 'Installed SwiftLint %s for scripts/lint.sh\n' "${VERSION}"
