#!/usr/bin/env python3
"""Commands that were wrong in a script before, and must not come back in any script or workflow.

A command stands here when a script that uses it looks right and passes: the harm is done to another
checkout, or shows only on the day somebody else signs the file.
"""

import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent

# name: (what no line may contain, what to use instead, a line it must find, a line it must allow)
RULES = {
    "nothing outside this checkout changes": (
        r"\bgit\s+(?:-C\s+\S+\s+)?(?:worktree\s+prune|stash|gc|push|config\s+--(?:global|system)|branch\s+-D)\b"
        r"|\b(?:killall|pkill|tccutil|launchctl|sudo)\b|\bdefaults\s+(?:write|delete)\b",
        "a command that names what this run made",
        "git worktree prune", 'git worktree remove --force "$src"'),
    "a checked signature says who signed": (
        r"\bcodesign\b(?=.*\s--verify\b)(?!.*\s-R=)",
        '-R="$ours", because any signed file passes without it',
        'codesign --verify --deep --strict "$app"', 'codesign --verify --strict -R="$ours" "$dmg"'),
}


def sources() -> list[pathlib.Path]:
    scripts = [path for path in (ROOT / "scripts").rglob("*") if path.suffix in (".sh", ".py")]
    return [ROOT / "init.sh", *sorted(path for path in scripts if not path.name.startswith("test-")),
            *sorted((ROOT / ".github").rglob("*.yml"))]


def commands(text: str) -> list[tuple[int, str]]:
    """The commands of a script with their line numbers, each on one line, without its comments."""
    found: list[tuple[int, str]] = []
    continues = False
    for number, line in enumerate(text.splitlines(), start=1):
        if continues:
            found[-1] = (found[-1][0], f"{found[-1][1]} {line.strip()}")
        elif not re.match(r"\s*(#|//)", line):
            found.append((number, line))
        else:
            continue
        continues = found[-1][1].endswith("\\")
        found[-1] = (found[-1][0], found[-1][1].rstrip("\\"))
    return found


class ScriptRuleTests(unittest.TestCase):
    def test_every_rule_finds_what_it_is_for(self) -> None:
        for name, (pattern, _, wrong, right) in RULES.items():
            with self.subTest(name):
                self.assertRegex(wrong, pattern)
                self.assertNotRegex(right, pattern)

    def test_a_command_on_two_lines_is_read_as_one(self) -> None:
        self.assertEqual([(2, 'codesign --verify  -R="$ours" x')], commands('# codesign\ncodesign --verify \\\n  -R="$ours" x'))

    def test_no_script_breaks_a_rule(self) -> None:
        paths = sources()
        self.assertGreater(len(paths), 20, "the scripts moved")
        broken = [
            f"{path.relative_to(ROOT)}:{number}: {name}; use {instead}: {line.strip()}"
            for path in paths
            for number, line in commands(path.read_text())
            for name, (pattern, instead, _, _) in RULES.items()
            if re.search(pattern, line)
        ]
        self.assertEqual([], broken)


if __name__ == "__main__":
    unittest.main()
