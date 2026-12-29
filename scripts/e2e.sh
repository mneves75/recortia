#!/bin/zsh
# End-to-end scenario run (RecortiaApp/E2E): builds Debug, runs the app binary with
# `-RecortiaE2E <dir>` per language, and prints each report. Synthetic inputs only: no screen
# capture, TCC prompt, general clipboard, or user settings are touched.
# Usage: scripts/e2e.sh [--lang en|pt-BR|all] [--only id,id] [--unsigned] [--no-build]
# Output: .scratch/e2e/<timestamp>-<pid>/<lang>/{report.json,report.md,provenance.json,NN-*.png}
# Exit: 0 when every scenario passed in every language; 1 on a failed scenario, crash, missing
# report, or timeout; 2 on bad arguments or a failed build.
set -euo pipefail
# zsh lowers the priority of background jobs, which starves the app on a busy Mac.
setopt no_bg_nice
cd "${0:A:h}/.."

: "${DEVELOPER_DIR:=/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR

lang=all
only=""
build=1
sign_args=()
timeout_seconds=${E2E_TIMEOUT:-3600}
idle_timeout=${E2E_IDLE_TIMEOUT:-180}
while (( $# > 0 )); do
  case "$1" in
    --lang) lang="${2:-}"; shift 2 ;;
    --only) only="${2:-}"; shift 2 ;;
    --unsigned) sign_args=(CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=-); shift ;;
    --no-build) build=0; shift ;;
    *) echo "e2e: unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$lang" in
  en) languages=(en) ;;
  pt-BR) languages=(pt-BR) ;;
  all) languages=(en pt-BR) ;;
  *) echo "e2e: --lang must be en, pt-BR, or all" >&2; exit 2 ;;
esac

echo "e2e: commit $(git rev-parse HEAD) lang $lang only ${only:--}"
scripts/doctor.sh
toolchain_mode="${RECORTIA_TOOLCHAIN_MODE:-stable}"
xcode_version=$(xcodebuild -version)
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
sdk_build_version=$(xcrun --sdk macosx --show-sdk-build-version)
derived=.build/dd
provenance="$derived-e2e-provenance.json"
source_provenance() {
python3 - "$(git rev-parse HEAD)" "$toolchain_mode" "$DEVELOPER_DIR" "$xcode_version" "$sdk_version" "$sdk_build_version" <<'PY'
import hashlib, json, os, pathlib, subprocess, sys
record = dict(zip(("git_sha", "toolchain_mode", "developer_dir", "xcode_version", "sdk_version", "sdk_build_version"), sys.argv[1:]))
fingerprint = hashlib.sha256()
for arguments in (("status", "--porcelain=v1", "--untracked-files=all"), ("diff", "HEAD", "--binary")):
    fingerprint.update(subprocess.check_output(["git", *arguments]))
    fingerprint.update(b"\0")
# Git's NUL-separated names preserve spaces, newlines and non-UTF-8 path bytes.
# Hash symlink text rather than following links outside the working tree.
untracked = subprocess.check_output(["git", "ls-files", "--others", "--exclude-standard", "-z"])
for name in sorted(filter(None, untracked.split(b"\0"))):
    fingerprint.update(b"untracked\0" + len(name).to_bytes(8, "big") + name)
    path = pathlib.Path(os.fsdecode(name))
    if path.is_symlink():
        target = os.fsencode(os.readlink(path))
        fingerprint.update(b"symlink\0" + len(target).to_bytes(8, "big") + target)
    else:
        fingerprint.update(b"file\0" + path.stat().st_size.to_bytes(8, "big"))
        with path.open("rb") as contents:
            while chunk := contents.read(64 * 1024):
                fingerprint.update(chunk)
record["working_tree_fingerprint"] = fingerprint.hexdigest()
print(json.dumps(record, sort_keys=True))
PY
}
current_provenance=$(source_provenance)
bundle="$derived/Build/Products/Debug/RecortiaE2E.app"
app="$bundle/Contents/MacOS/RecortiaE2E"
# E2EForegroundFixture launches this sibling helper for the native focus checks.
helper_bundle="$derived/Build/Products/Debug/RecortiaE2EForegroundHost.app"
mkdir -p .build
if (( build )); then
  # A failed rebuild must not leave a previous build's qualification attached to partial output.
  rm -f "$provenance"
  echo "== build Debug"
  if ! xcodebuild -project Recortia.xcodeproj -scheme RecortiaE2E -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath "$derived" -onlyUsePackageVersionsFromResolvedFile \
    "${sign_args[@]}" build >"$derived-e2e-build.log" 2>&1; then
    grep -a -m 30 'error:' "$derived-e2e-build.log" >&2 || tail -30 "$derived-e2e-build.log" >&2
    echo "e2e: build failed (full log: $derived-e2e-build.log)" >&2
    exit 2
  fi
  # An edit or commit during the build would bind this evidence to sources it did not compile.
  if [[ "$(source_provenance)" != "$current_provenance" ]]; then
    echo "e2e: the source changed during the build; rerun on a quiet working tree" >&2
    exit 2
  fi
fi
[[ -x "$app" ]] || { echo "e2e: $app not found; build first" >&2; exit 2; }
# Bind the qualification to both entire built bundles, even when another script rebuilt one.
if ! current_provenance=$(python3 - "$current_provenance" "$bundle" "$helper_bundle" <<'PY'
import hashlib, json, os, pathlib, stat, sys
record = json.loads(sys.argv[1])
def bundle_sha256(bundle, executable):
    # The fixture launches this file: it must be a regular executable, not a link or plain data.
    program = bundle / "Contents/MacOS" / executable
    # A link anywhere on the path would put the launched bytes outside the bundle walk below.
    linked = [part for part in (program, *program.parents) if part != pathlib.Path(".") and part.is_symlink()]
    if linked:
        sys.exit(f"e2e: {linked[-1]} is a symbolic link on the path to {program}")
    if not program.is_file() or not os.access(program, os.X_OK):
        sys.exit(f"e2e: {program} is not a regular executable file")
    if bundle.is_symlink() or not bundle.is_dir():
        sys.exit(f"e2e: expected a regular app bundle directory at {bundle}")
    def walk_error(error):
        raise error
    entries = []
    for directory, directories, files in os.walk(bundle, followlinks=False, onerror=walk_error):
        for name in directories + files:
            path = pathlib.Path(directory) / name
            if path.is_symlink() or path.is_file():
                entries.append(path)
    fingerprint = hashlib.sha256()
    for path in sorted(entries, key=lambda path: os.fsencode(path.relative_to(bundle))):
        name = os.fsencode(path.relative_to(bundle))
        fingerprint.update(len(name).to_bytes(8, "big") + name)
        if path.is_symlink():
            # What a link outside the bundle leads to can change without changing the fingerprint.
            if not path.resolve().is_relative_to(bundle.resolve()):
                sys.exit(f"e2e: {path} is a link that leads out of the bundle")
            target = os.fsencode(os.readlink(path))
            fingerprint.update(b"symlink\0" + len(target).to_bytes(8, "big") + target)
        else:
            # The mode counts: the same bytes without execute permission do not launch.
            mode = stat.S_IMODE(path.stat().st_mode)
            fingerprint.update(b"file\0" + path.stat().st_size.to_bytes(8, "big") + mode.to_bytes(2, "big"))
            with path.open("rb") as contents:
                while chunk := contents.read(64 * 1024):
                    fingerprint.update(chunk)
    return fingerprint.hexdigest()
record["app_bundle_sha256"] = bundle_sha256(pathlib.Path(sys.argv[2]), "RecortiaE2E")
record["foreground_host_bundle_sha256"] = bundle_sha256(pathlib.Path(sys.argv[3]), "RecortiaE2EForegroundHost")
print(json.dumps(record, sort_keys=True))
PY
); then
  echo "e2e: could not fingerprint the app and foreground helper bundles for build provenance; rebuild with the selected toolchain" >&2
  exit 2
fi
if (( build )); then
  print -r -- "$current_provenance" > "$provenance"
elif [[ ! -f "$provenance" ]] || [[ "$(cat "$provenance")" != "$current_provenance" ]]; then
  echo "e2e: missing or mismatched build provenance at $provenance; rebuild with the selected toolchain" >&2
  exit 2
fi

run_root="$PWD/.scratch/e2e/$(date +%Y%m%d-%H%M%S)-$$"
rc=0
for language in $languages; do
  out="$run_root/$language"
  mkdir -p "$out"
  cp "$provenance" "$out/provenance.json"
  echo "== run $language → $out"
  args=(-RecortiaE2E "$out" -AppleLanguages "($language)" -AppleLocale "${language/-/_}")
  [[ -n "$only" ]] && args+=(-RecortiaE2EOnly "$only")
  set +e
  "$app" "${args[@]}" 2>"$out/runner.log" &
  pid=$!
  # Watchdog: a hang is "no progress", not "long run". The guard watches the runner log for
  # silence, so slow scenarios that still pass can finish, and keeps a much larger absolute ceiling.
  (
    # Stop the whole process tree: a grandchild that survives keeps the job zsh waits on.
    stop_tree() {
      local signal=$1 root=$2 level pids next
      pids=($root)
      for level in 1 2 3; do
        next=()
        for pids_item in $pids; do
          next+=($(pgrep -P $pids_item 2>/dev/null))
        done
        (( ${#next} )) || break
        kill -$signal $next 2>/dev/null
        pids=($next)
      done
      kill -$signal $root 2>/dev/null
    }
    last_size=-1
    idle=0
    elapsed=0
    while kill -0 "$pid" 2>/dev/null; do
      sleep 1
      elapsed=$(( elapsed + 1 ))
      size=$(wc -c <"$out/runner.log" 2>/dev/null || print 0)
      if [[ "$size" == "$last_size" ]]; then
        idle=$(( idle + 1 ))
      else
        idle=0
        last_size=$size
      fi
      if (( idle >= idle_timeout )) || (( elapsed >= timeout_seconds )); then
        if (( idle >= idle_timeout )); then
          print -u2 "e2e[$language]: no runner output for ${idle}s; stopping this run as a hang"
        else
          print -u2 "e2e[$language]: reached the ${timeout_seconds}s ceiling; stopping this run"
        fi
        # Children first: TERM to the parent alone orphans its helpers, and zsh's `wait` then
        # blocks until the whole job (including the orphans) exits.
        stop_tree TERM "$pid"
        ( sleep 3; stop_tree KILL "$pid" ) &
        break
      fi
    done
  ) &
  watchdog=$!
  wait "$pid"
  exit_code=$?
  kill "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  set -e
  cat "$out/runner.log"
  if [[ ! -f "$out/report.json" ]]; then
    echo "e2e[$language]: no report (exit $exit_code: crash or stopped after ${timeout_seconds}s ceiling, ${idle_timeout}s silence)" >&2
    rc=1
    continue
  fi
  summary=$(python3 - "$out/report.json" <<'PY'
import json, sys
results = json.load(open(sys.argv[1]))
passed = sum(r["passed"] for r in results)
shots = sum(len(r["screenshots"]) for r in results)
print(f"{passed}/{len(results)} scenarios passed, {shots} screenshots")
for r in results:
    if not r["passed"]:
        bad = [a for a in r["assertions"] if not a["passed"]]
        print(f"  FAIL {r['id']}: " + "; ".join(f"{a['name']} ({a['detail']})" for a in bad[:3]))
sys.exit(0 if results and passed == len(results) else 1)
PY
  ) || rc=1
  echo "e2e[$language]: $summary (exit $exit_code)"
  (( exit_code == 0 )) || rc=1
done
echo "e2e: output in $run_root"
exit $rc
