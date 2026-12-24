#!/usr/bin/env python3
"""scripts/pinned-tool.sh, and the two scripts that run what it unpacks.

A fake `curl` serves local archives for https pins and records its arguments. Each pin in the
fixture record names its own archive's sum, never a copy of the real pin.
"""

import hashlib
import io
import json
import pathlib
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
FAKE_CURL = f"""#!{sys.executable}
import json, pathlib, shutil, sys
base = pathlib.Path(__file__).parent.parent
with open(base / "curl.log", "a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\\n")
served = base / "served" / sys.argv[-1].rsplit("/", 1)[-1]
if not served.exists():
    sys.exit(22)
shutil.copy(served, sys.argv[sys.argv.index("-o") + 1])
"""
FAKE_XCODEGEN = '#!/bin/sh\necho "{name} [$*] in $(pwd -P)"\n'
# What Everystate 0.4.14 prints and returns for a clean search, a violated invariant and a crash.
# `Planted` breaks its invariant only while its settings switch the defect `twoRows` on.
FAKE_EVERYSTATE = """#!/bin/sh
spec="$4"
case "$spec" in */Planted.tla) grep -q '^CONSTANT Bugs = {"twoRows"}$' "$3" && spec=/Broken.tla || spec=/Clean.tla ;; esac
case "$spec" in
  */Clean.tla) echo '{"status":"ok","generated":5834,"distinct":125,"queue":0,"depth":3}' ;;
  */Broken.tla) echo '{"status":"invariant","name":"NeverTwoRows","generated":15,"distinct":8}'; exit 12 ;;
  */Silent.tla) ;;
  */Empty.tla) echo '{"status":"ok","generated":0,"distinct":0,"queue":0,"depth":0}' ;;
esac
"""


class PinnedToolTests(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.base = pathlib.Path(directory.name).resolve()
        self.root = self.base / "repo"
        for folder in ("repo/scripts", "repo/specs/tla", "bin", "served", "caller"):
            (self.base / folder).mkdir(parents=True)
        for name in ("pinned-tool.sh", "xcodegen.sh", "verify-tla.py"):
            shutil.copy(ROOT / "scripts" / name, self.root / "scripts" / name)
        curl = self.base / "bin/curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(0o755)
        self.pins = {
            "xcodegen": self.serve_zip("xcodegen.zip", "genuine"),
            "everystate": self.serve_tar("everystate.tar.gz", FAKE_EVERYSTATE),
        }

    def pin(self, archive: str, binary: str) -> dict[str, str]:
        digest = hashlib.sha256((self.base / "served" / archive).read_bytes()).hexdigest()
        return {"url": f"https://example.invalid/{archive}", "sha256": digest, "binary": binary}

    def serve_zip(self, archive: str, name: str) -> dict[str, str]:
        with zipfile.ZipFile(self.base / "served" / archive, "w") as file:
            info = zipfile.ZipInfo("xcodegen/bin/xcodegen")
            info.external_attr = 0o755 << 16
            file.writestr(info, FAKE_XCODEGEN.format(name=name))
        return self.pin(archive, "xcodegen/bin/xcodegen")

    def serve_tar(self, archive: str, script: str) -> dict[str, str]:
        with tarfile.open(self.base / "served" / archive, "w:gz") as file:
            info = tarfile.TarInfo("everystate")
            info.mode, info.size = 0o755, len(script)
            file.addfile(info, io.BytesIO(script.encode()))
        return self.pin(archive, "everystate")

    def run_script(self, name: str, *arguments: str) -> subprocess.CompletedProcess[str]:
        (self.root / "TOOLCHAIN.json").write_text(json.dumps(self.pins))
        interpreter = [sys.executable] if name.endswith(".py") else ["/bin/zsh"]
        return subprocess.run(
            [*interpreter, str(self.root / "scripts" / name), *arguments],
            cwd=self.base / "caller", capture_output=True, text=True, timeout=30,
            env={"PATH": f"{self.base}/bin:/usr/bin:/bin", "TMPDIR": str(self.base)},
        )

    def downloads(self) -> list[list[str]]:
        log = self.base / "curl.log"
        return [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []

    def test_a_verified_download_is_cached_and_runs_in_the_callers_directory(self) -> None:
        first = self.run_script("xcodegen.sh", "generate", "--quiet")
        self.assertEqual(0, first.returncode, first.stderr)
        self.assertEqual(f"genuine [generate --quiet] in {self.base}/caller\n", first.stdout)
        [arguments] = self.downloads()
        self.assertEqual("=https", arguments[arguments.index("--proto") + 1])
        self.assertEqual(["--", self.pins["xcodegen"]["url"]], arguments[-2:])
        (self.base / "served/xcodegen.zip").unlink()
        self.assertEqual(0, self.run_script("xcodegen.sh", "--version").returncode)
        self.assertEqual(1, len(self.downloads()), "a cached archive is not downloaded again")
        self.assertEqual([], list(self.base.glob("recortia-*")), "nothing unpacked is left behind")

    def test_an_archive_that_does_not_match_its_sum_never_runs(self) -> None:
        self.pins["xcodegen"]["sha256"] = hashlib.sha256(b"another release").hexdigest()
        result = self.run_script("xcodegen.sh", "generate")
        self.assertNotEqual(0, result.returncode)
        self.assertEqual("", result.stdout)
        self.assertIn("does not match its sha256", result.stderr)
        self.assertFalse((self.root / ".build").exists(), "nothing is cached")

    def test_an_altered_cache_is_replaced_and_never_runs(self) -> None:
        self.assertEqual(0, self.run_script("xcodegen.sh", "generate").returncode)
        self.serve_zip("altered.zip", "altered")
        cached = self.root / ".build/tools" / self.pins["xcodegen"]["sha256"]
        shutil.copy(self.base / "served/altered.zip", cached)
        result = self.run_script("xcodegen.sh", "generate")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertTrue(result.stdout.startswith("genuine "), result.stdout)
        self.assertEqual(2, len(self.downloads()))

    def test_a_pin_without_https_or_a_full_sum_is_refused_before_the_download(self) -> None:
        for field, value in (("url", "http://example.invalid/xcodegen.zip"), ("url", "-Kconfig"),
                             ("sha256", "abc"), ("sha256", self.pins["xcodegen"]["sha256"].upper())):
            with self.subTest(field=field, value=value):
                self.pins["xcodegen"] = self.pin("xcodegen.zip", "xcodegen/bin/xcodegen") | {field: value}
                self.assertNotEqual(0, self.run_script("xcodegen.sh", "generate").returncode)
        self.assertEqual([], self.downloads())

    def add_spec(self, name: str, text: str = "", settings: str = "") -> None:
        (self.root / f"specs/tla/{name}.tla").write_text(text)
        (self.root / f"specs/tla/{name}.cfg").write_text(settings)

    def test_only_a_complete_search_without_a_violation_passes_a_spec(self) -> None:
        for name in ("Clean", "Broken", "Silent", "Empty"):
            self.add_spec(name)
        self.assertEqual(0, self.run_script("verify-tla.py", "Clean").returncode)
        result = self.run_script("verify-tla.py")
        self.assertEqual(1, result.returncode, result.stdout)
        self.assertIn("PASS Clean: 125 states", result.stdout)
        self.assertIn("NeverTwoRows", result.stdout, "the report names the violated invariant")
        self.assertIn("1 of 4 specs pass", result.stdout)
        self.assertEqual(1, self.run_script("verify-tla.py", "Missing").returncode)

    def test_a_spec_passes_only_when_each_planted_defect_breaks_the_property_it_names(self) -> None:
        defect, none = "\\* BUG twoRows breaks NeverTwoRows\n", "CONSTANT Bugs = {}\nINVARIANT NeverTwoRows\n"
        for name, text, settings, expected in (
            ("Planted", defect, none, "PASS Planted: 125 states, depth 3, catches 1 planted bugs"),
            ("Planted", defect.replace("NeverTwoRows", "RowsFit"), none, "twoRows does not break RowsFit"),
            ("Planted", defect, "CONSTANT Bugs = {}\n", "twoRows does not break NeverTwoRows"),
            ("Clean", defect, none, "twoRows does not break NeverTwoRows"),
            ("Clean", defect, "", "do not match"),
            ("Clean", "", none, "do not match"),
            ("Clean", defect + "\\* BUG twoRows\n", none, "do not match"),
        ):
            with self.subTest(name=name, text=text, settings=settings):
                self.add_spec(name, text, settings)
                result = self.run_script("verify-tla.py", name)
                self.assertIn(expected, result.stdout)
                self.assertEqual(0 if expected.startswith("PASS") else 1, result.returncode)


if __name__ == "__main__":
    unittest.main(verbosity=2)
