#!/usr/bin/env bash

set -euo pipefail
readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly VERSION=1.9.0
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) platform=osx-arm64; digest=794a4182f3717a4730eb0dc8c08f290880a6a56c010f7335e32ceda7a1a3178e ;;
  Darwin-x86_64) platform=osx-64; digest=16c3e64b41fa80dbab219efe1eeb88700cf1ae421c566dbf799f17ecf9ea1084 ;;
  Linux-aarch64|Linux-arm64) platform=linux-aarch64; digest=99a5f96436efbb46fa469b88c28c9c9d864c02c283f18c38fd2b730eeb0ea320 ;;
  Linux-x86_64) platform=linux-64; digest=f557637a159c7510a1486e1e41a86c3919abd71c18abc0826b499c76c712aa53 ;;
  *) echo 'error: supported platforms are macOS/Linux ARM64/x86_64' >&2; exit 1 ;;
esac
readonly DESTINATION="${ROOT_DIR}/.build/tools/vl-convert-${VERSION}-$(uname -s)-$(uname -m)"
if [[ -x "${DESTINATION}/bin/vl-convert" ]]; then
  test "$("${DESTINATION}/bin/vl-convert" --version)" = "vl-convert ${VERSION}"
  printf '%s\n' "${DESTINATION}/bin/vl-convert"
  exit 0
fi
readonly WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
if [[ -n "${VL_CONVERT_ARCHIVE:-}" ]]; then
  cp "${VL_CONVERT_ARCHIVE}" "${WORK}/release.zip"
else
  curl --fail --location --retry 2 \
    "https://github.com/vega/vl-convert/releases/download/v${VERSION}/vl-convert_${platform}.zip" \
    --output "${WORK}/release.zip"
fi
if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "${WORK}/release.zip")"
else
  actual="$(shasum -a 256 "${WORK}/release.zip")"
fi
if [[ "${actual%% *}" != "${digest}" ]]; then
  echo 'error: vl-convert release checksum mismatch' >&2
  exit 1
fi
unzip -q "${WORK}/release.zip" -d "${WORK}/unpacked"
chmod +x "${WORK}/unpacked/bin/vl-convert"
test "$("${WORK}/unpacked/bin/vl-convert" --version)" = "vl-convert ${VERSION}"
mkdir -p "$(dirname "${DESTINATION}")"
# Keep the upstream executable and accompanying license notices together.
mv "${WORK}/unpacked" "${DESTINATION}"
printf '%s\n' "${DESTINATION}/bin/vl-convert"
