#!/usr/bin/env python3
"""Run the toolchain doctor through its real entry point with deterministic tool failures."""

import json
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
# One source for the reviewed pins: the real record. A copied literal here rots into a false
# failure the moment the toolchain is re-observed.
RECORD = json.loads((ROOT / "TOOLCHAIN.json").read_text())
STABLE_VERSION = RECORD["stable_xcode_baseline"]["version"]
STABLE_BUILD = RECORD["stable_xcode_baseline"]["build"]
SWIFT_MAJOR_MINOR = RECORD["expected_bundled_swift_compiler_major_minor"]
# A compiler banner in the shape `xcrun swift --version` prints, carrying the reviewed major.minor.
SWIFT_BANNER = f"swift-driver version: 1.0 Apple Swift version {SWIFT_MAJOR_MINOR}.9 (fixture)"
# The record names a release candidate only while one is installed. Otherwise the development
# controls use a candidate derived from the stable pin, so it can never equal that pin.
if RECORD["actual_xcode_release_channel"] == "release_candidate":
    DEVELOPMENT_VERSION = RECORD["actual_xcode_version"]
    DEVELOPMENT_BUILD = RECORD["actual_xcode_build"]
else:
    DEVELOPMENT_VERSION = STABLE_VERSION
    DEVELOPMENT_BUILD = STABLE_BUILD + "rc"
FIXTURE_RECORD = dict(
    RECORD, actual_xcode_version=DEVELOPMENT_VERSION, actual_xcode_build=DEVELOPMENT_BUILD,
    actual_xcode_release_channel="release_candidate",
)


class E2EToolchainTests(unittest.TestCase):
    def setUp(self) -> None:
        scratch = ROOT / ".scratch"
        scratch.mkdir(exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=scratch)
        self.addCleanup(temporary.cleanup)
        self.root = pathlib.Path(temporary.name)
        (self.root / "scripts").mkdir()
        for name in ("e2e.sh", "doctor.sh"):
            shutil.copy(ROOT / "scripts" / name, self.root / "scripts" / name)
        (self.root / "TOOLCHAIN.json").write_text(json.dumps(FIXTURE_RECORD))
        self.bin = self.root / "bin"
        self.bin.mkdir()
        (self.bin / "python3").symlink_to(sys.executable)
        # One run of e2e.sh calls these two about 15 times. They are plain sh: a Python start per call
        # used up the 15 s limit on a busy Mac.
        self.tool("xcrun", '''#!/bin/sh
case "$*" in
  "--sdk macosx --show-sdk-version") cat .fixture-sdk-version ;;
  "--sdk macosx --show-sdk-build-version") cat .fixture-sdk-build ;;
  "swift --version") cat .fixture-swift ;;
  *) echo "unexpected xcrun arguments: $*" >&2; exit 1 ;;
esac
''')
        (self.root / ".fixture-swift").write_text(SWIFT_BANNER + "\n")
        (self.root / ".fixture-sdk-version").write_text("27.0\n")
        (self.root / ".fixture-sdk-build").write_text("27A123\n")
        self.set_untracked()
        self.tool("git", '''#!/bin/sh
case "$*" in
  "rev-parse HEAD") cat .fixture-sha ;;
  "status --porcelain=v1 --untracked-files=all")
    cmp -s Tracked.swift .fixture-original || echo " M Tracked.swift"
    cat .fixture-untracked-status ;;
  "diff HEAD --binary")
    diff -u -L a/Tracked.swift -L b/Tracked.swift .fixture-original Tracked.swift
    [ $? -lt 2 ] ;;
  "ls-files --others --exclude-standard -z") cat .fixture-untracked ;;
  *) echo "unexpected git arguments: $*" >&2; exit 1 ;;
esac
''')
        (self.root / ".fixture-sha").write_text("a" * 40 + "\n")
        for name in ("Tracked.swift", ".fixture-original"):
            (self.root / name).write_text("let value = 1\n")
        app = self.root / ".build/dd/Build/Products/Debug/RecortiaE2E.app/Contents/MacOS/RecortiaE2E"
        app.parent.mkdir(parents=True)
        app.write_text('#!/bin/sh\ntouch launch-reached\nprintf \'[{"passed":true,"screenshots":[]}]\' > "$2/report.json"\n')
        app.chmod(0o755)
        helper = self.root / ".build/dd/Build/Products/Debug/RecortiaE2EForegroundHost.app/Contents/MacOS/RecortiaE2EForegroundHost"
        helper.parent.mkdir(parents=True)
        helper.write_text("#!/bin/sh\n# foreground helper fixture\n")
        helper.chmod(0o755)

    def set_untracked(self, *names: str) -> None:
        (self.root / ".fixture-untracked").write_text("".join(f"{name}\0" for name in names))
        (self.root / ".fixture-untracked-status").write_text("".join(f"?? {name}\n" for name in names))

    def tool(self, name: str, source: str) -> None:
        executable = self.bin / name
        executable.write_text(source)
        executable.chmod(0o755)

    def run_e2e(self, *arguments: str, version: str = STABLE_VERSION, build: str = STABLE_BUILD,
                mode: str = "stable", during_build: str = "", timeout: str = "1",
                idle_timeout: str = "180") -> subprocess.CompletedProcess[str]:
        self.tool("xcodebuild", "#!/bin/sh\n"
                  f"if [ \"$1\" = -version ]; then printf 'Xcode {version}\\nBuild version {build}\\n'; "
                  f"else touch build-reached; {during_build} fi\n")
        return subprocess.run(
            ["/bin/zsh", str(self.root / "scripts/e2e.sh"), "--lang", "en", *arguments],
            cwd=self.root, capture_output=True, text=True, timeout=15,
            env={"PATH": f"{self.bin}:/usr/bin:/bin", "RECORTIA_TOOLCHAIN_MODE": mode,
                 "DEVELOPER_DIR": "/fixture/Xcode/Contents/Developer", "E2E_TIMEOUT": timeout,
                 "E2E_IDLE_TIMEOUT": idle_timeout},
        )

    def test_silent_runner_is_stopped_as_a_hang_not_as_a_long_run(self) -> None:
        # A hang is silence, not elapsed time. Raising the wall-clock ceiling must not remove the
        # ability to stop a run that stopped making progress.
        app = self.root / ".build/dd/Build/Products/Debug/RecortiaE2E.app/Contents/MacOS/RecortiaE2E"
        app.write_text("#!/bin/sh\ntouch launch-reached\nsleep 40\n")
        app.chmod(0o755)
        result = self.run_e2e(timeout="3600", idle_timeout="1")
        self.assertNotEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("no runner output for", result.stderr)
        self.assertTrue((self.root / "launch-reached").exists(), "the run must have started")

    def test_unreviewed_toolchain_never_builds_or_launches(self) -> None:
        result = self.run_e2e(version="27.9", build="unreviewed")
        self.assertNotEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertFalse((self.root / "build-reached").exists())
        self.assertFalse((self.root / "launch-reached").exists())

    def test_source_edit_during_build_is_refused(self) -> None:
        result = self.run_e2e(during_build="echo 'let value = 2' > Tracked.swift;")
        self.assertEqual(2, result.returncode, result.stdout + result.stderr)
        self.assertIn("changed during the build", result.stderr)
        self.assertFalse((self.root / "launch-reached").exists())
        self.assertFalse((self.root / ".build/dd-e2e-provenance.json").exists())

    def test_build_records_provenance_and_matching_no_build_reuses_it(self) -> None:
        result = self.run_e2e()
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        provenance = self.root / ".build/dd-e2e-provenance.json"
        self.assertTrue(provenance.exists(), "successful builds need provenance next to derived data")
        record = json.loads(provenance.read_text())
        self.assertEqual("stable", record["toolchain_mode"])
        self.assertEqual("a" * 40, record["git_sha"])
        self.assertIn(STABLE_BUILD, record["xcode_version"])
        self.assertEqual("27.0", record.get("sdk_version"))
        self.assertEqual("27A123", record.get("sdk_build_version"))
        self.assertRegex(record.get("app_bundle_sha256", ""), r"^[0-9a-f]{64}$")
        runs = list((self.root / ".scratch/e2e").glob("*/en/provenance.json"))
        self.assertEqual(1, len(runs))
        self.assertEqual(record, json.loads(runs[0].read_text()))
        reused = self.run_e2e("--no-build")
        self.assertEqual(0, reused.returncode, reused.stdout + reused.stderr)

    def test_no_build_rejects_different_toolchain_or_source(self) -> None:
        self.assertEqual(0, self.run_e2e().returncode)
        (self.root / "launch-reached").unlink()
        changed = self.run_e2e("--no-build", version=DEVELOPMENT_VERSION, build=DEVELOPMENT_BUILD,
                               mode="development")
        self.assertNotEqual(0, changed.returncode)
        self.assertFalse((self.root / "launch-reached").exists())
        (self.root / ".fixture-sha").write_text("b" * 40 + "\n")
        changed = self.run_e2e("--no-build")
        self.assertNotEqual(0, changed.returncode)
        self.assertFalse((self.root / "launch-reached").exists())

    def test_no_build_rejects_tracked_edits_before_build_or_launch(self) -> None:
        initial = self.run_e2e()
        self.assertEqual(0, initial.returncode, initial.stdout + initial.stderr)
        provenance = self.root / ".build/dd-e2e-provenance.json"
        previous = json.loads(provenance.read_text())
        # The second edit keeps the same dirty status; its diff contents must still invalidate reuse.
        for value in (2, 3):
            (self.root / "Tracked.swift").write_text(f"let value = {value}\n")
            for marker in ("build-reached", "launch-reached"):
                (self.root / marker).unlink()
            refused = self.run_e2e("--no-build")
            self.assertEqual(2, refused.returncode, refused.stdout + refused.stderr)
            self.assertIn("provenance", refused.stderr)
            self.assertFalse((self.root / "build-reached").exists())
            self.assertFalse((self.root / "launch-reached").exists())
            rebuilt = self.run_e2e()
            self.assertEqual(0, rebuilt.returncode, rebuilt.stdout + rebuilt.stderr)
            current = json.loads(provenance.read_text())
            self.assertEqual(previous["git_sha"], current["git_sha"])
            self.assertNotEqual(previous["working_tree_fingerprint"], current["working_tree_fingerprint"])
            reused = self.run_e2e("--no-build")
            self.assertEqual(0, reused.returncode, reused.stdout + reused.stderr)
            previous = current

    def test_no_build_rejects_untracked_content_edits_before_build_or_launch(self) -> None:
        name = "untracked folder/Shape \n name.swift"
        path = self.root / name
        path.parent.mkdir()
        path.write_text("let value = 1\n")
        self.set_untracked(name)
        built = self.run_e2e()
        self.assertEqual(0, built.returncode, built.stdout + built.stderr)
        provenance = self.root / ".build/dd-e2e-provenance.json"
        previous = json.loads(provenance.read_text())
        for value in (2, 3):
            path.write_text(f"let value = {value}\n")
            for marker in ("build-reached", "launch-reached"):
                (self.root / marker).unlink()
            refused = self.run_e2e("--no-build")
            self.assertEqual(2, refused.returncode, refused.stdout + refused.stderr)
            self.assertIn("provenance", refused.stderr)
            self.assertFalse((self.root / "build-reached").exists())
            self.assertFalse((self.root / "launch-reached").exists())
            self.assertEqual(previous, json.loads(provenance.read_text()))
            rebuilt = self.run_e2e()
            self.assertEqual(0, rebuilt.returncode, rebuilt.stdout + rebuilt.stderr)
            current = json.loads(provenance.read_text())
            self.assertNotEqual(previous["working_tree_fingerprint"], current["working_tree_fingerprint"])
            self.assertEqual(0, self.run_e2e("--no-build").returncode)
            previous = current

    def test_no_build_rejects_untracked_symlink_target_changes(self) -> None:
        name = "Untracked.swift"
        path = self.root / name
        path.symlink_to("first-missing-target.swift")
        self.set_untracked(name)
        built = self.run_e2e()
        self.assertEqual(0, built.returncode, built.stdout + built.stderr)
        for marker in ("build-reached", "launch-reached"):
            (self.root / marker).unlink()
        path.unlink()
        path.symlink_to("second-missing-target.swift")
        refused = self.run_e2e("--no-build")
        self.assertEqual(2, refused.returncode, refused.stdout + refused.stderr)
        self.assertFalse((self.root / "build-reached").exists())
        self.assertFalse((self.root / "launch-reached").exists())

    def test_no_build_rejects_a_changed_sdk_before_build_or_launch(self) -> None:
        for filename, value in ((".fixture-sdk-version", "27.1"), (".fixture-sdk-build", "27A999")):
            with self.subTest(filename=filename):
                built = self.run_e2e()
                self.assertEqual(0, built.returncode, built.stdout + built.stderr)
                for marker in ("build-reached", "launch-reached"):
                    (self.root / marker).unlink()
                (self.root / filename).write_text(value + "\n")
                refused = self.run_e2e("--no-build")
                self.assertEqual(2, refused.returncode, refused.stdout + refused.stderr)
                self.assertFalse((self.root / "build-reached").exists())
                self.assertFalse((self.root / "launch-reached").exists())

    def test_development_mode_is_explicit_and_recorded(self) -> None:
        result = self.run_e2e(version=DEVELOPMENT_VERSION, build=DEVELOPMENT_BUILD, mode="development")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("DEVELOPMENT", result.stdout)
        record = json.loads((self.root / ".build/dd-e2e-provenance.json").read_text())
        self.assertEqual("development", record["toolchain_mode"])

    def test_no_build_rejects_bundle_resource_changes(self) -> None:
        bundle = self.root / ".build/dd/Build/Products/Debug/RecortiaE2E.app"
        for change in ("contents", "path", "added", "removed", "file-link", "directory-link"):
            with self.subTest(change=change):
                resources = bundle / "Contents/Resources" / change
                resources.mkdir(parents=True)
                resource = resources / "fixture.txt"
                resource.write_text("before")
                link = resources / "link"
                if change.endswith("-link"):
                    link.symlink_to("missing-before", target_is_directory=change == "directory-link")
                built = self.run_e2e()
                self.assertEqual(0, built.returncode, built.stdout + built.stderr)
                for marker in ("build-reached", "launch-reached"):
                    (self.root / marker).unlink()
                if change == "contents":
                    resource.write_text("after!")
                elif change == "path":
                    resource.rename(resources / "renamed.txt")
                elif change == "added":
                    (resources / "added.txt").write_text("added")
                elif change == "removed":
                    resource.unlink()
                else:
                    link.unlink()
                    link.symlink_to("missing-after", target_is_directory=change == "directory-link")
                refused = self.run_e2e("--no-build")
                self.assertEqual(2, refused.returncode, refused.stdout + refused.stderr)
                self.assertIn("provenance", refused.stderr)
                self.assertFalse((self.root / "build-reached").exists())
                self.assertFalse((self.root / "launch-reached").exists())

    def test_no_build_rejects_a_changed_or_missing_foreground_helper(self) -> None:
        # Native focus checks launch the sibling helper; reusing a build must cover it too.
        helper_bundle = self.root / ".build/dd/Build/Products/Debug/RecortiaE2EForegroundHost.app"
        helper = helper_bundle / "Contents/MacOS/RecortiaE2EForegroundHost"
        built = self.run_e2e()
        self.assertEqual(0, built.returncode, built.stdout + built.stderr)
        record = json.loads((self.root / ".build/dd-e2e-provenance.json").read_text())
        self.assertRegex(record.get("foreground_host_bundle_sha256", ""), r"^[0-9a-f]{64}$")
        (self.root / "launch-reached").unlink()
        helper.write_text("#!/bin/sh\n# a different helper\n")
        refused = self.run_e2e("--no-build")
        self.assertEqual(2, refused.returncode, refused.stdout + refused.stderr)
        self.assertIn("provenance", refused.stderr)
        self.assertFalse((self.root / "launch-reached").exists())
        shutil.rmtree(helper_bundle)
        missing = self.run_e2e("--no-build")
        self.assertEqual(2, missing.returncode, missing.stdout + missing.stderr)
        self.assertFalse((self.root / "launch-reached").exists())

    def test_no_build_requires_a_regular_executable_foreground_helper(self) -> None:
        helper = (self.root / ".build/dd/Build/Products/Debug/RecortiaE2EForegroundHost.app"
                  / "Contents/MacOS/RecortiaE2EForegroundHost")
        built = self.run_e2e()
        self.assertEqual(0, built.returncode, built.stdout + built.stderr)
        (self.root / "launch-reached").unlink()
        helper.chmod(0o644)  # same bytes, no longer executable
        refused = self.run_e2e("--no-build")
        self.assertEqual(2, refused.returncode, refused.stdout + refused.stderr)
        self.assertFalse((self.root / "launch-reached").exists())
        real = helper.with_name("real-helper")
        helper.rename(real)
        real.chmod(0o755)
        helper.symlink_to(real.name)
        self.assertEqual(2, self.run_e2e().returncode, "a linked helper is not a built executable")
        self.assertFalse((self.root / "launch-reached").exists())

    def test_a_linked_directory_on_either_executable_path_is_refused(self) -> None:
        # Review 2 N03: a regular executable under a linked Contents/MacOS sits outside the hash.
        products = self.root / ".build/dd/Build/Products/Debug"
        for bundle, executable in (("RecortiaE2EForegroundHost.app", "RecortiaE2EForegroundHost"),
                                   ("RecortiaE2E.app", "RecortiaE2E")):
            with self.subTest(bundle=bundle):
                macos = products / bundle / "Contents/MacOS"
                elsewhere = self.root / f"elsewhere-{executable}"
                macos.rename(elsewhere)
                macos.symlink_to(elsewhere, target_is_directory=True)
                for marker in ("build-reached", "launch-reached"):
                    (self.root / marker).unlink(missing_ok=True)
                for arguments in ((), ("--no-build",)):
                    result = self.run_e2e(*arguments)
                    self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                    self.assertFalse((self.root / "launch-reached").exists())
                macos.unlink()
                elsewhere.rename(macos)

    def test_a_link_out_of_the_bundle_is_refused(self) -> None:
        # Its contents are outside the hash, so they could change after the build was recorded.
        resources = self.root / ".build/dd/Build/Products/Debug/RecortiaE2E.app/Contents/Resources"
        (resources / "Versions/A").mkdir(parents=True)
        (resources / "Versions/Current").symlink_to("A", target_is_directory=True)
        built = self.run_e2e()
        self.assertEqual(0, built.returncode, "a framework links to its own version: " + built.stderr)
        external = self.root / "external"
        external.mkdir()
        (external / "fixture.txt").write_text("outside the bundle")
        for target in (external, external / "fixture.txt", self.root / "missing"):
            with self.subTest(target=target.name):
                (resources / "link").symlink_to(target)
                (self.root / "launch-reached").unlink(missing_ok=True)
                self.assertEqual(2, self.run_e2e().returncode)
                self.assertFalse((self.root / "launch-reached").exists())
                (resources / "link").unlink()


class SwiftEntryPointTests(unittest.TestCase):
    def test_gate_scripts_run_swift_only_through_xcrun(self) -> None:
        # doctor qualifies `xcrun swift`; a bare `swift` may resolve to another compiler on PATH.
        bare = re.compile(r"(?:^|[;&|(]|\bthen|\bdo)[ \t]*swift[ \t]+[-a-z]", re.MULTILINE)
        self.assertTrue(bare.search("x\nswift test --parallel\n"), "control: a bare call is seen")
        self.assertFalse(bare.search("xcrun swift test\n"), "control: an xcrun call is allowed")
        self.assertFalse(bare.search("    swift = record\n"), "control: an assignment is not a call")
        offenders = []
        for path in sorted((ROOT / "scripts").glob("*.sh")) + [ROOT / "init.sh"]:
            source = path.read_text()
            for match in bare.finditer(source):
                offenders.append(f"{path.relative_to(ROOT)}:{source.count(chr(10), 0, match.start()) + 1}")
        self.assertEqual([], offenders)


class SelectXcodeTests(unittest.TestCase):
    """CI picks its Xcode with scripts/select-xcode.sh; candidates are fake app folders."""

    def run_selector(self, candidates: list[tuple[str, str, str]]) -> subprocess.CompletedProcess[str]:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = pathlib.Path(directory.name)
        (root / "scripts").mkdir()
        shutil.copy(ROOT / "scripts/select-xcode.sh", root / "scripts/select-xcode.sh")
        (root / "TOOLCHAIN.json").write_text(json.dumps(RECORD))
        applications = root / "Applications"
        for name, version, build in candidates:
            contents = applications / name / "Contents"
            contents.mkdir(parents=True)
            (contents / "version.plist").write_bytes(plistlib.dumps(
                {"CFBundleShortVersionString": version, "ProductBuildVersion": build} if build else {}))
        self.applications = applications
        return subprocess.run(
            ["/bin/zsh", str(root / "scripts/select-xcode.sh"), str(applications)],
            cwd=root, capture_output=True, text=True, timeout=15, env={"PATH": "/usr/bin:/bin"},
        )

    def test_a_same_version_wrong_build_listed_first_is_not_selected(self) -> None:
        result = self.run_selector([
            ("Xcode-a.app", STABLE_VERSION, DEVELOPMENT_BUILD),
            ("Xcode-b.app", STABLE_VERSION, STABLE_BUILD),
            ("Xcode-unreadable.app", "", ""),
        ])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(f"{self.applications}/Xcode-b.app/Contents/Developer", result.stdout.strip())
        self.assertIn("Xcode-a.app", result.stderr, "every candidate is listed")

    def test_no_matching_build_fails_naming_expected_and_available(self) -> None:
        result = self.run_selector([
            ("Xcode-a.app", STABLE_VERSION, DEVELOPMENT_BUILD),
            ("Xcode.app", "26.9", STABLE_BUILD),
        ])
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertEqual("", result.stdout)
        self.assertIn(f"stable baseline {STABLE_VERSION} ({STABLE_BUILD})", result.stderr)
        self.assertIn(f"{STABLE_VERSION} ({DEVELOPMENT_BUILD})", result.stderr)
        self.assertIn(f"26.9 ({STABLE_BUILD})", result.stderr)

    def test_no_installed_xcode_fails(self) -> None:
        result = self.run_selector([])
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("available: none", result.stderr)


class DoctorTests(unittest.TestCase):
    def run_doctor(
        self, swift_exit: int = 0, *, version: str = STABLE_VERSION, build: str = STABLE_BUILD,
        mode: str | None = None, arguments: tuple[str, ...] = (),
        observed_channel: str = "release_candidate", stable_channel: str = "stable",
        required_major: int = 27, allow_beta_release: bool = False,
        swift_banner: str = SWIFT_BANNER,
        owner_approved: list[dict] | None = None,
        large_output: bool = False,
    ) -> subprocess.CompletedProcess[str]:
        scratch = ROOT / ".scratch"
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as directory:
            root = pathlib.Path(directory)
            (root / "scripts").mkdir()
            (root / "scripts/doctor.sh").write_bytes((ROOT / "scripts/doctor.sh").read_bytes())
            payload = {
                "required_stable_xcode_major": required_major,
                "expected_bundled_swift_compiler_major_minor": SWIFT_MAJOR_MINOR,
                "allow_beta_toolchains_for_release": allow_beta_release,
                "stable_xcode_baseline": {
                    "version": STABLE_VERSION, "build": STABLE_BUILD, "release_channel": stable_channel,
                },
                "actual_xcode_version": DEVELOPMENT_VERSION,
                "actual_xcode_build": DEVELOPMENT_BUILD,
                "actual_xcode_release_channel": observed_channel,
            }
            if owner_approved is not None:
                payload["owner_approved_release_toolchains"] = owner_approved
            (root / "TOOLCHAIN.json").write_text(json.dumps(payload))
            binaries = root / "bin"
            binaries.mkdir()
            xcrun_script = (
                (
                    f"#!{sys.executable}\nimport signal, sys\n"
                    "signal.signal(signal.SIGPIPE, signal.SIG_DFL)\n"
                    f"sys.stdout.write({swift_banner + chr(10)!r} + 'secondary line\\n' * 100000)\n"
                    f"sys.stdout.flush()\nsys.exit({swift_exit})\n"
                )
                if large_output
                else (
                    "#!/bin/sh\n"
                    f"printf '%s\\n' '{swift_banner.replace(chr(39), chr(39) + chr(92) + chr(39) + chr(39))}'\n"
                    f"exit {swift_exit}\n"
                )
            )
            scripts = {
                "xcodebuild": f"#!/bin/sh\nprintf 'Xcode {version}\\nBuild version {build}\\n'\n",
                "python3": "",
                "xcrun": xcrun_script,
            }
            for name, source in scripts.items():
                executable = binaries / name
                if name == "python3":
                    executable.symlink_to(sys.executable)
                else:
                    executable.write_text(source)
                    executable.chmod(0o755)
            environment = {
                "PATH": f"{binaries}:/usr/bin:/bin",
                "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer",
            }
            if mode is not None:
                environment["RECORTIA_TOOLCHAIN_MODE"] = mode
            return subprocess.run(
                ["/bin/zsh", str(root / "scripts/doctor.sh"), *arguments],
                cwd=root,
                env=environment,
                capture_output=True,
                text=True,
                timeout=15,
            )

    def test_recorded_rc_requires_explicit_development_mode(self) -> None:
        rejected = self.run_doctor(version=DEVELOPMENT_VERSION, build=DEVELOPMENT_BUILD)
        self.assertNotEqual(0, rejected.returncode)
        accepted = self.run_doctor(version=DEVELOPMENT_VERSION, build=DEVELOPMENT_BUILD, mode="development")
        self.assertEqual(0, accepted.returncode, accepted.stderr)
        self.assertIn("DEVELOPMENT", accepted.stdout)
        self.assertIn("release_candidate", accepted.stdout)
        self.assertIn("not release qualification", accepted.stdout)

    def test_unreviewed_release_channels_are_denied(self) -> None:
        for channel in ("beta", "unknown", "release_candidate"):
            with self.subTest(stable_channel=channel):
                result = self.run_doctor(stable_channel=channel)
                self.assertNotEqual(0, result.returncode, result.stdout)
        for channel in ("beta", "unknown", "stable"):
            with self.subTest(observed_channel=channel):
                result = self.run_doctor(
                    version=DEVELOPMENT_VERSION, build=DEVELOPMENT_BUILD, mode="development",
                    observed_channel=channel,
                )
                self.assertNotEqual(0, result.returncode, result.stdout)

    def test_unknown_and_beta_builds_are_denied_in_both_modes(self) -> None:
        for mode in ("stable", "development"):
            # Any pair that differs from the record must be refused; the stable pair with a
            # wrong build is included so an "almost right" toolchain cannot slip through.
            for version, build in (
                ("27.0", "27A9999"), ("27.2", "27B5028f"), (STABLE_VERSION, STABLE_BUILD + "!")
            ):
                with self.subTest(mode=mode, version=version, build=build):
                    result = self.run_doctor(version=version, build=build, mode=mode)
                    self.assertNotEqual(0, result.returncode, result.stdout)

    def test_swift_failure_still_fails_doctor(self) -> None:
        self.assertNotEqual(0, self.run_doctor(42).returncode)

    def test_doctor_handles_sigpipe_on_large_xcrun_output(self) -> None:
        result = self.run_doctor(large_output=True)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_swift_compiler_must_match_the_reviewed_major_minor(self) -> None:
        self.assertEqual(0, self.run_doctor().returncode, "control: the reviewed compiler passes")
        major, minor = SWIFT_MAJOR_MINOR.split(".")
        for banner in (
            f"Apple Swift version {major}.{int(minor) + 1}.0 (fixture)",
            f"Apple Swift version {int(major) + 1}.{minor} (fixture)",
            f"Apple Swift version {major}.{minor}0.1 (fixture)",
            "Swift compiler without a version",
        ):
            with self.subTest(banner=banner):
                result = self.run_doctor(swift_banner=banner)
                self.assertEqual(1, result.returncode, result.stdout + result.stderr)
                self.assertIn(f"!= expected {SWIFT_MAJOR_MINOR}", result.stderr)

    def test_owner_approved_release_toolchain_passes_stable_and_release(self) -> None:
        approved = [{"version": "27.4", "build": "27E47", "release_channel": "release_candidate", "approved_by": "owner"}]
        for args in ((), ("--release",)):
            with self.subTest(args=args):
                result = self.run_doctor(
                    version="27.4", build="27E47", mode=None, arguments=args, owner_approved=approved
                )
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertIn("owner-approved release toolchain", result.stdout)

    def test_owner_approved_release_toolchain_rejects_beta_and_unapproved(self) -> None:
        for entry in (
            [{"version": "27.4", "build": "27C5000", "release_channel": "beta", "approved_by": "owner"}],
            [{"version": "27.4", "build": "27E47", "release_channel": "release_candidate", "approved_by": "ci"}],
        ):
            with self.subTest(entry=entry):
                result = self.run_doctor(
                    version="27.4", build=entry[0]["build"], arguments=("--release",), owner_approved=entry
                )
                self.assertNotEqual(0, result.returncode, result.stdout)

    def test_owner_approved_release_toolchain_still_rejects_unlisted_builds(self) -> None:
        approved = [{"version": "27.4", "build": "27E47", "release_channel": "release_candidate", "approved_by": "owner"}]
        result = self.run_doctor(
            version="27.4", build="27E999", arguments=("--release",), owner_approved=approved
        )
        self.assertNotEqual(0, result.returncode, result.stdout)


if __name__ == "__main__":
    if len(sys.argv) > 1:
        unittest.main()
    else:
        from concurrent.futures import ThreadPoolExecutor

        suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])

        def flatten(node):
            for item in node:
                if isinstance(item, unittest.TestSuite):
                    yield from flatten(item)
                else:
                    yield item

        cases = list(flatten(suite))

        def run_case(case):
            result = unittest.TestResult()
            case.run(result)
            return case, result

        workers = min(8, os.cpu_count() or 4)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            outcomes = list(pool.map(run_case, cases))
        failures = [item for item in outcomes if not item[1].wasSuccessful()]
        for case, result in failures:
            for _, tb in result.failures + result.errors:
                print(f"FAIL {case}\n{tb}", file=sys.stderr)
        print(f"Ran {len(cases)} tests in parallel (workers={workers}): "
              f"{len(cases) - len(failures)} ok, {len(failures)} failed")
        raise SystemExit(1 if failures else 0)
