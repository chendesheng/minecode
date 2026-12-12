"""DSL parser and interpreter tests without starting Minecode."""
from contextlib import redirect_stderr, redirect_stdout
import io
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from dsl import CASE_DIR, Interpreter, ScriptError, Locator, fixture_path, key_bytes, parse_script
from terminal import Fixture, Session, TerminalScreen, ENTER, HOME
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

    def wait_for_exit(self, timeout):
        self.events.append(("exit", timeout))

    def wait_suspended(self, timeout):
        self.events.append(("suspended", timeout))

    def wait_running(self, timeout):
        self.events.append(("running", timeout))

    def click(self, row, col, *, right=False, count=1):
        self.events.append(("right-click" if right else "click", row, col, count))

    def hover(self, row, col):
        self.events.append(("hover", row, col))

    def scroll(self, row, col, direction, count=1):
        self.events.append(("scroll", row, col, direction, count))

    def picker_rows(self):
        return [(2, 12, "first"), (3, 12, "界pick result")]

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
            'file indented.txt <<TEXT\n    keep this indent\nTEXT\n'
            'settings {"editor.tabSize": 2, "vim.enabled": true}\n'
            'launch "folder/my file.txt" --cols 100 --rows 30 --session\n'
            'expect screen() "Parent"\n')
        self.assertEqual((self.fixture.workspace / "folder/my file.txt").read_text(encoding="utf-8"),
                         'line one\n"quote" \\ unicode 界\n')
        self.assertEqual((self.fixture.workspace / "source.py").read_text(encoding="utf-8"),
                         '# literal comment\nprint("hi")\n\n')
        self.assertEqual((self.fixture.workspace / "indented.txt").read_text(encoding="utf-8"), "    keep this indent\n")
        files, options = self.fixture.launches[0]
        self.assertEqual(files, (self.fixture.workspace / "folder/my file.txt",))
        self.assertEqual(options, {"cols": 100, "rows": 30, "session": True,
                                   "no_workspace": False, "shell": False})
        self.assertTrue(self.fixture.sessions[0].closed)
        self.assertIn('"editor.tabSize": 2', (self.fixture.profile / "User/settings.json").read_text(encoding="utf-8"))

    def test_sh_action_runs_scripts_and_heredocs_in_the_fixture(self):
        self.run_script(
            'sh "printf \'inline\\n\' > inline.txt"\n'
            'sh <<SCRIPT\n'
            '    printf "multi\\nline\\n" > multi.txt\n'
            '    chmod +x multi.txt\n'
            'SCRIPT\n'
            'launch\n'
            'sh "printf \'live\\n\' > live.txt"\n')
        self.assertEqual((self.fixture.workspace / "inline.txt").read_text(encoding="utf-8"), "inline\n")
        self.assertEqual((self.fixture.workspace / "multi.txt").read_text(encoding="utf-8"), "multi\nline\n")
        if os.name != "nt":
            self.assertTrue((self.fixture.workspace / "multi.txt").stat().st_mode & 0o111)
        self.assertEqual((self.fixture.workspace / "live.txt").read_text(encoding="utf-8"), "live\n")
        with self.assertRaises(ScriptError):
            self.parse('sh\nlaunch\n')

    def test_sh_action_reports_script_output_on_failure(self):
        with self.assertRaisesRegex(ScriptError, r"(?s)shell script exited 3\nboom"):
            self.run_script('sh "echo boom; exit 3"\nlaunch\n')

    def test_install_extension_uses_isolated_cli_and_verifies_inventory(self):
        self.fixture.installation = SimpleNamespace(launcher="/installed/minecode")
        spec = "vscode.typescript-language-features@1.95.3"
        manifest = self.fixture.extensions / "extensions.json"
        manifest.write_text('[{"identifier":{"id":"vscode.typescript-language-features"},"version":"1.95.3"}]')
        with patch("terminal.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout="ok")) as run:
            self.run_script(f'install-extension {spec} --timeout 5\nlaunch\n')
        argv, = run.call_args.args
        self.assertEqual(argv, [self.fixture.installation.launcher, "--user-data-dir", str(self.fixture.profile),
                                "--extensions-dir", str(self.fixture.extensions), "--install-extension", spec])
        self.assertEqual(run.call_args.kwargs["env"], self.fixture.env)
        self.assertEqual(run.call_args.kwargs["cwd"], self.fixture.workspace)
        self.assertEqual(run.call_args.kwargs["timeout"], 5)
        manifest.unlink()
        for status in (0, 1):
            with patch("terminal.subprocess.run", return_value=SimpleNamespace(returncode=status, stdout="CLI output")):
                with self.assertRaisesRegex(ScriptError, r"(?s)test\.e2e:1: install-extension .*CLI output"):
                    self.run_script(f'install-extension {spec}\nlaunch\n')

    def test_quit_then_expect_children_to_exit(self):
        self.run_script('launch\ntype Alt+Q\nexpect app() stopped\nexpect-not process("tsserver.js") running\nexpect children() stopped\n')
        tree = self.fixture.sessions[0].process_tree
        self.assertEqual(self.fixture.sessions[0].events, [("send", (b"\x1bq",)), ("exit", 15)])
        tree.observe.assert_called_once()
        self.assertEqual([call.args for call in tree.expect_stopped.call_args_list],
                         [("tsserver.js", 15), (None, 15)])

    def test_fswatch_region_and_log_regex(self):
        log = self.fixture.profile / "logs/changes.log"
        log.parent.mkdir(exist_ok=True)
        log.write_text("create file temporary\ndelete file temporary\n")
        with patch("dsl.FileChanges") as watcher:
            self.run_script(
                'launch\n'
                'fswatch "workspace" "changes.log"\n'
                '    expect-all\n'
                '        expect screen() "Parent"\n'
                '        expect log("changes.log") matches "(?ms)^create file (.+)$.*^delete file \\\\1$"\n'
                '    end\n'
                'end\n')
            watcher.assert_called_once_with(self.fixture.workspace, log,
                                            self.fixture.artifacts / "logs/changes.log")
            watcher.return_value.start.assert_called_once()
            watcher.return_value.close.assert_called_once()

    def test_fswatch_stops_on_failure(self):
        with patch("dsl.FileChanges") as watcher:
            with self.assertRaises(ScriptError):
                self.run_script('launch\nfswatch workspace changes.log\n'
                                'expect screen() "not present"\nend\n')
            watcher.return_value.close.assert_called_once()

    def test_fswatch_requires_a_balanced_region(self):
        for source in (
                'launch\nend\n',
                'launch\nfswatch workspace changes.log\n',
                'launch\nfswatch workspace changes.log\nexpect-all\nexpect screen() "Parent"\nend\n',
                'launch\nfswatch workspace changes.log\nfswatch workspace more.log\nend\n',
                'launch\nfswatch ../other changes.log\nend\n',
                'launch\nexpect log("changes.log") matches "["\n'):
            with self.subTest(source=source), self.assertRaises(ScriptError):
                self.parse(source)

    def test_no_workspace_launch(self):
        self.run_script('file README.md "# Example\\n"\nlaunch README.md --no-workspace\n')
        files, options = self.fixture.launches[0]
        self.assertEqual(files, (self.fixture.workspace / "README.md",))
        self.assertTrue(options["no_workspace"])

    def test_shell_launch_and_job_control_assertions(self):
        self.run_script('launch --shell\n'
                        'expect app() suspended\n'
                        'type "fg" Enter\n'
                        'expect app() running\n')
        files, options = self.fixture.launches[0]
        self.assertTrue(options["shell"])
        self.assertEqual(self.fixture.sessions[0].events,
                         [("suspended", 10), ("send", ("fg", b"\r")), ("running", 10)])

    def test_keys_quoted_option_like_text_and_screen_region(self):
        interpreter = self.run_script(
            'launch\n'
            'type "--version"\n'
            'type Home "Enter" Ctrl+S Alt+F "界" Ctrl+Space Enter\n'
            'expect screen(:3) "same" --count 2\n'
            'expect screen(ltrb=[,4,11,], exclude-row="PS1=") "Ready"\n'
            'expect-not screen(.status) "missing"\n'
            'click .status, text="status"\n'
            'click on-row="Child", text="▸"\n'
            'expect screen() Child --right-of Parent\n'
            'remember-row status last\n'
            'expect row(.status) equals status\n'
            'expect screen(.picker:2) "pick result" --timeout 3\n'
            'click .picker:2, text="pick result"\n'
            'resize 90 24\n')
        session = self.fixture.sessions[0]
        self.assertIn(("send", ("--version",)), session.events)
        self.assertIn(("send", (HOME, "Enter", b"\x13", b"\x1bf", "界", b"\x00", ENTER)), session.events)
        self.assertIn(("click", 1, 2, 1), session.events)
        self.assertIn(("click", 4, 0, 1), session.events)
        self.assertIn(("click", 3, 14, 1), session.events)
        self.assertIn(("wait", 3.0), session.events)
        self.assertIn(("resize", 90, 24), session.events)
        self.assertIsNone(interpreter.app)

    def test_expect_all_and_relaunch(self):
        self.run_script(
            'file example.txt "hello\\n"\n'
            'launch example.txt --session\n'
            'expect-all --timeout 45\n'
            '  expect screen() "Parent"\n'
            '  expect-not screen() "other"\n'
            '  expect file("example.txt") equals "hello\\n"\n'
            'end\n'
            'type Alt+Q\nexpect app() stopped\nlaunch --session\nexpect screen() "Parent"\n')
        self.assertEqual(len(self.fixture.sessions), 2)
        self.assertTrue(all(s.closed for s in self.fixture.sessions))
        self.assertIn(("wait", 45.0), self.fixture.sessions[0].events)

    def test_expect_not_inverts_the_whole_comparison(self):
        self.run_script(
            'file example.txt "saved"\nlaunch\n'
            'expect-all\n'
            '  expect-not screen(:3) "same" --count 1\n'
            '  expect-not file("example.txt") equals "changed"\n'
            'end\n')
        with self.assertRaisesRegex(ScriptError, 'expect-not file'):
            self.run_script('launch\nexpect-not file("example.txt") equals "saved"\n')

    def test_expect_not_process_uses_the_absence_observation_window(self):
        with patch.object(FakeSession, "expect_process", create=True) as observe:
            self.run_script('launch\nexpect-not process("tsserver.js") running --timeout 2\n')
            observe.assert_called_once_with("tsserver.js", False, 2)

    def test_mouse_and_region_use_terminal_cells(self):
        app = SimpleNamespace(screen=SimpleNamespace(display=["界abc"]))
        self.assertEqual(Locator().find(app, "a"), (0, 2))
        self.assertEqual(list(Locator(right=3).rows(app)), [(0, 0, "界a")])
        self.assertEqual(list(Locator(left=3).rows(app)), [(0, 2, "abc")])
        self.assertEqual(list(Locator(left=2, right=4).rows(app)), [(0, 2, "ab")])
        self.assertEqual(Locator(left=3, right=4).find(app, "b"), (0, 3))

    def test_cursor_matches_visible_cell_and_style(self):
        terminal = TerminalScreen(20, 4)
        terminal.feed("界hit hit".encode() + b"\x1b[1;7H\x1b[4 q\x1b[?25h")
        interpreter = Interpreter(self.fixture)
        interpreter.app = SimpleNamespace(screen=terminal.screen, terminal=terminal)
        steps = self.parse(
            'launch\nexpect-all\n'
            '  expect screen(:1,text="hit") has-cursor .steady-underline\n'
            '  expect screen(ltrb=[7,1,7,1]) has-cursor .underline\n'
            '  expect-not screen(:2) has-cursor\n'
            '  expect-not screen(:1, text="界") has-cursor\n'
            '  expect-not screen() has-cursor .blinking-underline\nend\n'
            'expect-not screen() has-cursor\n')
        for step in steps[1].children:
            self.assertTrue(interpreter.predicate(step), step.source)
        terminal.feed(b"\x1b[?25l")
        self.assertTrue(interpreter.predicate(steps[2]))
        self.assertFalse(interpreter.predicate(steps[1].children[0]))
        for invalid in ('steady-bar', '.circle', '--style bar', '.bar .block'):
            with self.assertRaises(ScriptError):
                self.parse(f'launch\nexpect screen() has-cursor {invalid}\n')
        literal = self.parse('launch\nexpect screen() "has-cursor"\n')[1]
        self.assertEqual((literal.command, literal.args), ("expect", ["has-cursor"]))

    def test_drag_spans_the_matched_terminal_cells(self):
        with patch.object(FakeSession, "drag", Session.drag, create=True):
            self.run_script('launch\ndrag .picker:2, text="界pick"\n')
        self.assertIn(("send", ("\x1b[<0;13;4M", "\x1b[<32;19;4M", "\x1b[<0;19;4m")),
                      self.fixture.sessions[0].events)

    def test_hover_action_sends_sgr_motion_without_buttons(self):
        self.run_script('launch\nhover text="Ready"\n')
        self.assertIn(("hover", 3, 6), self.fixture.sessions[0].events)
        sent = []
        session_obj = Session.__new__(Session)
        session_obj.send = lambda *keys: sent.extend(keys)
        session_obj.hover(3, 6)
        self.assertEqual(sent, ["\x1b[<35;7;4M"])

    def test_scroll_action_sends_sgr_wheel_events(self):
        self.run_script(
            'launch\n'
            'scroll text="Ready" down\n'
            'scroll ltrb=[7,4,,], text="Ready" up 3 --timeout 5\n')
        session = self.fixture.sessions[0]
        self.assertIn(("scroll", 3, 6, "down", 1), session.events)
        self.assertIn(("scroll", 3, 6, "up", 3), session.events)
        self.assertIn(("wait", 5.0), session.events)

        sent = []
        session_obj = Session.__new__(Session)
        session_obj.send = lambda *keys: sent.extend(keys)
        session_obj.scroll(3, 6, "up", 2)
        session_obj.scroll(3, 6, "down", 1)
        session_obj.scroll(0, 0, "left", 1)
        session_obj.scroll(0, 0, "right", 1)
        self.assertEqual(sent, [
            "\x1b[<64;7;4M", "\x1b[<64;7;4M",
            "\x1b[<65;7;4M",
            "\x1b[<66;1;1M",
            "\x1b[<67;1;1M",
        ])

    def test_ltrb_filter_restricts_rectangle_and_allows_open_edges(self):
        app = SimpleNamespace(screen=SimpleNamespace(display=[
            "row1 header",
            "01234567890",
            "left  right",
            "end   footer",
        ]))
        self.assertEqual(
            list(Locator.parse(ltrb=(1, 2, 10, 4)).rows(app)),
            [(1, 0, "0123456789"), (2, 0, "left  righ"), (3, 0, "end   foot")],
        )
        self.assertEqual(
            list(Locator.parse(ltrb=(7, 3, None, None)).rows(app)),
            [(2, 6, "right"), (3, 6, "footer")],
        )
        self.assertEqual(
            list(Locator.parse(ltrb=(None, 2, 5, 3)).rows(app)),
            [(1, 0, "01234"), (2, 0, "left ")],
        )
        self.assertEqual(
            list(Locator.parse(":2", ltrb=(3, None, 6, None)).rows(app)),
            [(1, 2, "2345")],
        )
        self.run_script(
            'launch\n'
            'expect screen(ltrb=[7,4,,]) "Ready"\n'
            'expect-not screen(ltrb=[,1,5,2]) "Ready"\n'
            'scroll ltrb=[7,4,,], text="Ready" up 3\n')
        session = self.fixture.sessions[0]
        self.assertIn(("scroll", 3, 6, "up", 3), session.events)

    def test_pane_locators_and_match_background(self):
        app = Session.__new__(Session)
        terminal = TerminalScreen(36, 6)
        app.screen = terminal.screen
        interpreter = Interpreter(self.fixture)
        interpreter.app = app

        def draw(width):
            terminal.feed(b"\x1b[2J\x1b[H")
            right = app.screen.columns - width - 6
            for y, line in enumerate([
                "   ╭" + "─" * width + "╮╭" + "─" * (right - 1) + "╮",
                "   │" + "界hit hit".ljust(width - 1) + "││hit",
                "   ╰" + "─" * width + "╯╰" + "─" * (right - 1) + "╯",
            ], 1):
                terminal.feed(f"\x1b[{y};1H{line}".encode())
            terminal.feed(b"\x1b[2;7H\x1b[48;2;18;86;171m\x1b[38;2;255;0;0mhit\x1b[0m ")
            terminal.feed(b"\x1b[48;2;18;86;171mhi\x1b[0mt")

        for width, columns in [(10, 36), (16, 56)]:
            app.screen.resize(6, columns)
            draw(width)
            self.assertEqual(Locator.parse(".sidebar").find(app, "hit"), (1, 6))
            self.assertEqual(Locator.parse(".editor").find(app, "hit"), (1, width + 6))
            for step in self.parse(
                    'launch\nexpect screen(.sidebar) "hit" --count 2\n'
                    'expect screen(.sidebar) "hit" --bg "#1256AB" --count 1\n'
                    'expect screen(.sidebar) "hit" --fg "#ff0000" --bg "#1256ab" --count 1\n'
                    'expect-not screen(.editor) "hit" --fg "#ff0000"\n'
                    'expect-not screen(.editor) "hit" --bg "#1256ab"\n'
                    'expect-not screen(.editor, on-row="界") "hit"\n')[1:]:
                self.assertTrue(interpreter.predicate(step), step.source)
        with self.assertRaisesRegex(ScriptError, "RGB color"):
            self.parse('launch\nexpect screen(.editor) "hit" --bg red\n')

    def test_picker_locator_uses_visible_result_cells(self):
        terminal = TerminalScreen(32, 6)
        for y, line in enumerate([
            "界    ╭────────────╮",
            "      │query       │",
            "query │界Save      │Save",
            "      │Save As     │",
            "      ╰────────────╯",
            "editor Save",
        ], 1):
            terminal.feed(f"\x1b[{y};1H{line}".encode())
        session = Session.__new__(Session)
        session.screen = terminal.screen
        picker = Locator.parse(".picker")
        self.assertIsNone(picker.find(session, "query"))
        self.assertIsNone(picker.find(session, "editor"))
        self.assertEqual(picker.find(session, "Save"), (2, 9))
        self.assertEqual(Locator.parse(".picker:last").find(session, "Save"), (3, 7))
        self.assertIsNone(Locator.parse(".picker:3").find(session, "Save"))
        self.assertEqual(Locator.parse(":2").find(session, "query"), (1, 7))
        _, step = self.parse('launch\nexpect screen() ".picker"\n')
        self.assertEqual((step.locator, step.args), (Locator(), [".picker"]))

    def test_status_region_follows_terminal_height(self):
        app = SimpleNamespace(screen=SimpleNamespace(display=["Ln 1 in editor", "Ln 1, Col 1"]))
        status = Locator.parse(".status")
        self.assertEqual(status.find(app, "Ln 1"), (1, 0))
        self.assertIsNone(status.find(app, "editor"))
        app.screen.display.insert(1, "another editor row")
        self.assertEqual(status.find(app, "Col 1"), (2, 6))
        app.screen.display = ["Ln 1 in editor"]
        self.assertIsNone(status.find(app, "Ln 1"))

    def test_click_defaults_to_the_screen_and_preserves_quoted_targets(self):
        self.run_script('launch\nclick text="Ready"\nclick text="Ready" --right\n')
        self.assertIn(("right-click", 3, 6, 1), self.fixture.sessions[0].events)
        self.assertIn(("click", 3, 6, 1), self.fixture.sessions[0].events)
        for target in (".picker", ":2", "on-row=stockCount"):
            with self.subTest(target=target):
                _, step = self.parse(f'launch\nclick text="{target}"\n')
                self.assertEqual((step.locator, step.args), (Locator(), [target]))

    def test_click_count_repeats_the_click_gesture(self):
        self.run_script('launch\nclick text="Ready" --count 3\n')
        self.assertIn(("click", 3, 6, 3), self.fixture.sessions[0].events)

    def test_click_count_sends_one_multi_click_gesture(self):
        with patch.object(FakeSession, "click", Session.click, create=True):
            self.run_script('launch\nclick text="Ready" --count 3\n')
        press = "\x1b[<0;7;4M"
        release = "\x1b[<0;7;4m"
        self.assertIn(("send", tuple(event for _ in range(3) for event in (press, release))),
                      self.fixture.sessions[0].events)

    def test_row_filter_selects_the_same_match_for_assertions_and_clicks(self):
        with patch.object(FakeSession, "picker_rows", return_value=[
                (2, 8, "other: 42"), (3, 8, 'stock, "count" (left): 42')]):
            self.run_script(
                'launch\n'
                'expect screen(.picker, on-row="stock, \\"count\\" (left)") "42" --count 1\n'
                'expect-not screen(.picker, on-row="stock, \\"count\\" (left)") "other"\n'
                'click .picker, on-row="stock, \\"count\\" (left)", text="42"\n')
        self.assertIn(("click", 3, 8 + len('stock, "count" (left): '), 1), self.fixture.sessions[0].events)

    def test_named_terminal_keys(self):
        self.assertEqual(key_bytes("F1"), b"\x1b[11~")
        self.assertEqual(key_bytes("Shift+Tab"), b"\x1b[Z")
        self.assertEqual(key_bytes("Ctrl+Left"), b"\x1b[1;5D")
        self.assertEqual(key_bytes("Ctrl+Shift+F12"), b"\x1b[24;6~")
        with self.assertRaises(ValueError):
            key_bytes("Ctrl+Shift+A")

    def test_quoted_assertion_subjects_are_literal_text(self):
        for name in ("file", "git", "all", "row", "extension-host", "log", "process", "children"):
            with self.subTest(name=name):
                _, step = self.parse(f'launch\nexpect screen() "{name}"\n')
                self.assertEqual((step.command, step.args), ("expect", [name]))

    @unittest.skipIf(os.name == "nt", "Windows filenames cannot contain quotes")
    def test_file_subject_preserves_the_quoted_argument(self):
        self.run_script(
            'file "--a (b), \\"c\\".ts" "value\\n"\n'
            'launch\n'
            'expect file( "--a (b), \\"c\\".ts" ) equals "value\\n"\n')

    def test_failure_has_source_location_and_closes_session(self):
        with self.assertRaisesRegex(ScriptError, r"test\.e2e:3: expect .*missing"):
            self.run_script('launch\nexpect screen() "Parent"\nexpect screen() "missing"\n')
        session = self.fixture.sessions[0]
        self.assertTrue(session.closed)
        self.assertIsInstance(session.error, ScriptError)

    def test_group_failure_reports_child_lines(self):
        with self.assertRaisesRegex(ScriptError, r"line 4: expect screen\(\) .missing."):
            self.run_script('launch\nexpect-all\nexpect screen() "Parent"\nexpect screen() "missing"\nend\n')
        self.assertTrue(self.fixture.sessions[0].closed)

    def test_invalid_scripts(self):
        examples = [
            ('launch\ninstall-extension pub.name\n', "closed session"),
            ('install-extension ../evil.vsix\nlaunch\n', "expected publisher.name"),
            ('install-extension pub.name@\nlaunch\n', "expected publisher.name"),
            ('launch\nexpect children() stopped\n', "confirmed app exit"),
            ('launch\nexpect-not app() suspended\n', "opposite app state"),
            ('expect app() suspended\nlaunch\n', "no active session"),
            ('launch\nexpect all()\n', "unknown assertion subject"),
            ('expect-not process("tsserver.js") running\nlaunch\n', "confirmed app exit"),
            ('launch\nunknown-command\n', "unknown command"),
            ('launch\nexpect file "x" equals "text"\n', "expected a subject call"),
            ('launch\nexpect .status "TypeScript"\n', "expected a subject call"),
            ('launch\nexpect-not "error"\n', "expected a subject call"),
            ('launch\nclick on-row="stockCount", text="42"--timeout 1\n', "expected whitespace after locator"),
            ('launch\nexpect file() equals "text"\n', "requires an argument"),
            ('launch\nexpect file("x" equals "text"\n', "after subject argument"),
            ('launch\nexpect file("x", "y") equals "text"\n', "after subject argument"),
            ('launch\nexpect file("x")equals "text"\n', "whitespace after subject call"),
            ('launch\nexpect children("x") stopped\n', "takes no argument"),
            ('launch\nexpect unknown() "text"\n', "unknown assertion subject"),
            ('launch\nclick file("x") "text"\n', 'expected text="..." target'),
            ('launch\nclick "Ready"\n', 'expected text="..." target'),
            ('launch\nclick .picker "Open"\n', 'expected text="..." target'),
            ('launch\nclick on-row="a", text="b", text="c"\n', "duplicate screen filter 'text'"),
            ('launch\nclick text=""\n', "screen text cannot be empty"),
            ('launch\nexpect screen(text="a") "b"\n', "requires has-cursor"),
            ('launch\nexpect-file x "text"\n', "unknown command"),
            ('launch\nexpect file("x") contains "text"\n', "requires 'equals'"),
            ('launch\nexpect log("x") equals "text"\n', "requires 'contains'"),
            ('launch\nexpect git() push\n', "unknown assertion"),
            ('launch\nexpect process("tsserver.js") idle\n', "expected process state"),
            ('launch\nexpect row(.picker) equals saved\n', "single row locator"),
            ('launch\npress Enter\n', "unknown command"),
            ('launch\ncommand "Save"\n', "unknown command"),
            ('launch\nquick-open file.txt\n', "unknown command"),
            ('launch\ntype "text" Ctrl+Unsupported\n', "unknown key"),
            ('launch\nexpect screen() "unterminated\n', "Unterminated string"),
            ('launch\nexpect screen() "x" --timeout nan\n', "finite and positive"),
            ('launch --cols 0\n', "expected integer"),
            ('launch\nexpect screen(:0) x\n', "expected integer"),
            ('launch\nclick .unknown, text="x"\n', "invalid screen locator"),
            ('launch\nexpect screen(.picker:abc) x\n', "invalid screen locator"),
            ('launch\nexpect screen() x --count -1\n', "expected integer"),
            ('launch\nexpect screen(from-row=2) x\n', "unknown or duplicate screen filter"),
            ('launch\nexpect screen(from-col=2) x\n', "unknown or duplicate screen filter"),
            ('launch\nexpect screen(max-col=10) x\n', "unknown or duplicate screen filter"),
            ('launch\nscroll text="Parent" sideways\n', "expected scroll direction"),
            ('launch\nscroll text="Parent" down 0\n', "expected integer >= 1"),
            ('launch\nscroll text="Parent" down --count 3\n', "unknown or duplicate option --count"),
            ('launch\nscroll text="Parent" down 1 2\n', "wrong number of arguments"),
            ('launch\nscroll text="" down\n', "screen text cannot be empty"),
            ('launch\nscroll text="Parent"\n', "wrong number of arguments"),
            ('launch\nscroll "Ready" down\n', 'expected text="..." target'),
            ('launch\nscroll ltrb=[,4,68,] "## Section 01" down\n', 'expected text="..." target'),
            ('launch\nexpect screen(ltrb=[1,2,3]) x\n', "4 comma-separated slots"),
            ('launch\nexpect screen(ltrb=[,,,]) x\n', "at least one bound"),
            ('launch\nexpect screen(ltrb=[5,1,3,2]) x\n', "left cannot exceed right"),
            ('launch\nexpect screen(ltrb=[1,4,5,2]) x\n', "top cannot exceed bottom"),
            ('launch\nexpect screen(ltrb=[1,2,3,4) x\n', "unterminated bracketed value"),
            ('launch\nexpect screen(ltrb=1,2,3,4) x\n', "formatted as \\[left,top,right,bottom\\]"),
            ('launch\nexpect screen(:2, ltrb=[1,2,3,4]) x\n', "cannot be combined"),
            ('launch\nclick on-row="a", on-row="b", text="x"\n', "duplicate screen filter"),
            ('launch\nexpect screen(unknown="a") x\n', "unknown or duplicate screen filter"),
            ('launch\nclick unknown="a", text="x"\n', "unknown or duplicate screen filter"),
            ('launch\nclick text="x" --on-row "a"\n', "unknown or duplicate option"),
            ('launch\nclick text="x" --count 0\n', "expected integer >= 1"),
            ('launch\nclick text="x" --count nope\n', "invalid literal"),
            ('launch\nclick text="x" --count\n', "missing value"),
            ('launch\nexpect screen() x --unknown 1\n', "unknown or duplicate option"),
            ('launch\nexpect screen() x --timeout\n', "missing value"),
            ('launch\nexpect screen() x --timeout 1 --timeout 2\n', "duplicate option"),
            ('file ../outside "bad"\nlaunch\n', "relative fixture path"),
            ('launch /tmp/outside\n', "relative fixture path"),
            ('file x <<EOF\nabc\nlaunch\n', "missing heredoc terminator"),
            ('settings []\nlaunch\n', "JSON object"),
            ('type Enter\nlaunch\n', "active session"),
            ('launch\nlaunch\n', "wait for the active session"),
            ('quit\nlaunch\n', "unknown command"),
            ('launch\nsettings {}\n', "closed session"),
            ('launch\nend\n', "unexpected end"),
            ('launch\nexpect-all\nend\n', "empty expect-all"),
            ('launch\nexpect-all\nexpect screen() x\n', "missing end"),
            ('launch\nexpect-all\ntype Enter\nend\n', "only assertions"),
            ('launch\nexpect-all\nexpect screen() x --timeout 1\nend\n', "individual timeouts"),
            ('launch\nexpect row(:2) equals unknown\n', "unknown remembered row"),
            ('file x "data"\n', "must launch Minecode"),
        ]
        for source, message in examples:
            with self.subTest(source=source):
                if os.name == "nt" and source == "launch /tmp/outside\n":
                    # `/tmp/...` is not an absolute path on Windows.
                    continue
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
        valid.write_text('launch\nexpect screen() Parent\n')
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



@unittest.skipUnless(os.name == "nt", "Windows path resolution")
class FixturePathTests(unittest.TestCase):
    def test_resolve_escape_falls_back_to_lexical_path(self):
        with tempfile.TemporaryDirectory() as root:
            base = Path(root).resolve()
            (base / "src").mkdir()
            (base / "src/alpha.txt").write_bytes(b"x")
            real_resolve = Path.resolve

            def fake(self, strict=False):
                resolved = real_resolve(self, strict=strict)
                if self.name == "alpha.txt":
                    return Path("C:/outside/alpha.txt")
                return resolved

            with patch.object(Path, "resolve", fake):
                self.assertEqual(fixture_path(base, "src/alpha.txt"),
                                 base / "src/alpha.txt")


if __name__ == "__main__":
    unittest.main()
