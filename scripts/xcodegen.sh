#!/bin/zsh
# Runs the XcodeGen pinned in TOOLCHAIN.json: another release writes a different project.
# Usage: scripts/xcodegen.sh <xcodegen arguments...>   e.g. scripts/xcodegen.sh generate
set -euo pipefail
unpacked=$(mktemp -d "${TMPDIR:-/tmp}/recortia-xcodegen.XXXXXX")
trap 'rm -rf -- "$unpacked"' EXIT
xcodegen=$("${0:A:h}/pinned-tool.sh" xcodegen "$unpacked")
"$xcodegen" "$@"
