#!/usr/bin/env python3
"""A gate must fail whenever anything it depends on is wrong, not only when a listed defect appears.

Each `Gate` below builds a fixture in which the real script passes. The tests then break one thing at
a time and require a failure:

- every external tool the passing run called, at every call: once it fails, once it answers nothing;
- every input the gate reads: changed, emptied, removed, and for bundles its mode or a link instead;
- every script a gate runs as a step.

What gets broken is discovered from the passing run and from the fixture, so a tool, a file or a step
added to a gate later is covered without an edit here. `IGNORED` and `HANDLED` name the few exceptions.
While you work on one script, `GATE=release.sh scripts/test-gate-faults.py` breaks only that one.
"""

import atexit
import collections
import copy
import functools
import hashlib
import json
import os
import pathlib
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
import zipfile
from collections.abc import Callable, Iterator
from concurrent.futures import ThreadPoolExecutor

ROOT = pathlib.Path(__file__).resolve().parent.parent
RECORD = json.loads((ROOT / "TOOLCHAIN.json").read_text())
STABLE = RECORD["stable_xcode_baseline"]
XCODE_VERSION = f"Xcode {STABLE['version']}\\nBuild version {STABLE['build']}\\n"
SWIFT_VERSION = f"Apple Swift version {RECORD['expected_bundled_swift_compiler_major_minor']}.0 (fixture)"
TEAM = "Q96FUTC5G8"
# Every magic number of a Mach-O or universal file (<mach-o/loader.h>, <mach-o/fat.h>).
MACH_O_MAGICS = ("feedface", "cefaedfe", "feedfacf", "cffaedfe", "cafebabe", "bebafeca", "cafebabf", "bfbafeca")

# Failing or silent, these decide nothing a gate reports: they clean up, wait, or print progress.
IGNORED = {"rm", "rmdir", "sleep", "kill", "basename", "dirname", "uname"}
# These answer nothing when they succeed, so silence says nothing is wrong.
SILENT_ON_SUCCESS = {
    "cat", "chmod", "cmp", "cp", "ditto", "ln", "mkdir", "mktemp", "mv", "python3", "tail", "tar", "touch", "curl",
    "hdiutil", "asc", "spctl", "tee", "codesign --verify", "codesign --sign", "xcrun stapler",
    "xcodebuild archive", "xcodebuild build", "xcodebuild build-for-testing", "xcodebuild test-without-building",
    "xcrun format", "git worktree", "git fetch", "git merge-base",
    "git status", "git --ignored",
}
# A failure here is expected and handled, and how.
HANDLED = {
    ("check.sh", "mkdir"): "it waits for the shared E2E lock and tries again",
    ("space-probe/run.sh", "cat"): "it only shows the result, which is judged from its file",
}

# A gate that runs one of these gets whatever is first on PATH. `xcrun` and `pinned-tool.sh` give the reviewed one.
UNPINNED = {"clang", "everystate", "swift", "swiftc", "xcodegen"}
TOOLS = (
    *UNPINNED, *"asc awk basename cat chmod cmp codesign cp curl cut dirname ditto find gh git grep head hdiutil kill ln ls mkdir "
    "mktemp mv od plutil python3 rm rmdir sed shasum sleep sort spctl sysctl tail tar tee touch tr uname xcodebuild "
    "xcrun".split(),
)
# Records each call as `<tool> <first word that names the operation>`, and breaks the one asked for. The
# calls of one pipeline start together, so each finds its number by its own line in the log.
SHIM = """#!/bin/sh
operation=''
for word in "$@"; do
  case "$word" in
    --verify|--sign|-dvv|--entitlements|--ignored|-cf|-xf|archive|build|stapler|format|worktree|fetch) ;;
    build-for-testing|test-without-building) ;;
    merge-base|ls-remote|describe|status) ;;
    *) continue ;;
  esac
  operation=" $word"
  break
done
call="{name}$operation"
echo "$call:$$" >> "$FAULT_LOG"
if [ "$FAULT_TOOL" = "$call" ]; then
  line=$(/usr/bin/grep -F -- "$call:" "$FAULT_LOG" | /usr/bin/grep -nxF -- "$call:$$" | /usr/bin/tail -1)
  if [ "${{line%%:*}}" = "$FAULT_CALL" ]; then
    [ "$FAULT_MODE" = silent ] && exit 0
    exit 3
  fi
fi
[ -x "$FAULT_BIN/{name}" ] && exec "$FAULT_BIN/{name}" "$@"
{otherwise}
"""


def write(path: pathlib.Path, content: str | bytes, mode: int = 0o644) -> pathlib.Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content.encode() if isinstance(content, str) else content)
    path.chmod(mode)
    return path


def mach_o(magic: str = "cffaedfe") -> bytes:
    return bytes.fromhex(magic) + b"\0" * 64 + b"Recortia production code\0"


@functools.cache
def shims() -> str:
    """A shim for every tool, shared by all fixtures: macOS takes its time with each new program."""
    directory = tempfile.TemporaryDirectory(prefix="recortia-shims.")
    atexit.register(directory.cleanup)
    for name in TOOLS:
        real = shutil.which(name, path="/usr/bin:/bin:/usr/sbin")
        otherwise = "exit 1" if name in UNPINNED else f'exec "{real}" "$@"' if real else ":"
        write(pathlib.Path(directory.name) / name, SHIM.format(name=name, otherwise=otherwise), 0o755)
    return directory.name


@functools.cache
def git() -> str:
    """The real git: /usr/bin/git only looks it up, and fails with the fixture's DEVELOPER_DIR."""
    return subprocess.run(["/usr/bin/xcrun", "--find", "git"], check=True, capture_output=True, text=True).stdout.strip()


class Fixture:
    """A directory with copies of real scripts, stand-in tools in `bin`, and a shim in front of each tool."""

    def __init__(self, base: pathlib.Path, *scripts: str) -> None:
        self.base = base.resolve()
        self.root = self.base / "repo"
        self.bin = self.base / "bin"
        self.bin.mkdir()
        (self.root / "scripts").mkdir(parents=True)
        for name in scripts:
            target = self.root / "scripts" / name
            target.parent.mkdir(exist_ok=True)
            shutil.copy(ROOT / "scripts" / name, target)
        self.arguments: list[str] = []
        self.environment: dict[str, str] = {}
        # Files the gate must judge; every path under them is broken in turn.
        self.inputs: list[pathlib.Path] = []
        # Scripts it runs, as stand-ins that succeed; each fails in turn.
        self.steps: list[pathlib.Path] = []
        self.tool("xcodebuild", f"printf '{XCODE_VERSION}'")
        self.tool("xcrun", f"echo '{SWIFT_VERSION}'")
        (self.bin / "python3").symlink_to(sys.executable)

    def tool(self, name: str, body: str) -> None:
        write(self.bin / name, f"#!/bin/sh\n{body}\n", 0o755)

    def step(self, path: pathlib.Path, exit_code: int = 0) -> None:
        shell, python = f"#!/bin/sh\nexit {exit_code}\n", f"#!{sys.executable}\nraise SystemExit({exit_code})\n"
        write(path, python if path.suffix == ".py" else shell, 0o755)
        self.steps.append(path)

    def run(self, tool: str = "", call: int = 0, mode: str = "fail") -> subprocess.CompletedProcess[str]:
        log = self.base / "calls"
        log.unlink(missing_ok=True)
        log.touch()
        interpreter = [sys.executable] if self.arguments[0].endswith(".py") else ["/bin/zsh"]
        command = [*interpreter, *self.arguments]
        # A session of its own, so that what a stuck script started ends with it.
        process = subprocess.Popen(
            command, cwd=self.root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True,
            env={
                "PATH": f"{shims()}:{self.bin}:/usr/bin:/bin", "FAULT_BIN": str(self.bin),
                "TMPDIR": str(self.base), "HOME": str(self.base),
                "RECORTIA_TOOLCHAIN_MODE": "stable", "DEVELOPER_DIR": "/fixture/Xcode.app/Contents/Developer",
                "FAULT_LOG": str(log), "FAULT_TOOL": tool, "FAULT_CALL": str(call), "FAULT_MODE": mode,
                **self.environment,
            })
        try:
            output, errors = process.communicate(timeout=60)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            output, errors = process.communicate()
            raise AssertionError(f"{command[1:]} did not end:\n{output[-400:]}{errors[-400:]}") from None
        return subprocess.CompletedProcess(command, process.returncode, output, errors)

    def calls(self) -> collections.Counter[str]:
        lines = (self.base / "calls").read_text().splitlines()
        return collections.Counter(line.rsplit(":", 1)[0] for line in lines)

    def twin(self, base: pathlib.Path) -> "Fixture":
        """A copy to break, for a fixture that takes a run of its script to build."""
        twin = copy.copy(self)
        twin.base = base.resolve() / "twin"
        shutil.copytree(self.base, twin.base, symlinks=True)
        twin.root, twin.bin = twin.base / "repo", twin.base / "bin"
        twin.inputs = [twin.base / path.relative_to(self.base) for path in self.inputs]
        return twin

    def state(self) -> dict[str, tuple[int, float, bytes | str]]:
        """Every tracked file of the fixture repository, to prove a check leaves it alone."""
        found: dict[str, tuple[int, float, bytes | str]] = {}
        for path in sorted(self.root.rglob("*")):
            relative = path.relative_to(self.root).as_posix()
            # hosted-status.py writes tests.json; that is its whole purpose.
            if relative.startswith((".build", ".git/", ".scratch")) or relative == "tests.json":
                continue
            if path.is_symlink():
                found[relative] = (0, 0, os.readlink(path))
            elif path.is_file():
                found[relative] = (path.stat().st_mode, path.stat().st_mtime, path.read_bytes())
        return found


# MARK: - Fixtures in which each gate passes


def release_binary(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "check-release-binary.sh")
    app = fixture.root / "Recortia.app"
    write(app / "Contents/MacOS/Recortia", mach_o(), 0o755)
    write(app / "Contents/Resources/LICENSE.txt", "license\n")
    fixture.arguments = ["scripts/check-release-binary.sh", str(app)]
    return fixture


def entitlements() -> dict:
    return {
        "com.apple.application-identifier": f"{TEAM}.dev.mvneves.Recortia",
        "com.apple.developer.team-identifier": TEAM,
        "keychain-access-groups": [f"{TEAM}.dev.mvneves.Recortia"],
    }


def release_entitlements(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "check-release-entitlements.py")
    plist = write(fixture.root / "entitlements.plist", plistlib.dumps(entitlements()))
    fixture.inputs = [plist]
    fixture.arguments = [
        "scripts/check-release-entitlements.py", str(plist), "--access-group", f"{TEAM}.dev.mvneves.Recortia"]
    return fixture


def updater_plist(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "check-updater-plist.py")
    for relative in ("RecortiaApp/Info.plist", "RecortiaApp/E2E/Info.plist"):
        fixture.inputs.append(write(fixture.root / relative, (ROOT / relative).read_bytes()))
    fixture.arguments = ["scripts/check-updater-plist.py"]
    return fixture


def deployment_target(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "check-deployment-target.py")
    for relative in (
        "TOOLCHAIN.json", "project.yml", "Recortia.xcodeproj/project.pbxproj", "Packages/RecortiaKit/Package.swift",
    ):
        fixture.inputs.append(write(fixture.root / relative, (ROOT / relative).read_bytes()))
    fixture.arguments = ["scripts/check-deployment-target.py", str(fixture.root)]
    return fixture


def doctor(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "doctor.sh")
    fixture.inputs = [write(fixture.root / "TOOLCHAIN.json", json.dumps(RECORD))]
    fixture.arguments = ["scripts/doctor.sh"]
    return fixture


def select_xcode(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "select-xcode.sh")
    write(fixture.root / "TOOLCHAIN.json", json.dumps(RECORD))
    plist = fixture.base / "Applications/Xcode.app/Contents/version.plist"
    fixture.inputs = [write(plist, plistlib.dumps(
        {"CFBundleShortVersionString": STABLE["version"], "ProductBuildVersion": STABLE["build"]}))]
    fixture.arguments = ["scripts/select-xcode.sh", str(fixture.base / "Applications")]
    return fixture


# In the shape `xcodegen dump --type parsed-json` prints, and with one more generated file than the project.
XCODEGEN_SPEC = {"name": "Recortia", "targets": {"App": {
    "info": {"path": "App/Info.plist"}, "entitlements": {"path": "App/App.entitlements"},
    "sources": [{"path": "App"}]}}}
XCODEGEN = f"""#!{sys.executable}
import json, pathlib, sys
if sys.argv[1] == "dump":
    pathlib.Path(sys.argv[-1]).write_text({json.dumps(json.dumps(XCODEGEN_SPEC))})
    sys.exit(0)
spec = pathlib.Path("project.yml").read_text()
for name in ("Recortia.xcodeproj/project.pbxproj", "Recortia.xcodeproj/xcshareddata/xcschemes/App.xcscheme",
             "App/Info.plist", "App/App.entitlements"):
    path = pathlib.Path(name)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(name + spec)
"""


def commit(fixture: Fixture) -> None:
    """Makes the fixture a repository, and gives it the real git."""
    for command in (
        ("init", "-q"), ("add", "-A"),
        ("-c", "user.name=Gate", "-c", "user.email=gate@example.invalid", "commit", "-qm", "fixture"),
    ):
        subprocess.run([git(), *command], cwd=fixture.root, check=True, capture_output=True,
                       env={"HOME": str(fixture.base), "PATH": "/usr/bin:/bin"})
    fixture.tool("git", f'exec "{git()}" "$@"')


def project_fresh(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "check-project-fresh.sh")
    write(fixture.root / "scripts/xcodegen.sh", XCODEGEN, 0o755)
    write(fixture.root / "project.yml", "name: Recortia\n")
    write(fixture.root / "App/main.swift", "print(1)\n")
    subprocess.run([str(fixture.root / "scripts/xcodegen.sh"), "generate"], cwd=fixture.root, check=True)
    fixture.inputs = [
        fixture.root / name for name in ("Recortia.xcodeproj", "App/Info.plist", "App/App.entitlements")]
    commit(fixture)
    fixture.arguments = ["scripts/check-project-fresh.sh"]
    return fixture


def stepped(base: pathlib.Path, script: str) -> Fixture:
    """`script` with a stand-in for every other script it runs, each of which succeeds."""
    fixture = Fixture(base, script)
    source = (ROOT / "scripts" / script).read_text()
    steps = sorted(set(re.findall(r"scripts/([\w-]+\.(?:sh|py))", re.sub(r"(?m)^\s*#.*$", "", source))) - {script})
    for step in steps:
        fixture.step(fixture.root / "scripts" / step)
    fixture.arguments = [f"scripts/{script}"]
    return fixture


def check(base: pathlib.Path) -> Fixture:
    fixture = stepped(base, "check.sh")
    fixture.tool("git", f"echo '{fixture.root}/.git'")
    return fixture


def release_build(base: pathlib.Path) -> Fixture:
    return stepped(base, "check-release-build.sh")


NOTICES = ("KeyboardShortcuts-LICENSE.txt", "Fosco-LICENSE.txt", "Sparkle-LICENSE.txt")
RELEASE_TOOLS = {
    # The export writes the app the way Xcode does; the archive needs only its package checkouts.
    "xcodebuild": """
case "$*" in
  -version) printf '{xcode}' ;;
  *-exportArchive*) mkdir -p "$BASE/out" && for a in "$@"; do [ "$previous" = -exportPath ] && {{ mkdir -p "$a" && cp -R "$BASE/app/Recortia.app" "$a/"; }}; previous=$a; done; echo EXPORTED ;;
  *) for a in "$@"; do [ "$previous" = -clonedSourcePackagesDirPath ] && {{ mkdir -p "$a" && cp -R "$BASE/checkouts" "$a/"; }}; previous=$a; done; echo ARCHIVED ;;
esac""",
    "codesign": """
case "$*" in
  *--entitlements*) cat "$BASE/entitlements.plist" ;;
  *-dvv*) printf 'flags=0x10000(runtime)\\nAuthority=Developer ID Application: Fixture ({team})\\nTeamIdentifier={team}\\n' >&2 ;;
esac""",
    "hdiutil": 'for last in "$@"; do :; done; printf image > "$last"',
    "asc": ":", "spctl": ":",
    "xcrun": "case \"$*\" in swift*) echo '{swift}' ;; esac",
    "git": """
case "$*" in
  "rev-parse HEAD") echo {commit} ;;
  "rev-parse --verify"*) echo {main} ;;
  ls-remote*) printf '{main}\\trefs/heads/main\\n' ;;
  show*) printf 'MARKETING_VERSION: 1.2.3\\nCURRENT_PROJECT_VERSION: 7\\n' ;;
  describe*) echo v1.2.3 ;;
  cat-file*) echo tag ;;
  worktree\\ add*) cp -R "$BASE/checkout" "$5" ;;
esac""",
}


def release(base: pathlib.Path) -> Fixture:
    """The whole release of a tag, to `release: complete`, with stand-ins for Apple's services."""
    fixture = Fixture(base, "release.sh", "doctor.sh")
    write(fixture.root / "TOOLCHAIN.json", json.dumps(RECORD))
    for name, body in RELEASE_TOOLS.items():
        fixture.tool(name, body.format(
            xcode=XCODE_VERSION, swift=SWIFT_VERSION, team=TEAM, commit="a" * 40, main="c" * 40)
            .replace("$BASE", str(fixture.base)))
    checkout = fixture.base / "checkout"
    # The real ones have fixtures of their own; `test-release-contract.py` runs them inside a release.
    for name in ("check.sh", "check-release-binary.sh", "check-updater-plist.py", "check-release-entitlements.py"):
        fixture.step(checkout / "scripts" / name)
    # The real one: only it can tell that codesign said nothing.
    shutil.copy(ROOT / "scripts/check-release-entitlements.py", checkout / "scripts")
    write(checkout / "LICENSE", "Recortia license\n")
    write(checkout / "RecortiaApp/E2E/Info.plist", (ROOT / "RecortiaApp/E2E/Info.plist").read_bytes())
    write(checkout / "Recortia.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved", json.dumps(
        {"pins": [{"identity": "sparkle", "location": "https://example.invalid", "state": {"revision": "e" * 40}}]}))
    app = fixture.base / "app/Recortia.app"
    info = plistlib.loads((ROOT / "RecortiaApp/Info.plist").read_bytes())
    info.update(CFBundleShortVersionString="1.2.3", CFBundleVersion="7")
    write(app / "Contents/Info.plist", plistlib.dumps(info))
    write(app / "Contents/embedded.provisionprofile", "profile")
    write(app / "Contents/MacOS/Recortia", mach_o(), 0o755)
    write(app / "Contents/Resources/Recortia-LICENSE.txt", "Recortia license\n")
    for notice in NOTICES:
        for place in (checkout / "RecortiaApp/Resources", app / "Contents/Resources"):
            write(place / notice, f"{notice}\n")
    write(fixture.base / "checkouts/KeyboardShortcuts/license", f"{NOTICES[0]}\n")
    write(fixture.base / "checkouts/Sparkle/LICENSE", f"{NOTICES[2]}\n")
    write(fixture.base / "entitlements.plist", plistlib.dumps(entitlements()))
    fixture.inputs = [app / "Contents/Resources", app / "Contents/embedded.provisionprofile"]
    fixture.arguments = ["scripts/release.sh"]
    return fixture


def pinned_tool(base: pathlib.Path) -> Fixture:
    """The archive is cached, and what the network serves for it is not the pinned one."""
    fixture = Fixture(base, "pinned-tool.sh")
    archive = fixture.base / "archive"
    with zipfile.ZipFile(archive, "w") as file:
        tool = zipfile.ZipInfo("everystate")
        tool.external_attr = 0o755 << 16
        file.writestr(tool, "#!/bin/sh\n")
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    pin = {"url": "https://example.invalid/everystate.zip", "sha256": digest, "binary": "everystate"}
    fixture.inputs = [
        write(fixture.root / "TOOLCHAIN.json", json.dumps({"everystate": pin})),
        write(fixture.root / ".build/tools" / digest, archive.read_bytes()),
    ]
    fixture.tool("curl", 'for word in "$@"; do [ "$previous" = -o ] && echo altered > "$word"; previous=$word; done')
    unpacked = fixture.base / "unpacked"
    unpacked.mkdir()
    fixture.arguments = ["scripts/pinned-tool.sh", "everystate", str(unpacked)]
    return fixture


def pinned_step(fixture: Fixture) -> pathlib.Path:
    """A stand-in for pinned-tool.sh that unpacks a program which succeeds."""
    program = write(fixture.base / "unpacked", "#!/bin/sh\n", 0o755)
    fixture.steps.append(write(fixture.root / "scripts/pinned-tool.sh", f"#!/bin/sh\necho '{program}'\n", 0o755))
    return program


def xcodegen(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "xcodegen.sh")
    fixture.steps.append(pinned_step(fixture))
    fixture.arguments = ["scripts/xcodegen.sh", "generate"]
    return fixture


TEST_BUNDLES = ("DomainTests", "FeaturesTests", "ImagingTests", "MacPlatformTests")


def test_packages(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "test-packages.sh")
    pinned_step(fixture)
    (fixture.root / "Packages/RecortiaKit").mkdir(parents=True)
    results = write(fixture.base / "results.json", json.dumps({"testNodes": [
        {"nodeType": "Unit test bundle", "name": name, "children": [{"nodeType": "Test Case", "result": "Passed"}]}
        for name in TEST_BUNDLES]}))
    fixture.inputs = [results]
    fixture.tool("xcrun", f"/bin/cat '{results}'")
    fixture.arguments = ["scripts/test-packages.sh"]
    return fixture


def script_tests(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "run-script-tests.py")
    for name in ("test-first.py", "test-second.py"):
        fixture.step(fixture.root / "scripts" / name)
    fixture.arguments = ["scripts/run-script-tests.py"]
    return fixture


def hosted_status(base: pathlib.Path) -> Fixture:
    fixture = Fixture(base, "hosted-status.py")
    fixture.tool("git", f"echo {'a' * 40}")
    fixture.tool("gh", """case "$2" in
  list) echo '[{"databaseId": 7, "workflowName": "CI"}]' ;;
  *) echo '{"conclusion": "success", "jobs": [], "status": "completed", "url": "https://example.invalid"}' ;;
esac""")
    fixture.arguments = ["scripts/hosted-status.py"]
    return fixture


def space_probe(base: pathlib.Path) -> Fixture:
    """`xcrun swiftc` writes stand-ins: a host that enters fullscreen, and a probe that reports one result."""
    fixture = Fixture(base, "space-probe/run.sh")
    result = write(fixture.base / "result.json", json.dumps({
        "variant": "overlay", "mode": "fresh", "hostFrontBefore": True, "hostEnteredFullScreen": True,
        "spaceChanges": 0}))
    fixture.inputs = [result]
    fixture.tool("xcrun", f"""case "$3" in
  host.swift) printf '#!/bin/sh\\n: > "$FULLSCREEN_FILE"\\nexec sleep 30\\n' > "$5" ;;
  *) echo '#!/bin/sh
for second in 1 2 3 4 5 6 7 8; do
  [ -f "$FULLSCREEN_FILE" ] && exec /bin/cat {result}
  sleep 1
done
exit 3' > "$5" ;;
esac
chmod +x "$5\"""")
    fixture.arguments = ["scripts/space-probe/run.sh", "fresh", "overlay"]
    return fixture


GATES: dict[str, Callable[[pathlib.Path], Fixture]] = {
    "check.sh": check, "check-release-build.sh": release_build, "check-release-binary.sh": release_binary,
    "check-release-entitlements.py": release_entitlements, "check-updater-plist.py": updater_plist,
    "check-deployment-target.py": deployment_target, "check-project-fresh.sh": project_fresh,
    "doctor.sh": doctor, "select-xcode.sh": select_xcode, "release.sh": release, "pinned-tool.sh": pinned_tool,
    "xcodegen.sh": xcodegen, "test-packages.sh": test_packages, "run-script-tests.py": script_tests,
    "hosted-status.py": hosted_status, "space-probe/run.sh": space_probe,
}
# Scripts without a fixture above, and what breaks their inputs instead.
ELSEWHERE = {
    "check-localization.py": "test-localization.py plants every kind of catalog defect",
    "verify-tla.py": "every spec names the defects it must catch, and test-pinned-tool.py breaks the checker's answer",
    "e2e.sh": "test_an_e2e_run_refuses_whatever_it_did_not_build, and test-doctor.py for its toolchain and report",
}


def built_e2e(base: pathlib.Path) -> Fixture:
    """An E2E build of a small repository, as `e2e.sh` leaves it."""
    fixture = Fixture(base, "e2e.sh", "doctor.sh")
    write(fixture.root / "TOOLCHAIN.json", json.dumps(RECORD))
    write(fixture.root / ".gitignore", ".build/\n.scratch/\n")
    write(fixture.root / "App/Views/Main.swift", "print(1)\n")
    commit(fixture)
    write(fixture.root / "App/New/Untracked.swift", "print(2)\n")
    fixture.tool("xcrun", f"case \"$*\" in swift*) echo '{SWIFT_VERSION}' ;; *) echo 27.0 ;; esac")
    products = fixture.root / ".build/dd/Build/Products/Debug"
    write(products / "RecortiaE2E.app/Contents/MacOS/RecortiaE2E", """#!/bin/sh
: > ../launched
printf '[{"passed":true,"screenshots":[]}]' > "$2/report.json"
""", 0o755)
    write(products / "RecortiaE2E.app/Contents/MacOS/RecortiaE2E.debug.dylib", mach_o(), 0o755)
    write(products / "RecortiaE2EForegroundHost.app/Contents/MacOS/RecortiaE2EForegroundHost", "#!/bin/sh\n", 0o755)
    write(products / "RecortiaE2EForegroundHost.app/Contents/Resources/Notes.txt", "notes\n")
    fixture.inputs = [
        products / "RecortiaE2E.app", products / "RecortiaE2EForegroundHost.app", fixture.root / "App"]
    fixture.arguments = ["scripts/e2e.sh", "--lang", "en"]
    return fixture


# MARK: - What can be wrong with an input


def plist_faults(value: object, path: tuple = ()) -> Iterator[tuple[str, Callable[[dict], None]]]:
    """Every value of a property list removed, changed, or with something added next to it."""
    def at(root: dict, keys: tuple) -> object:
        for key in keys:
            root = root[key]
        return root

    if isinstance(value, dict):
        yield f"{path}: another key", lambda root: at(root, path).__setitem__("com.example.added", True)
        for key, child in value.items():
            yield f"{path + (key,)}: removed", lambda root, key=key: at(root, path).__delitem__(key)
            yield from plist_faults(child, path + (key,))
    elif isinstance(value, list):
        yield f"{path}: one more", lambda root: at(root, path).append("com.example.added")
        for index, child in enumerate(value):
            yield from plist_faults(child, path + (index,))
    else:
        changed = not value if isinstance(value, bool) else f"{value}x" if isinstance(value, str) else value + 1
        yield f"{path}: {changed!r}", lambda root: at(root, path[:-1]).__setitem__(path[-1], changed)


class GateFaultTests(unittest.TestCase):
    def directory(self) -> pathlib.Path:
        directory = tempfile.TemporaryDirectory(prefix="recortia-gate.", ignore_cleanup_errors=True)
        self.addCleanup(directory.cleanup)
        return pathlib.Path(directory.name)

    def make(self, name: str) -> Fixture:
        return GATES[name](self.directory())

    def passing(self, name: str) -> tuple[Fixture, collections.Counter[str]]:
        fixture = self.make(name)
        before = fixture.state()
        result = fixture.run()
        self.assertEqual(0, result.returncode, f"{name} must pass its own fixture:\n{result.stdout}{result.stderr}")
        self.assertEqual(before, fixture.state(), f"{name} changed the tree it checks")
        return fixture, fixture.calls()

    def expect_failures(self, faults: list[tuple[str, Callable[[], subprocess.CompletedProcess[str]]]]) -> None:
        self.assertTrue(faults, "nothing was broken, so nothing was tested")
        faults = [fault for fault in faults if fault[0].startswith(os.environ.get("GATE", ""))]
        with ThreadPoolExecutor(8) as pool:
            outcomes = list(pool.map(lambda fault: (fault[0], fault[1]()), faults))
        passed = [f"{label}: {result.stdout[-160:].strip()}" for label, result in outcomes if result.returncode == 0]
        self.assertFalse(passed, "still passes with:\n  " + "\n  ".join(passed))

    def test_every_gate_has_a_fixture(self) -> None:
        folder = ROOT / "scripts"
        scripts = {path.relative_to(folder).as_posix() for path in folder.rglob("*") if path.suffix in (".sh", ".py")}
        tests = {name for name in scripts if name.startswith("test-") and name.endswith(".py")}
        self.assertEqual(scripts - tests, set(GATES) | set(ELSEWHERE), "add these to GATES, or remove them")

    def test_a_tool_that_fails_or_says_nothing_fails_the_gate(self) -> None:
        faults = []
        for name in GATES:
            _, calls = self.passing(name)
            for tool, count in calls.items():
                if tool.split()[0] in IGNORED or (name, tool) in HANDLED:
                    continue
                modes = ["fail"] if {tool, tool.split()[0]} & SILENT_ON_SUCCESS else ["fail", "silent"]
                for call in range(1, count + 1):
                    for mode in modes:
                        faults.append((f"{name}: {tool} call {call} {mode}",
                                       lambda name=name, tool=tool, call=call, mode=mode:
                                       self.make(name).run(tool, call, mode)))
        self.expect_failures(faults)

    def test_a_step_that_fails_fails_the_gate(self) -> None:
        faults = []
        for name in GATES:
            for index, step in enumerate(self.make(name).steps):
                def broken(name: str = name, index: int = index) -> subprocess.CompletedProcess[str]:
                    fixture = self.make(name)
                    fixture.step(fixture.steps[index], exit_code=3)
                    return fixture.run()
                faults.append((f"{name}: {step.name}", broken))
        self.expect_failures(faults)

    def test_a_marker_in_any_kind_of_binary_is_found(self) -> None:
        faults = []
        for magic in MACH_O_MAGICS:
            for place in ("Frameworks/A.framework/Versions/A/A", "PlugIns/A", "MacOS/Recortia.debug.dylib", "Resources/A"):
                def planted(magic: str = magic, place: str = place) -> subprocess.CompletedProcess[str]:
                    fixture = self.make("check-release-binary.sh")
                    write(pathlib.Path(fixture.arguments[1]) / "Contents" / place, mach_o(magic) + b"\0ChartFixture\0")
                    return fixture.run()
                faults.append((f"check-release-binary.sh: {magic} at {place}", planted))
        self.expect_failures(faults)

    def test_an_input_that_is_changed_or_missing_fails_the_gate(self) -> None:
        def change(path: pathlib.Path) -> None:
            path.write_bytes(path.read_bytes() + b"\nchanged\n")

        def empty(path: pathlib.Path) -> None:
            path.write_bytes(b"")

        def another(path: pathlib.Path) -> None:
            path.with_name("Added.txt").write_text("added")

        faults = []
        for name, breaks in {
            "check-project-fresh.sh": (change, empty, pathlib.Path.unlink, another),
            "release.sh": (change, empty, pathlib.Path.unlink),
            "check-release-entitlements.py": (empty, pathlib.Path.unlink),
            "check-updater-plist.py": (empty, pathlib.Path.unlink),
            "check-deployment-target.py": (empty, pathlib.Path.unlink),
            "doctor.sh": (empty, pathlib.Path.unlink),
            "select-xcode.sh": (empty, pathlib.Path.unlink),
            "pinned-tool.sh": (change, empty, pathlib.Path.unlink),
            "test-packages.sh": (empty, pathlib.Path.unlink),
            "space-probe/run.sh": (change, empty, pathlib.Path.unlink),
        }.items():
            fixture, _ = self.passing(name)
            files = [
                file.relative_to(fixture.base) for item in fixture.inputs
                for file in ([item] if item.is_file() else sorted(path for path in item.rglob("*") if path.is_file()))]
            for file in files:
                for fault in breaks:
                    if fault is another and ".xcodeproj" not in str(file):
                        continue  # a source folder may hold any file
                    if name == "release.sh" and file.name == "embedded.provisionprofile" and fault is not pathlib.Path.unlink:
                        continue  # codesign, a stand-in here, judges what the profile says
                    def broken(name: str = name, file: pathlib.Path = file, fault: Callable = fault):
                        fixture = self.make(name)
                        fault(fixture.base / file)
                        return fixture.run()
                    faults.append((f"{name}: {file} {fault.__name__}", broken))
        self.expect_failures(faults)

    def test_a_result_without_its_measurement_fails_the_gate(self) -> None:
        """A run that measured nothing, or something else, reports in the same shape."""
        edits: list[tuple[str, str, Callable[[dict], object]]] = []
        for index, bundle in enumerate(TEST_BUNDLES):
            edits.append(("test-packages.sh", f"no {bundle}", lambda result, index=index: result["testNodes"].pop(index)))
            for outcome in ("Failed", "Skipped", "Expected Failure"):
                edits.append(("test-packages.sh", f"{bundle}: {outcome}", lambda result, index=index, outcome=outcome:
                              result["testNodes"][index]["children"][0].update(result=outcome)))
        for field, value in json.loads(self.make("space-probe/run.sh").inputs[0].read_text()).items():
            wrong = not value if isinstance(value, bool) else "other"
            edits.append(("space-probe/run.sh", f"no {field}", lambda result, field=field: result.pop(field)))
            edits.append(("space-probe/run.sh", f"{field}: {wrong}", lambda result, field=field, wrong=wrong:
                          result.update({field: wrong})))
        faults = []
        for name, label, edit in edits:
            def broken(name: str = name, edit: Callable[[dict], object] = edit) -> subprocess.CompletedProcess[str]:
                fixture = self.make(name)
                result = json.loads(fixture.inputs[0].read_text())
                edit(result)
                fixture.inputs[0].write_text(json.dumps(result))
                return fixture.run()
            faults.append((f"{name}: {label}", broken))
        self.expect_failures(faults)

    def test_an_e2e_run_refuses_whatever_it_did_not_build(self) -> None:
        """`--no-build` runs only the bundles that the recorded build made from the source as it is now."""
        def change(path: pathlib.Path, base: pathlib.Path) -> None:
            path.write_bytes(path.read_bytes() + b"\n# changed\n")

        def remove(path: pathlib.Path, base: pathlib.Path) -> None:
            path.rename(base / "elsewhere")

        def link(path: pathlib.Path, base: pathlib.Path) -> None:
            remove(path, base)
            path.symlink_to(base / "elsewhere")

        def change_mode(path: pathlib.Path, base: pathlib.Path) -> None:
            path.chmod(path.stat().st_mode ^ 0o100)

        def add_file(path: pathlib.Path, base: pathlib.Path) -> None:
            write(path / "Added.swift", "added")

        built = built_e2e(self.directory())
        for arguments in (built.arguments, [*built.arguments, "--no-build"]):
            built.arguments = arguments
            result = built.run()
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            (built.base / "launched").unlink()
        faults = []
        for path in sorted({path for item in built.inputs for path in [item, *item.rglob("*")]}):
            edits = [change, change_mode] if path.is_file() else [add_file]
            if path.name == "Untracked.swift":
                edits.remove(change_mode)  # git has no earlier mode to compare, and the compiler ignores it
            for edit in [*edits, remove, link]:
                def broken(relative: pathlib.Path = path.relative_to(built.base), edit: Callable = edit):
                    twin = built.twin(self.directory())
                    edit(twin.base / relative, twin.base)
                    result = twin.run()
                    if (twin.base / "launched").exists():
                        result.returncode = 0
                    return result
                faults.append((f"e2e.sh: {path.relative_to(built.root)}: {edit.__name__}", broken))
            if not path.is_relative_to(built.root / ".build"):
                continue

            def hidden(relative: pathlib.Path = path.relative_to(built.base)):
                """The build is recorded through a link, and what the link leads to changes afterwards."""
                twin = built.twin(self.directory())
                link(twin.base / relative, twin.base)
                twin.arguments = built.arguments[:-1]
                recorded = twin.run()
                if recorded.returncode:
                    return recorded
                (twin.base / "launched").unlink()
                behind = twin.base / "elsewhere"
                change(next(file for file in [behind, *sorted(behind.rglob("*"))] if file.is_file()), twin.base)
                twin.arguments = built.arguments
                result = twin.run()
                if (twin.base / "launched").exists():
                    result.returncode = 0
                return result
            faults.append((f"e2e.sh: {path.relative_to(built.root)}: changed behind a link", hidden))
        self.expect_failures(faults)

    def test_every_value_of_a_reviewed_plist_counts(self) -> None:
        def updater(label: str) -> bool:
            return label.startswith("('SU")

        faults = []
        for name, index, counts in (
            ("check-release-entitlements.py", 0, lambda label: True), ("check-updater-plist.py", 0, updater),
        ):
            fixture, _ = self.passing(name)
            found = list(plist_faults(plistlib.loads(fixture.inputs[index].read_bytes())))
            for position, (label, _) in enumerate(found):
                if not counts(label):
                    continue
                def broken(name: str = name, index: int = index, position: int = position):
                    fixture = self.make(name)
                    plist = plistlib.loads(fixture.inputs[index].read_bytes())
                    list(plist_faults(plist))[position][1](plist)
                    fixture.inputs[index].write_bytes(plistlib.dumps(plist))
                    return fixture.run()
                faults.append((f"{name}: {label}", broken))
        self.expect_failures(faults)

    def test_every_recorded_version_counts(self) -> None:
        """Each number a gate compares, changed in the one place that states it."""
        faults = []
        for name, keys in {
            "doctor.sh": (
                ("required_stable_xcode_major",), ("expected_bundled_swift_compiler_major_minor",),
                ("allow_beta_toolchains_for_release",), ("stable_xcode_baseline", "version"),
                ("stable_xcode_baseline", "build"), ("stable_xcode_baseline", "release_channel")),
            "select-xcode.sh": (("stable_xcode_baseline", "version"), ("stable_xcode_baseline", "build")),
        }.items():
            for key in keys:
                def broken(name: str = name, key: tuple = key) -> subprocess.CompletedProcess[str]:
                    fixture = self.make(name)
                    record = json.loads(json.dumps(RECORD))
                    holder = record
                    for part in key[:-1]:
                        holder = holder[part]
                    old = holder[key[-1]]
                    holder[key[-1]] = (
                        not old if isinstance(old, bool) else old + 1 if isinstance(old, int)
                        else re.sub(r"\d", lambda digit: str((int(digit.group()) + 1) % 10), old, count=1) + (
                            "" if any(c.isdigit() for c in old) else "x"))
                    write(fixture.root / "TOOLCHAIN.json", json.dumps(record))
                    return fixture.run()
                faults.append((f"{name}: {key}", broken))
        target = RECORD["minimum_deployment_target"]
        spellings = re.compile(
            rf'(?<=minimum_deployment_target": "){re.escape(target)}|(?<=macOS: "){re.escape(target)}'
            rf'|(?<=MACOSX_DEPLOYMENT_TARGET: "){re.escape(target)}|(?<=MACOSX_DEPLOYMENT_TARGET = ){re.escape(target)}'
            rf"|(?<=\.macOS\(\.v){target.split('.')[0]}")
        fixture, _ = self.passing("check-deployment-target.py")
        for path in fixture.inputs:
            found = list(spellings.finditer(path.read_text()))
            self.assertTrue(found, f"no deployment target in {path.name}")
            for number in found:
                def broken(path: str = str(path.relative_to(fixture.root)), start: int = number.start()):
                    fixture = self.make("check-deployment-target.py")
                    text = (fixture.root / path).read_text()
                    write(fixture.root / path, text[:start] + "9" + text[start + 1:])
                    return fixture.run()
                faults.append((f"check-deployment-target.py: {path.name} at {number.start()}", broken))
        self.expect_failures(faults)

    def test_nothing_is_built_with_an_xcode_nobody_reviewed(self) -> None:
        """Every script that builds the app, with the real doctor.sh and another Xcode selected."""
        faults = []
        for path in sorted((ROOT / "scripts").glob("*.sh")):
            if not re.search(r"(?m)^\s*(if ! )?xcodebuild -project", path.read_text()):
                continue
            def broken(name: str = path.name) -> subprocess.CompletedProcess[str]:
                fixture = built_e2e(self.directory()) if name == "e2e.sh" else self.make(name)
                shutil.copy(ROOT / "scripts/doctor.sh", fixture.root / "scripts/doctor.sh")
                write(fixture.root / "TOOLCHAIN.json", json.dumps(RECORD))
                other = f"printf 'Xcode {STABLE['version']}\\nBuild version 1A1\\n'"
                fixture.tool("xcodebuild", f'[ "$1" = -version ] && {{ {other}; exit 0; }}\n: > ../built')
                result = fixture.run()
                if (fixture.base / "built").exists():
                    result.returncode = 0
                return result
            faults.append((f"{path.name}: another Xcode", broken))
        self.assertGreaterEqual(len(faults), 4)
        self.expect_failures(faults)

    def test_an_unknown_argument_stops_a_script_before_it_does_anything(self) -> None:
        """A misspelt option must not run something else: `release.sh --dryrun` once released."""
        forwards = {"xcodegen.sh": "passes its arguments to XcodeGen"}
        for path in sorted((ROOT / "scripts").iterdir()):
            is_test = path.name.startswith("test-") and path.suffix == ".py"
            if path.suffix not in (".sh", ".py") or is_test or path.name in forwards:
                continue
            with self.subTest(path.name):
                fixture = Fixture(self.directory(), *(
                    other.name for other in (ROOT / "scripts").iterdir()
                    if other.suffix in (".sh", ".py") and not other.name.startswith("test-")))
                write(fixture.root / "TOOLCHAIN.json", json.dumps(RECORD))
                fixture.arguments = [f"scripts/{path.name}", "--no-such-option"]
                result = fixture.run()
                self.assertNotEqual(0, result.returncode, result.stdout)
                self.assertEqual({}, dict(fixture.calls()), f"{path.name} ran tools before it refused")

    def test_no_script_or_workflow_names_an_installed_xcode(self) -> None:
        """Runner images rename Xcode, so only the default path and select-xcode.sh may be used."""
        allowed = "/Applications/Xcode.app/Contents/Developer"
        for path in [*(ROOT / "scripts").glob("*.sh"), *(ROOT / ".github").rglob("*.yml"), ROOT / "init.sh"]:
            named = set(re.findall(r"/Applications/Xcode[^\s\"'})]*", path.read_text())) - {allowed}
            self.assertEqual(set(), named, path.name)


if __name__ == "__main__":
    unittest.main()
