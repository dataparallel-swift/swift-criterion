#!/usr/bin/env bash

set -euo pipefail

readonly ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"
mkdir -p .build
readonly FIXTURE_DIR="$(mktemp -d "${ROOT_DIR}/.build/tooling.XXXXXX")"
readonly FIXTURE_PATH="${FIXTURE_DIR#"${ROOT_DIR}/"}"
trap 'rm -rf "${FIXTURE_DIR}"' EXIT

expect_status() {
  local expected="$1"
  shift
  local status=0
  "$@" >"${FIXTURE_DIR}/command.log" 2>&1 || status=$?
  if [[ "${status}" -ne "${expected}" ]]; then
    cat "${FIXTURE_DIR}/command.log" >&2
    echo "error: expected status ${expected}, got ${status}: $*" >&2
    exit 1
  fi
}

echo "tooling: checking argument rejection"
expect_status 2 scripts/run-linux.sh
expect_status 2 scripts/run-linux.sh --unknown
expect_status 2 scripts/run-linux.sh --swift
expect_status 2 scripts/run-linux.sh --configuration invalid -- true

echo "tooling: checking Linux execution, configuration and logging"
scripts/run-linux.sh --configuration debug -- bash -c 'test "${SWIFT_BUILD_CONFIGURATION}" = debug'
scripts/run-linux.sh --log "${FIXTURE_DIR}/version.log" -- swift --version
test -s "${FIXTURE_DIR}/version.log"
expect_status 7 scripts/run-linux.sh --log "${FIXTURE_DIR}/failure.log" -- bash -c 'echo tooling-failure >&2; exit 7'
if ! rg -q tooling-failure "${FIXTURE_DIR}/failure.log"; then
  echo "error: failure output missing from runner log" >&2
  exit 1
fi

echo "tooling: checking release build/test wrappers with an isolated package"
mkdir -p "${FIXTURE_DIR}/scripts" "${FIXTURE_DIR}/Sources/ToolingFixture" "${FIXTURE_DIR}/Tests/ToolingFixtureTests"
cp scripts/run-linux.sh scripts/build-linux.sh scripts/test-linux.sh "${FIXTURE_DIR}/scripts/"
cat >"${FIXTURE_DIR}/Package.swift" <<'SWIFT'
// swift-tools-version: 6.2
import PackageDescription
let package = Package(
    name: "ToolingFixture",
    targets: [
        .target(name: "ToolingFixture"),
        .testTarget(name: "ToolingFixtureTests", dependencies: ["ToolingFixture"]),
    ]
)
SWIFT
cat >"${FIXTURE_DIR}/Sources/ToolingFixture/ToolingFixture.swift" <<'SWIFT'
public enum ToolingFixture {}
SWIFT
cat >"${FIXTURE_DIR}/Tests/ToolingFixtureTests/ReleaseTests.swift" <<'SWIFT'
import Testing
@testable import ToolingFixture

@Test func wrapperSelectsReleaseConfiguration() {
    #expect(!_isDebugAssertConfiguration())
}
SWIFT
# Clear caller overrides so this checks the wrappers' defaults and scratch layout.
env -u SWIFT_BUILD_CONFIGURATION -u SWIFT_SCRATCH_PATH \
  scripts/run-linux.sh -- "${FIXTURE_PATH}/scripts/build-linux.sh"
env -u SWIFT_BUILD_CONFIGURATION -u SWIFT_SCRATCH_PATH \
  scripts/run-linux.sh -- "${FIXTURE_PATH}/scripts/test-linux.sh"
test -d "${FIXTURE_DIR}/.build/linux/release"

echo "tooling checks passed"
