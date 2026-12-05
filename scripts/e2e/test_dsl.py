"""DSL parser and interpreter tests without starting Minecode."""
from contextlib import redirect_stderr, redirect_stdout
import io
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from dsl import CASE_DIR, Interpreter, ScriptError, key_bytes, locate, parse_script, screen_rows
from terminal import Fixture, ENTER, HOME
from run import main


class FakeSession:
    def __init__(self):
        self.screen = SimpleNamespace(display=[
            "Parent", "  ▸ Child", "same same", "Trace Ready", "status 0",
        ])
        self.process_tree = Mock()
        self.events = []
        self.closed = False
        self.error = None

    def __enter__(self):
        return self

    def __exit__(self, error_type, error, traceback):
        self.closed = True
        self.error = error

    def wait(self, predicate, description, timeout=20):
        self.events.append(("wait", timeout))
        if not predicate():
            raise AssertionError(description)

    def send(self, *args):
        self.events.append(("send", args))

    def click(self, row, col):
        self.events.append(("click", row, col))

    def picker_rows(self):
        return ["pick result"]

    def command(self, title):
        self.events.append(("command", title))

    def quick_open(self, query):
        self.events.append(("quick-open", query))

    def resize(self, cols, rows):
        self.events.append(("resize", cols, rows))


class FakeFixture(Fixture):
    def __init__(self, root):
        super().__init__(root, None, root / "artifacts")
        self.sessions = []
        self.launches = []

    def launch(self, *args, **kwargs):
        self.launches.append((args, kwargs))
        session = FakeSession()
        self.sessions.append(session)
        return session


class DSLTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.script = self.root / "test.e2e"
        self.fixture = FakeFixture(self.root / "fixture")

    def parse(self, source):
        self.script.write_text(source, encoding="utf-8")
        return parse_script(self.script)

    def run_script(self, source):
        interpreter = Interpreter(self.fixture)
        interpreter.run(self.parse(source))
        return interpreter

    def test_quoting_heredoc_and_json_settings(self):
        self.run_script(
            '# comment\n'
            'file "folder/my file.txt" "line one\\n\\"quote\\" \\\\ unicode 界\\n"\n'
            'file source.py <<PYTHON\n# literal comment\nprint("hi")\n\nPYTHON\n'
            'settings {"editor.tabSize": 2, "vim.enabled": true}\n'
            'launch "folder/my file.txt" --cols 100 --rows 30 --session\n'
            'expect "Parent"\n')
        self.assertEqual((self.fixture.workspace / "folder/my file.txt").read_text(),
                         'line one\n"quote" \\ unicode 界\n')
        self.assertEqual((self.fixture.workspace / "source.py").read_text(),
                         '# literal comment\nprint("hi")\n\n')
        files, options = self.fixture.launches[0]
        self.assertEqual(files, (self.fixture.workspace / "folder/my file.txt",))
        self.assertEqual(options, {"cols": 100, "rows": 30, "session": True,
                                   "no_workspace": False})
        self.assertTrue(self.fixture.sessions[0].closed)
        self.assertIn('"editor.tabSize": 2', (self.fixture.profile / "User/settings.json").read_text())

    def test_install_extension_uses_isolated_cli_and_verifies_inventory(self):
        self.fixture.installation = SimpleNamespace(launcher="/installed/minecode")
        spec = "vscode.typescript-language-features@1.95.3"
        manifest = self.fixture.extensions / "extensions.json"
        manifest.write_text('[{"identifier":{"id":"vscode.typescript-language-features"},"version":"1.95.3"}]')
        with patch("terminal.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout="ok")) as run:
            self.run_script(f'install-extension {spec} --timeout 5\nlaunch\n')
        argv, = run.call_args.args
        self.assertEqual(argv, [self.fixture.installation.launcher, "--user-data-dir", self.fixture.profile,
                                "--extensions-dir", self.fixture.extensions, "--install-extension", spec])
        self.assertEqual(run.call_args.kwargs["env"], self.fixture.env)
        self.assertEqual(run.call_args.kwargs["cwd"], self.fixture.workspace)
        self.assertEqual(run.call_args.kwargs["timeout"], 5)
        manifest.unlink()
        for status in (0, 1):
            with patch("terminal.subprocess.run", return_value=SimpleNamespace(returncode=status, stdout="CLI output")):
                with self.assertRaisesRegex(ScriptError, r"(?s)test\.e2e:1: install-extension .*CLI output"):
                    self.run_script(f'install-extension {spec}\nlaunch\n')

    def test_quit_then_expect_children_to_exit(self):
        self.run_script("launch\nquit\nexpect-no-process tsserver.js\nexpect-exit\n")
        tree = self.fixture.sessions[0].process_tree
        tree.observe.assert_called_once()
        self.assertEqual([call.args for call in tree.expect_stopped.call_args_list],
                         [("tsserver.js", 15), (None, 15)])

    def test_no_workspace_launch(self):
        self.run_script('file README.md "# Example\\n"\nlaunch README.md --no-workspace\n')
        files, options = self.fixture.launches[0]
        self.assertEqual(files, (self.fixture.workspace / "README.md",))
        self.assertTrue(options["no_workspace"])

    def test_keys_quoted_option_like_text_and_screen_region(self):
        interpreter = self.run_script(
            'launch\n'
            'type "--version"\n'
            'press Home Ctrl+S Alt+F Ctrl+Space Enter\n'
            'expect "same" --row 3 --count 2\n'
            'expect "Ready" --from-row 4 --max-col 11 --exclude-row "PS1="\n'
            'expect-not "missing" --row last\n'
            'click "▸" --on-row "Child"\n'
            'expect-indent Child Parent\n'
            'remember-row status last\n'
            'expect-same-row status last\n'
            'quick-open "a b"\n'
            'expect-pick "pick result" --timeout 3\n'
            'command "Save"\n'
            'resize 90 24\n')
        session = self.fixture.sessions[0]
        self.assertIn(("send", ("--version",)), session.events)
        self.assertIn(("send", (HOME, b"\x13", b"\x1bf", b"\x00", ENTER)), session.events)
        self.assertIn(("click", 1, 2), session.events)
        self.assertIn(("wait", 3.0), session.events)
        self.assertIn(("resize", 90, 24), session.events)
        self.assertIsNone(interpreter.app)

    def test_expect_all_and_relaunch(self):
        self.run_script(
            'file example.txt "hello\\n"\n'
            'launch example.txt --session\n'
            'expect-all --timeout 45\n'
            '  expect "Parent"\n'
            '  expect-not "other"\n'
            '  expect-file example.txt "hello\\n"\n'
            'end\n'
            'quit\nlaunch --session\nexpect "Parent"\n')
        self.assertEqual(len(self.fixture.sessions), 2)
        self.assertTrue(all(s.closed for s in self.fixture.sessions))
        self.assertIn(("wait", 45.0), self.fixture.sessions[0].events)

    def test_mouse_and_region_use_terminal_cells(self):
        app = SimpleNamespace(screen=SimpleNamespace(display=["界abc"]))
        self.assertEqual(locate(app, "a", {}), (0, 2))
        self.assertEqual(list(screen_rows(app, {"max-col": 3})), [(0, "界a")])

    def test_named_terminal_keys(self):
        self.assertEqual(key_bytes("F1"), b"\x1b[11~")
        self.assertEqual(key_bytes("Shift+Tab"), b"\x1b[Z")
        self.assertEqual(key_bytes("Ctrl+Left"), b"\x1b[1;5D")
        self.assertEqual(key_bytes("Ctrl+Shift+F12"), b"\x1b[24;6~")
        with self.assertRaises(ValueError):
            key_bytes("Ctrl+Shift+A")

    def test_failure_has_source_location_and_closes_session(self):
        with self.assertRaisesRegex(ScriptError, r"test\.e2e:3: expect .*missing"):
            self.run_script('launch\nexpect "Parent"\nexpect "missing"\n')
        session = self.fixture.sessions[0]
        self.assertTrue(session.closed)
        self.assertIsInstance(session.error, ScriptError)

    def test_group_failure_reports_child_lines(self):
        with self.assertRaisesRegex(ScriptError, r"line 4: expect .missing."):
            self.run_script('launch\nexpect-all\nexpect "Parent"\nexpect "missing"\nend\n')
        self.assertTrue(self.fixture.sessions[0].closed)

    def test_invalid_scripts(self):
        examples = [
            ('launch\ninstall-extension pub.name\n', "closed session"),
            ('install-extension ../evil.vsix\nlaunch\n', "expected publisher.name"),
            ('install-extension pub.name@\nlaunch\n', "expected publisher.name"),
            ('launch\nexpect-exit\n', "closed by quit"),
            ('expect-no-process tsserver.js\nlaunch\n', "closed by quit"),
            ('launch\nunknown-command\n', "unknown command"),
            ('launch\npress Ctrl+Unsupported\n', "unknown key"),
            ('launch\nexpect "unterminated\n', "Unterminated string"),
            ('launch\nexpect "x" --timeout nan\n', "finite and positive"),
            ('launch --cols 0\n', "expected integer"),
            ('launch\nexpect x --row 0\n', "expected integer"),
            ('launch\nexpect x --count -1\n', "expected integer"),
            ('launch\nexpect x --row 1 --from-row 2\n', "cannot be combined"),
            ('launch\nexpect x --unknown 1\n', "unknown or duplicate option"),
            ('launch\nexpect x --timeout\n', "missing value"),
            ('launch\nexpect x --timeout 1 --timeout 2\n', "duplicate option"),
            ('file ../outside "bad"\nlaunch\n', "relative fixture path"),
            ('launch /tmp/outside\n', "relative fixture path"),
            ('file x <<EOF\nabc\nlaunch\n', "missing heredoc terminator"),
            ('settings []\nlaunch\n', "JSON object"),
            ('press Enter\nlaunch\n', "active session"),
            ('launch\nlaunch\n', "quit the active session"),
            ('quit\nlaunch\n', "no active session"),
            ('launch\nfile x "data"\n', "closed session"),
            ('launch\nend\n', "unexpected end"),
            ('launch\nexpect-all\nend\n', "empty expect-all"),
            ('launch\nexpect-all\nexpect x\n', "missing end"),
            ('launch\nexpect-all\npress Enter\nend\n', "only assertions"),
            ('launch\nexpect-all\nexpect x --timeout 1\nend\n', "individual timeouts"),
            ('launch\nexpect-same-row unknown 2\n', "unknown remembered row"),
            ('file x "data"\n', "must launch Minecode"),
        ]
        for source, message in examples:
            with self.subTest(source=source):
                with self.assertRaisesRegex(ScriptError, message):
                    self.parse(source)
        self.assertFalse(self.fixture.sessions)

    def test_symlink_escape_is_rejected(self):
        outside = self.root / "outside"
        outside.mkdir()
        (self.fixture.workspace / "escape").symlink_to(outside, target_is_directory=True)
        with self.assertRaisesRegex(ScriptError, "escapes fixture directory"):
            self.run_script('file escape/out.txt "bad"\nlaunch\n')
        self.assertFalse((outside / "out.txt").exists())
        self.assertFalse(self.fixture.sessions)

    def test_check_validates_all_selected_scripts_without_installation(self):
        valid = self.root / "valid.e2e"
        invalid = self.root / "invalid.e2e"
        valid.write_text("launch\nexpect Parent\n")
        invalid.write_text("launch\nunknown\n")
        with patch("run.Installation") as install, redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as raised:
                main(["--check", str(valid), str(invalid)])
            self.assertEqual(raised.exception.code, 2)
            install.assert_not_called()
        with redirect_stdout(io.StringIO()) as output:
            self.assertEqual(main(["--check", str(valid)]), 0)
        self.assertIn("1 scripts validated", output.getvalue())

    def test_all_builtin_cases_parse(self):
        paths = list(CASE_DIR.parent.glob("*/*.e2e"))
        self.assertTrue(paths)
        for path in paths:
            with self.subTest(path=path):
                self.assertTrue(parse_script(path))


if __name__ == "__main__":
    unittest.main()
