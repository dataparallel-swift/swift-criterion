#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

exec "${ROOT_DIR}/scripts/run-linux.sh" env CRITERION_REGENERATE_FIXTURES=1 \
  scripts/test-linux.sh --filter regenerateGoldenDocuments
