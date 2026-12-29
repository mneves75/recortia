#!/bin/zsh
# Builds the Developer ID app, notarizes and staples it, then builds, signs, notarizes, and staples
# the disk image from that app, from a reviewed tag, and writes a manifest that ties it to its source, gate result, toolchain, and dependencies (SPEC.md §12).
# Owner-only: needs the Developer ID identity, the "Recortia Developer ID" provisioning profile, and
# an `asc` notary profile.
# Usage: scripts/release.sh            release the tag at HEAD (v<MARKETING_VERSION>[-betaN])
#        scripts/release.sh --dry-run  untagged local build: no gate, no notarization
set -euo pipefail
cd "${0:A:h}/.."
root=$PWD

: "${DEVELOPER_DIR:=/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR
# Hosted CI points this at a compile cache; a signed build never reads one.
unset XCODE_XCCONFIG_FILE

# Anything but no argument or exactly --dry-run is refused: a misspelt dry run must never select
# the real release path.
dry_run=0
mode=release
if (( $# == 1 )) && [[ "$1" == "--dry-run" ]]; then
  dry_run=1
  mode=dry-run
elif (( $# != 0 )); then
  echo "release: usage: scripts/release.sh [--dry-run]" >&2
  exit 2
fi
echo "release: run mode $mode"

# Every exit after this point ends with one verdict, printed after
# cleanup: success only when the last step set `completed` and the checkout was removed.
src=""
completed=0
finish() {
  local exit_status=$?
  if [[ -n "$src" ]] && ! git -C "$root" worktree remove --force "$src"; then
    echo "release: cleanup failed: could not remove the checkout $src" >&2
    (( exit_status != 0 )) || exit_status=1
  fi
  (( exit_status != 0 || completed )) || exit_status=1
  if (( exit_status != 0 )); then
    echo "release: failed (exit $exit_status)" >&2
  else
    if (( dry_run )); then echo "release: dry run complete ($label, manifest $out/manifest.txt)"
    else echo "release: complete ($label, manifest $out/manifest.txt)"
    fi
  fi
  exit $exit_status
}
trap finish EXIT

# Development mode cannot qualify an archive, including a release-pipeline dry run.
scripts/doctor.sh --release
export RECORTIA_TOOLCHAIN_MODE=stable

# In an assignment of its own a failing git stops the script; inside the test it would read as clean.
changes=$(git status --porcelain)
if [[ -n "$changes" ]]; then
  echo "release: the working tree is dirty; release only a committed state" >&2
  exit 1
fi

source_commit=$(git rev-parse HEAD)
if [[ ! "$source_commit" =~ '^[0-9a-f]{40}$' ]]; then
  echo "release: git does not name the commit at HEAD" >&2
  exit 1
fi
echo "release: commit $source_commit"
version=$(git show "${source_commit}:project.yml" | sed -n 's/^ *MARKETING_VERSION: *//p')
build=$(git show "${source_commit}:project.yml" | sed -n 's/^ *CURRENT_PROJECT_VERSION: *//p')
if [[ ! "$version" =~ '^[0-9]+\.[0-9]+(\.[0-9]+)?$' || ! "$build" =~ '^[0-9]+$' ]]; then
  echo "release: unexpected version '$version' or build '$build' in project.yml" >&2
  exit 1
fi

tag=$(git describe --exact-match --tags "$source_commit" 2>/dev/null || true)
if (( ! dry_run )); then
  if [[ ! "$tag" =~ "^v${version//./\\.}(-beta[0-9]+)?$" ]]; then
    echo "release: HEAD must carry a reviewed tag v$version or v$version-betaN (found '${tag:-none}')" >&2
    exit 1
  fi
  # A release is cut only from reviewed main: an annotated tag on a commit that the remote's main
  # contains. The explicit refspec refreshes the fully qualified tracking ref, so neither a stale
  # tracking branch nor a local tag or branch named origin/main can answer for it.
  if [[ "$(git cat-file -t "refs/tags/$tag")" != tag ]]; then
    echo "release: $tag is a lightweight tag; tag the release with git tag -a" >&2
    exit 1
  fi
  # The remote must advertise refs/heads/main itself: when it is absent, fetch can fall back to
  # another advertised name. Ancestry is checked against that exact advertised commit, which the
  # refreshed tracking ref must also hold, so main moving in between refuses rather than races.
  main_commit=$(git ls-remote origin refs/heads/main | awk '$2 == "refs/heads/main" { print $1 }')
  if [[ ! "$main_commit" =~ '^[0-9a-f]{40}$' ]] ||
    ! git fetch --quiet origin "+refs/heads/main:refs/remotes/origin/main" ||
    [[ "$(git rev-parse --verify --quiet 'refs/remotes/origin/main^{commit}')" != "$main_commit" ]] ||
    ! git merge-base --is-ancestor "$source_commit" "$main_commit"; then
    echo "release: $tag is not on origin/main; merge the reviewed change before releasing it" >&2
    exit 1
  fi
  label=${tag#v}
else
  label="$version-dev-$(date -u +%Y%m%dT%H%M%SZ)-$$"
fi

out=$root/.build/release/$label
mkdir -p "$root/.build/release"
if ! mkdir "$out"; then
  echo "release: output directory already exists or cannot be reserved: $out; retained artifacts were not changed" >&2
  exit 1
fi

# Build from a fresh checkout of the selected commit with its own derived data and package checkouts, so nothing
# ignored or cached in the working tree can reach the signed binary.
src=$out/src
git worktree add --quiet --detach "$src" "$source_commit"

gate="skipped (dry run)"
if (( ! dry_run )); then
  echo "== gate"
  (cd "$src" && scripts/check.sh) > "$out/gate.log" 2>&1 ||
    { tail -20 "$out/gate.log" >&2; echo "release: the gate failed; see $out/gate.log" >&2; exit 1; }
  gate="passed (scripts/check.sh, log in gate.log)"
fi

echo "== archive $version ($build)"
xcodebuild -project "$src/Recortia.xcodeproj" -scheme Recortia -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$out/Recortia.xcarchive" \
  -derivedDataPath "$out/dd" -clonedSourcePackagesDirPath "$out/spm" \
  -onlyUsePackageVersionsFromResolvedFile archive | tail -2

cat > "$out/ExportOptions.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>teamID</key><string>Q96FUTC5G8</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>provisioningProfiles</key>
  <dict><key>dev.mvneves.Recortia</key><string>Recortia Developer ID</string></dict>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -archivePath "$out/Recortia.xcarchive" -exportPath "$out/export" \
  -exportOptionsPlist "$out/ExportOptions.plist" | tail -1
app="$out/export/Recortia.app"

# Whose signature it has to be. Without it, any signed file passes.
ours='anchor apple generic and certificate leaf[subject.OU] = "Q96FUTC5G8"'

echo "== verify the app"
codesign --verify --deep --strict --verbose=2 -R="$ours" "$app"
built_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
built_build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")
if [[ "$built_version" != "$version" || "$built_build" != "$build" ]]; then
  echo "release: built $built_version ($built_build) does not match project.yml $version ($build)" >&2
  exit 1
fi
# Parse the entitlement key itself; another matching string does not grant Keychain access.
entitlements="$out/entitlements.plist"
codesign -d --entitlements - --xml "$app" > "$entitlements" 2>/dev/null
python3 "$src/scripts/check-release-entitlements.py" "$entitlements" \
  --access-group Q96FUTC5G8.dev.mvneves.Recortia
if [[ ! -f "$app/Contents/embedded.provisionprofile" ]]; then
  echo "release: the provisioning profile is missing" >&2
  exit 1
fi
signature=$(codesign -dvv "$app" 2>&1)
if [[ "$signature" != *"flags=0x10000(runtime)"* ]]; then
  echo "release: Hardened Runtime is not enabled" >&2
  exit 1
fi
if [[ "$signature" != *"TeamIdentifier=Q96FUTC5G8"* || "$signature" != *"Authority=Developer ID Application:"* ]]; then
  echo "release: unexpected signing identity or team identifier" >&2
  exit 1
fi
"$src/scripts/check-release-binary.sh" "$app"
python3 "$src/scripts/check-updater-plist.py" --app-plist "$app/Contents/Info.plist"
notice="$src/RecortiaApp/Resources/KeyboardShortcuts-LICENSE.txt"
upstream_notice="$out/spm/checkouts/KeyboardShortcuts/license"
bundled_notice="$app/Contents/Resources/KeyboardShortcuts-LICENSE.txt"
if ! cmp -s "$notice" "$upstream_notice" || ! cmp -s "$notice" "$bundled_notice"; then
  echo "release: the bundled KeyboardShortcuts notice is missing or differs from the pinned package license" >&2
  exit 1
fi
if ! cmp -s "$src/LICENSE" "$app/Contents/Resources/Recortia-LICENSE.txt"; then
  echo "release: the bundled Recortia license is missing or differs from the reviewed source" >&2
  exit 1
fi
if ! cmp -s "$src/RecortiaApp/Resources/Fosco-LICENSE.txt" "$app/Contents/Resources/Fosco-LICENSE.txt"; then
  echo "release: the bundled Fosco notice is missing or differs from the reviewed source" >&2
  exit 1
fi
sparkle_notice="$src/RecortiaApp/Resources/Sparkle-LICENSE.txt"
if ! cmp -s "$sparkle_notice" "$out/spm/checkouts/Sparkle/LICENSE" \
  || ! cmp -s "$sparkle_notice" "$app/Contents/Resources/Sparkle-LICENSE.txt"; then
  echo "release: the bundled Sparkle notice is missing or differs from the pinned package license" >&2
  exit 1
fi

# Notarize and staple the app itself before it goes into the image, so a copy dragged out of the DMG
# still passes Gatekeeper offline. The DMG is notarized and stapled again below.
if (( ! dry_run )); then
  echo "== notarize the app"
  app_zip="$out/Recortia-$label-app.zip"
  ditto -c -k --keepParent "$app" "$app_zip"
  asc notarization submit --file "$app_zip" --wait --timeout 1h --output table
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  # Stapling adds a ticket to the bundle; the signature seal and Gatekeeper assessment must still hold.
  codesign --verify --deep --strict -R="$ours" "$app"
  spctl --assess --type execute --verbose=2 "$app"
fi

echo "== disk image"
staging="$out/dmg"
mkdir -p "$staging"
ditto "$app" "$staging/Recortia.app"
ln -s /Applications "$staging/Applications"
dmg="$out/Recortia-$label.dmg"
hdiutil create -volname "Recortia $label" -srcfolder "$staging" -fs HFS+ -format ULMO -ov "$dmg" >/dev/null
codesign --sign "Developer ID Application: Marcus Neves (Q96FUTC5G8)" --timestamp "$dmg"
codesign --verify --strict --verbose=2 -R="$ours" "$dmg"

if (( ! dry_run )); then
  echo "== notarize"
  asc notarization submit --file "$dmg" --wait --timeout 1h --output table
  # Apple's stapler, not `asc notarization staple`: stapling rewrites the file, which asc then
  # reports as an unverified change and fails the run.
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
fi

# Everything the manifest states is read before it is written: a failure inside `echo` is ignored.
sha256() {
  local sum
  sum=$(shasum -a 256 "$1")
  if [[ ! "${sum%% *}" =~ '^[0-9a-f]{64}$' ]]; then
    echo "release: no checksum for $1" >&2
    return 1
  fi
  print -r -- "${sum%% *}"
}
sha=$(sha256 "$dmg")
resolved="$src/Recortia.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
resolved_sha=$(sha256 "$resolved")
toolchain=$(xcodebuild -version)
if [[ "$toolchain" != Xcode* ]]; then
  echo "release: xcodebuild does not say which Xcode built this" >&2
  exit 1
fi
{
  echo "version: $version ($build)"
  echo "tag: ${tag:-none}"
  echo "commit: $source_commit"
  echo "gate: $gate"
  echo "package_resolved_sha256: $resolved_sha"
  echo "toolchain: ${toolchain//$'\n'/ }"
  echo "dependencies:"
  python3 - "$resolved" "$out/spm/checkouts" <<'PY'
import json, pathlib, sys
pins = json.load(open(sys.argv[1]))["pins"]
checkouts = pathlib.Path(sys.argv[2])
for pin in pins:
    state = pin["state"]
    license_files = sorted(checkouts.glob(f"{pin['identity']}/LICENSE*")) + sorted(checkouts.glob(f"{pin['identity']}/license*"))
    first = license_files[0].read_text(errors="replace").strip().splitlines()[0] if license_files else "unknown"
    print(f"  - {pin['identity']} {state.get('version', '-')} {state['revision'][:12]} {pin['location']} ({first})")
PY
  echo "notarized: $(( ! dry_run ))"
  echo "dmg: ${dmg:t}"
  echo "sha256: $sha"
} > "$out/manifest.txt"
cat "$out/manifest.txt"
completed=1
