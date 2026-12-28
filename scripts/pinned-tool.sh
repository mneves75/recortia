#!/bin/zsh
# Unpacks a tool pinned in TOOLCHAIN.json into <directory> and prints the path of its executable.
# The gate never runs a global copy: another release can give another result.
# The archive is cached under its sha256, and that sum is checked on every use, so what runs always
# comes from the pinned archive. The caller creates and deletes the directory.
# Usage: scripts/pinned-tool.sh <xcodegen|everystate> <directory>
set -euo pipefail
root="${0:A:h:h}"
if (( $# != 2 )) || [[ ! -d "$2" ]]; then
  echo "pinned-tool: usage: scripts/pinned-tool.sh <xcodegen|everystate> <directory>" >&2
  exit 2
fi
name="$1"
directory="${2:A}"

pin() {
  plutil -extract "$name.$1" raw -expect string -o - "$root/TOOLCHAIN.json" 2>/dev/null ||
    { echo "pinned-tool: TOOLCHAIN.json has no $name.$1" >&2; exit 1 }
}
url=$(pin url)
sha256=$(pin sha256)
binary=$(pin binary)
if [[ "$url" != https://* || ! "$sha256" =~ '^[0-9a-f]{64}$' ]]; then
  echo "pinned-tool: the $name pin needs an https url and a lowercase sha256" >&2
  exit 1
fi

archive="$directory/.archive"
cached="$root/.build/tools/$sha256"
verified() { [[ "$(shasum -a 256 < "$archive")" == "$sha256  -" ]] }
if ! cp -- "$cached" "$archive" 2>/dev/null || ! verified; then
  echo "pinned-tool: fetching $url" >&2
  curl -q -fsSL --proto '=https' --retry 3 -o "$archive" -- "$url"
  if ! verified; then
    echo "pinned-tool: $url does not match its sha256 in TOOLCHAIN.json" >&2
    exit 1
  fi
  # Renamed into place, so a run beside this one never reads half a file.
  mkdir -p "${cached:h}"
  cp -- "$archive" "$cached.$$"
  mv -f -- "$cached.$$" "$cached"
fi
tar -xf "$archive" -C "$directory"
if [[ ! -f "$directory/$binary" || ! -x "$directory/$binary" ]]; then
  echo "pinned-tool: the $name archive has no executable $binary" >&2
  exit 1
fi
print -r -- "$directory/$binary"
