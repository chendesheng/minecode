"""Exercise the nightly publisher without changing any GitHub releases."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

PUBLISHER = Path(__file__).resolve().parents[1] / "publish-nightly.sh"
OLD = "a" * 40
NEW = "b" * 40


@unittest.skipUnless(os.name == "posix", "POSIX nightly publisher script")
class PublisherTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        dist = self.root / "dist"
        dist.mkdir()
        self.filename = f"minecode-1.2.3-g{NEW[:12]}-macos-arm64.tar.gz"
        self.expected = [self.filename, self.filename + ".sha256"]
        for name in self.expected:
            (dist / name).touch()
        self.log = self.root / "commands.jsonl"
        self.env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
                        GITHUB_SHA=NEW, GITHUB_REPOSITORY="owner/repo",
                        FIXTURE_LOG=str(self.log), FIXTURE_STATE=str(self.root / "state.json"),
                        FIXTURE_COMPARISON="ahead")
        # Fake both external commands; jq and the publisher itself run normally.
        fake = self.bin / "gh"
        fake.write_text(f"#!{sys.executable}\n" + """
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
command = Path(sys.argv[0]).name
path = Path(os.environ["FIXTURE_STATE"])
state = json.loads(path.read_text())
with open(os.environ["FIXTURE_LOG"], "a") as log:
    print(json.dumps([command, *args]), file=log)
if command == "git":
    if args[0] == "ls-remote":
        if state["tag"]:
            print(state["tag"] + "\\trefs/tags/nightly")
    elif args[0] == "push":
        state["tag"] = os.environ["GITHUB_SHA"]
    else:
        sys.exit(2)
elif args[0] == "api":
    print(os.environ["FIXTURE_COMPARISON"])
elif args[:2] == ["release", "view"]:
    if state["release"] is None:
        print("release not found", file=sys.stderr)
        sys.exit(1)
    if "--jq" in args:
        print("\\n".join(a["name"] for a in state["release"]["assets"]))
    else:
        print(json.dumps(state["release"]))
elif args[:2] in (["release", "create"], ["release", "upload"]):
    if os.environ.get("FIXTURE_FAIL_UPLOAD") == "1":
        sys.exit(1)
    if args[1] == "create":
        assert "--draft" in args
        state["release"] = {"name": args[args.index("--title") + 1],
                            "isPrerelease": True, "isDraft": True,
                            "isImmutable": False, "assets": []}
    for file in args[3:]:
        if file.startswith("dist/"):
            name = Path(file).name
            state["release"]["assets"] = [a for a in state["release"]["assets"] if a["name"] != name]
            state["release"]["assets"].append({"name": name, "state": "uploaded"})
elif args[:2] == ["release", "edit"]:
    assert state["tag"] == os.environ["GITHUB_SHA"]
    state["release"]["name"] = args[args.index("--title") + 1]
    state["release"]["isDraft"] = False
elif args[:2] == ["release", "delete-asset"]:
    state["release"]["assets"] = [a for a in state["release"]["assets"] if a["name"] != args[3]]
else:
    sys.exit(2)
path.write_text(json.dumps(state))
""")
        fake.chmod(0o700)
        (self.bin / "git").symlink_to(fake)

    def run_publisher(self, tag=OLD, *, assets=None, title=None, success=True):
        state = {"tag": tag, "release": None}
        if assets is not None:
            state["release"] = {"name": title or "Main build " + tag,
                                "isPrerelease": True, "isDraft": False,
                                "isImmutable": False,
                                "assets": [{"name": name, "state": "uploaded"} for name in assets]}
        path = Path(self.env["FIXTURE_STATE"])
        path.write_text(json.dumps(state))
        result = subprocess.run(["bash", PUBLISHER], cwd=self.root, env=self.env,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        calls = [json.loads(line) for line in self.log.read_text().splitlines()]
        return json.loads(path.read_text()), calls

    def test_first_publication(self):
        state, calls = self.run_publisher(tag="")
        self.assertEqual(state["tag"], NEW)
        self.assertFalse(state["release"]["isDraft"])
        self.assertEqual(state["release"]["name"], "Main build " + NEW)
        self.assertEqual([a["name"] for a in state["release"]["assets"]], self.expected)
        self.assertTrue(any(c[:3] == ["gh", "release", "create"] for c in calls))

    def test_rollover_uploads_before_moving_tag_and_prunes_after_edit(self):
        state, calls = self.run_publisher(assets=["old.tar.gz", "old.tar.gz.sha256"])
        operations = [c[:3] for c in calls]
        self.assertLess(operations.index(["gh", "release", "upload"]),
                        next(i for i, c in enumerate(calls) if c[:2] == ["git", "push"]))
        self.assertLess(operations.index(["gh", "release", "edit"]),
                        operations.index(["gh", "release", "delete-asset"]))
        self.assertEqual(state["tag"], NEW)
        self.assertEqual([a["name"] for a in state["release"]["assets"]], self.expected)

    def test_older_build_never_mutates_release(self):
        self.env["FIXTURE_COMPARISON"] = "behind"
        state, calls = self.run_publisher(assets=["old"])
        self.assertEqual(state["tag"], OLD)
        self.assertEqual(len(calls), 2)

    def test_failed_upload_keeps_previous_release(self):
        self.env["FIXTURE_FAIL_UPLOAD"] = "1"
        state, calls = self.run_publisher(assets=["old"], success=False)
        self.assertEqual(state["tag"], OLD)
        self.assertEqual(state["release"]["name"], "Main build " + OLD)
        self.assertEqual([a["name"] for a in state["release"]["assets"]], ["old"])
        self.assertFalse(any(c[:3] == ["gh", "release", "edit"] for c in calls))

    def test_retry_does_not_clobber_current_assets(self):
        state, calls = self.run_publisher(tag=NEW, assets=self.expected + ["old"])
        self.assertFalse(any(c[:3] == ["gh", "release", "upload"] for c in calls))
        self.assertEqual([a["name"] for a in state["release"]["assets"]], self.expected)


if __name__ == "__main__":
    unittest.main()
