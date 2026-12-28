#!/bin/zsh
# The repository gate: toolchain, formatting, generated project freshness, package tests, app build.
# Usage: scripts/check.sh [--unsigned]   (--unsigned for CI and machines without the signing identity)
set -euo pipefail
cd "${0:A:h}/.."

: "${DEVELOPER_DIR:=/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR

sign_args=()
if (( $# == 1 )) && [[ "$1" == "--unsigned" ]]; then
  sign_args=(CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=-)
elif (( $# != 0 )); then
  echo "check: usage: scripts/check.sh [--unsigned]" >&2
  exit 2
fi

scripts/doctor.sh

echo "== script tests"
python3 scripts/run-script-tests.py

echo "== format lint"
xcrun swift format lint --strict --recursive --parallel Packages/RecortiaKit/Sources Packages/RecortiaKit/Tests RecortiaApp

echo "== generated project is current (compared with git)"
scripts/check-project-fresh.sh

echo "== TLA+ specs"
python3 scripts/verify-tla.py

echo "== package tests"
scripts/test-packages.sh

echo "== app build"
xcodebuild -project Recortia.xcodeproj -scheme Recortia -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build/dd -onlyUsePackageVersionsFromResolvedFile \
  "${sign_args[@]}" build | tail -3

echo "== pt-BR covers every extracted string"
scripts/check-localization.py .build/dd Recortia

echo "== E2E target build (the runner must keep compiling)"
xcodebuild -project Recortia.xcodeproj -scheme RecortiaE2E -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build/dd -onlyUsePackageVersionsFromResolvedFile \
  "${sign_args[@]}" build | tail -3

echo "== E2E binary refuses missing or malformed launch requests"
# A binary that failed to refuse would start the real runner, which drives the foreground; hold the
# shared E2E lock (in the primary checkout) so it can never run beside another E2E run.
common_dir=$(git rev-parse --path-format=absolute --git-common-dir)
: "${common_dir:?git did not name the primary checkout, so the shared E2E lock cannot be held}"
e2e_lock="${common_dir:h}/.scratch/e2e.lock"
mkdir -p "${e2e_lock:h}"
until mkdir "$e2e_lock" 2>/dev/null; do
  echo "check: waiting for $e2e_lock"
  sleep 15
done
trap 'rmdir "$e2e_lock" 2>/dev/null' EXIT
RECORTIA_E2E_BINARY="$PWD/.build/dd/Build/Products/Debug/RecortiaE2E.app/Contents/MacOS/RecortiaE2E" \
  python3 scripts/test-e2e-isolation.py E2ELaunchGuardTests.test_built_binary_refuses_missing_or_malformed_requests
rmdir "$e2e_lock"
trap - EXIT

echo "check: all gates passed"
