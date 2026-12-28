#!/bin/zsh
# Prints the DEVELOPER_DIR of the installed Xcode whose version AND build equal
# stable_xcode_baseline in TOOLCHAIN.json. Runner images move Xcode paths, so CI selects by
# version and build, never by path. Every candidate is listed on stderr. They are read from each
# app's version.plist: starting every installed xcodebuild takes about 10 s on a hosted Mac.
# Usage: scripts/select-xcode.sh [applications-directory]   (default /Applications)
# Exit codes: 0 selected, 1 no candidate matches, 2 bad usage.
set -euo pipefail
cd "${0:A:h}/.."

if (( $# > 1 )) || [[ "${1:-}" == -* ]]; then
  echo "select-xcode: usage: scripts/select-xcode.sh [applications-directory]" >&2
  exit 2
fi
applications="${1:-/Applications}"

want_version=$(plutil -extract stable_xcode_baseline.version raw -expect string -o - TOOLCHAIN.json)
want_build=$(plutil -extract stable_xcode_baseline.build raw -expect string -o - TOOLCHAIN.json)

selected=""
available=()
for app in "$applications"/Xcode*.app(N/); do
  plist="$app/Contents/version.plist"
  if ! version=$(plutil -extract CFBundleShortVersionString raw -o - "$plist" 2>/dev/null) ||
    ! build=$(plutil -extract ProductBuildVersion raw -o - "$plist" 2>/dev/null); then
    print -u2 -r -- "$app: no version and build in $plist"
    continue
  fi
  print -u2 -r -- "$app: $version ($build)"
  available+=("$version ($build)")
  if [[ -z "$selected" && "$version" == "$want_version" && "$build" == "$want_build" ]]; then
    selected="$app"
  fi
done

if [[ -z "$selected" ]]; then
  print -u2 -r -- "select-xcode: no Xcode in $applications matches the stable baseline $want_version ($want_build) in TOOLCHAIN.json; available: ${(j:, :)available:-none}"
  exit 1
fi
print -u2 -r -- "select-xcode: selected $selected for $want_version ($want_build)"
print -r -- "$selected/Contents/Developer"
