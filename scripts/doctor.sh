#!/bin/zsh
# Stable baseline by default; RECORTIA_TOOLCHAIN_MODE=development selects the recorded RC (ADR-001).
# --release requires the stable baseline even when development mode is inherited.
# Exit codes: 0 ok, 1 mismatch or missing tool.
set -euo pipefail
cd "${0:A:h}/.."

: "${DEVELOPER_DIR:=/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR

toolchain_mode="${RECORTIA_TOOLCHAIN_MODE:-stable}"
if (( $# == 1 )) && [[ "$1" == "--release" ]]; then
  toolchain_mode=stable
elif (( $# != 0 )); then
  echo "doctor: usage: scripts/doctor.sh [--release]" >&2
  exit 1
fi
case "$toolchain_mode" in
  stable|development) ;;
  *) echo "doctor: unknown RECORTIA_TOOLCHAIN_MODE '$toolchain_mode' (use stable or development)" >&2; exit 1 ;;
esac

expected_output=$(python3 - "$toolchain_mode" <<'PY'
import json, sys

def validate_entry(entry, allowed_channels, major):
    if not isinstance(entry, dict):
        raise ValueError("toolchain entry must be an object")
    if entry.get("release_channel") not in allowed_channels:
        raise ValueError(f"channel {entry.get('release_channel')!r} is not allowed in {allowed_channels}")
    version = entry.get("version")
    build = entry.get("build")
    channel = entry.get("release_channel")
    for name, value in (("version", version), ("build", build), ("release_channel", channel)):
        if not isinstance(value, str) or not value or any(c.isspace() for c in value):
            raise ValueError(f"invalid toolchain {name}")
    if int(version.split(".")[0]) != major:
        raise ValueError("selected Xcode major differs from the reviewed baseline")
    return version, build, channel

try:
    record = json.load(open("TOOLCHAIN.json"))
    if record["allow_beta_toolchains_for_release"] is not False:
        raise ValueError("prerelease toolchains cannot qualify releases")
    major = record["required_stable_xcode_major"]
    swift = record["expected_bundled_swift_compiler_major_minor"]
    if not isinstance(swift, str) or not swift.replace(".", "", 1).isdigit() or swift.count(".") != 1:
        raise ValueError("invalid expected_bundled_swift_compiler_major_minor")
    print(swift)
    if sys.argv[1] == "stable":
        v, b, c = validate_entry(record["stable_xcode_baseline"], ("stable",), major)
        print(f"{v}|{b}|{c}|baseline")
        approved = record.get("owner_approved_release_toolchains", [])
        if not isinstance(approved, list):
            raise ValueError("owner_approved_release_toolchains must be a list")
        for extra in approved:
            if extra.get("approved_by") != "owner":
                raise ValueError("owner_approved_release_toolchains requires approved_by='owner'")
            ev, eb, ec = validate_entry(extra, ("stable", "release_candidate"), major)
            print(f"{ev}|{eb}|{ec}|owner_approved")
    else:
        selected = {
            "version": record["actual_xcode_version"],
            "build": record["actual_xcode_build"],
            "release_channel": record["actual_xcode_release_channel"],
        }
        v, b, c = validate_entry(selected, ("release_candidate",), major)
        print(f"{v}|{b}|{c}|baseline")
except (OSError, KeyError, TypeError, ValueError) as error:
    sys.exit(f"doctor: toolchain policy error: {error}")
PY
)
expected_lines=("${(@f)expected_output}")
expected_swift="${expected_lines[1]}"
baseline_label="stable baseline"
[[ "$toolchain_mode" == "development" ]] && baseline_label="recorded development toolchain"
xcode_output=$(xcodebuild -version)
actual_build=$(awk '/Build version/ {print $3}' <<< "$xcode_output")
actual_version=$(awk '/^Xcode/ {print $2}' <<< "$xcode_output")

first_parts=("${(@s:|:)expected_lines[2]}")
first_version="${first_parts[1]}"
first_build="${first_parts[2]}"
matched_channel=""
matched_origin=""
for line in "${expected_lines[@]:1}"; do
  parts=("${(@s:|:)line}")
  if [[ "$actual_version" == "${parts[1]}" && "$actual_build" == "${parts[2]}" ]]; then
    matched_channel="${parts[3]}"
    matched_origin="${parts[4]}"
    break
  fi
done

rc=0
if [[ -z "$matched_origin" ]]; then
  echo "doctor: Xcode $actual_version ($actual_build; $DEVELOPER_DIR) != $baseline_label $first_version ($first_build)" >&2
  echo "doctor: select the reviewed toolchain with DEVELOPER_DIR; RECORTIA_TOOLCHAIN_MODE=development permits only the recorded RC for development" >&2
  rc=1
elif [[ "$matched_origin" == "owner_approved" ]]; then
  echo "doctor: Xcode $actual_version ($actual_build) matches an owner-approved release toolchain ($matched_channel) in TOOLCHAIN.json"
else
  if [[ "$toolchain_mode" == "development" ]]; then
    echo "doctor: DEVELOPMENT Xcode $actual_version ($actual_build), $matched_channel; not release qualification"
  else
    echo "doctor: Xcode $actual_version ($actual_build) matches the stable baseline in TOOLCHAIN.json"
  fi
fi

swift_output=$(xcrun swift --version 2>&1)
swift_line="${swift_output%%$'\n'*}"
echo "doctor: $swift_line"
actual_swift=""
if [[ "$swift_output" =~ 'Swift version ([0-9]+)\.([0-9]+)' ]]; then
  actual_swift="${match[1]}.${match[2]}"
fi
if [[ "$actual_swift" != "$expected_swift" ]]; then
  echo "doctor: Swift compiler ${actual_swift:-unknown} != expected $expected_swift from TOOLCHAIN.json" >&2
  rc=1
fi
exit $rc
