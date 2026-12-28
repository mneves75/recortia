#!/bin/zsh
# Every RecortiaKit test, built with -O: the imaging tests run about five times faster than in a
# debug build, and assertions stay on. The local gate and hosted CI both run this script.
# Usage: scripts/test-packages.sh   (one test while developing: `swift test --filter`, see AGENTS.md)
# Output: .build/dd-tests (build), .build/test-packages.log, .build/test-packages.xcresult
set -euo pipefail
cd "${0:A:h}/.."
(( $# == 0 )) || { echo "test-packages: scripts/test-packages.sh takes no arguments" >&2; exit 2 }

: "${DEVELOPER_DIR:=/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR
# xcodebuild hands the test process only TEST_RUNNER_ variables, without the prefix.
export TEST_RUNNER_RECORTIA_VISION_UNAVAILABLE=${RECORTIA_VISION_UNAVAILABLE:-}
# SpecTrace checks recorded runs of the Swift code against specs/tla with this.
tools=$(mktemp -d "${TMPDIR:-/tmp}/recortia-tests.XXXXXX")
trap 'rm -rf -- "$tools"' EXIT
everystate=$(scripts/pinned-tool.sh everystate "$tools")
export TEST_RUNNER_EVERYSTATE_BIN=$everystate
# Each of the four test processes runs as many tests at once as the Mac has cores. With many cores
# that starves the system's background queues: a 1 ms read waited 2 to 4 s for a thread. Half the
# cores per process leaves room. Small machines, hosted CI included, keep the default.
width=$(( $(sysctl -n hw.ncpu) / 2 ))
if (( width >= 4 )); then
  export TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=$width
fi

root=$PWD
log=$root/.build/test-packages.log
result=$root/.build/test-packages.xcresult
common=(
  -scheme RecortiaKit-Package -destination "platform=macOS,arch=$(uname -m)"
  -derivedDataPath "$root/.build/dd-tests"
)
mkdir -p .build
rm -rf "$result"
cd Packages/RecortiaKit

# Like the app build: a Package.resolved that disagrees with Package.swift fails.
if ! xcodebuild build-for-testing "${common[@]}" -onlyUsePackageVersionsFromResolvedFile \
  SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=singlefile \
  OTHER_SWIFT_FLAGS='$(inherited) -assert-config Debug' DEBUG_INFORMATION_FORMAT= \
  COMPILER_INDEX_STORE_ENABLE=NO CODE_SIGNING_ALLOWED=NO >"$log" 2>&1; then
  grep -aE "error:" "$log" | sort -u | head -30 >&2 || tail -30 "$log" >&2
  echo "test-packages: build failed (full log: $log)" >&2
  exit 1
fi
echo "test-packages: built in $SECONDS s"
SECONDS=0

if ! xcodebuild test-without-building "${common[@]}" -parallel-testing-enabled YES \
  -resultBundlePath "$result" >"$log" 2>&1; then
  # The log only names the failed tests; the result bundle says why each one failed.
  xcrun xcresulttool get test-results summary --path "$result" | python3 -c '
import json, sys

failures = json.load(sys.stdin)["testFailures"]
for failure in failures:
    print(failure["testIdentifierString"] + ": " + failure["failureText"])
sys.exit(not failures)
' >&2 || tail -20 "$log" >&2
  echo "test-packages: tests failed (full log: $log)" >&2
  exit 1
fi
echo "test-packages: tested in $SECONDS s"

# xcodebuild also succeeds when tests are missing or skipped, so every bundle must pass some.
xcrun xcresulttool get test-results tests --path "$result" | python3 -c '
import json, sys

def cases(node):
    own = 1 if node.get("nodeType") == "Test Case" and node.get("result") == "Passed" else 0
    return own + sum(map(cases, node.get("children", [])))

def bundles(node):
    if node.get("nodeType") == "Unit test bundle":
        yield node["name"], cases(node)
    for child in node.get("children", []):
        yield from bundles(child)

found = {}
for node in json.load(sys.stdin)["testNodes"]:
    for name, count in bundles(node):
        found[name] = found.get(name, 0) + count
expected = {"DomainTests", "FeaturesTests", "ImagingTests", "MacPlatformTests"}
missing = [name for name in sorted(expected) if not found.get(name)]
if missing:
    sys.exit("test-packages: no test passed in " + ", ".join(missing))
detail = ", ".join(f"{name} {count}" for name, count in sorted(found.items()))
print(f"test-packages: {sum(found.values())} tests passed ({detail})")
'
