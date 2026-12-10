"""Tests for the platform annotation used by the installed-workflow runner."""
import tempfile
import unittest
from pathlib import Path

import run


class ScriptPlatformsTests(unittest.TestCase):
    def platforms(self, text):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "case.e2e"
            path.write_text(text, encoding="utf-8")
            return run.script_platforms(path)

    def test_default_is_all_platforms(self):
        self.assertEqual(self.platforms("file first.txt \"x\"\n"), run.ALL_PLATFORMS)

    def test_leading_annotation_selects_platforms(self):
        self.assertEqual(
            self.platforms("# platforms: linux, macos\nfile first.txt \"x\"\n"),
            {"linux", "macos"},
        )

    def test_annotation_may_follow_other_comments(self):
        self.assertEqual(
            self.platforms("# Case notes\n# Platforms: Windows\nfile first.txt \"x\"\n"),
            {"windows"},
        )

    def test_directive_after_commands_is_not_a_header(self):
        self.assertEqual(
            self.platforms("file first.txt \"x\"\n# platforms: linux\n"),
            run.ALL_PLATFORMS,
        )

    def test_unknown_platform_is_rejected(self):
        with self.assertRaisesRegex(run.ScriptError, "unknown platform"):
            self.platforms("# platforms: linux, beos\nfile first.txt \"x\"\n")


if __name__ == "__main__":
    unittest.main()
