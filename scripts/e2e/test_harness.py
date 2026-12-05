"""Tests for observing current frames, independent of the Minecode process."""
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

from terminal import Fixture, ProcessTree, Session, TerminalScreen


class TerminalScreenTests(unittest.TestCase):
    def test_incremental_frames_replace_previous_content(self):
        terminal = TerminalScreen(20, 3)
        terminal.feed(b"\x1b[?2026h\x1b[1;1Hfirst\x1b[2;1Hpreserved\x1b[?2026l")
        self.assertEqual(terminal.frames, 1)
        self.assertIn("first", terminal.screen.display[0])
        terminal.feed(b"\x1b[?2026h\x1b[1;1H\x1b[2Knew\x1b[?2026l")
        self.assertNotIn("first", terminal.screen.display[0])
        self.assertIn("new", terminal.screen.display[0])
        self.assertIn("preserved", terminal.screen.display[1])
        self.assertEqual(terminal.frames, 2)

    def test_split_frame_markers_and_utf8(self):
        terminal = TerminalScreen(20, 3)
        terminal.feed(b"\x1b[?202")
        terminal.feed(b"6h\x1b[1;1H" + "界".encode()[:1])
        self.assertTrue(terminal.pending)
        terminal.feed("界".encode()[1:] + b"\x1b[?2026")
        self.assertTrue(terminal.pending)
        terminal.feed(b"l")
        self.assertFalse(terminal.pending)
        self.assertEqual(terminal.frames, 1)
        self.assertIn("界", terminal.screen.display[0])

    def test_extended_underline_is_not_printed_as_text(self):
        terminal = TerminalScreen(20, 2)
        terminal.feed(b"before \x1b[4:")
        terminal.feed(b"3mvalue\x1b[0m")
        self.assertEqual(terminal.screen.display[0].strip(), "before value")
        self.assertTrue(terminal.screen.buffer[0][7].underscore)

    def test_close_does_not_signal_a_reaped_process_group(self):
        session = Session.__new__(Session)
        session.process = Mock()
        session.process.poll.return_value = 0
        session.master = 123
        with patch("terminal.os.killpg") as kill_group, patch("terminal.os.close") as close:
            session.close()
            kill_group.assert_not_called()
            close.assert_called_once_with(123)

    def test_command_selects_exact_result_instead_of_first_fuzzy_match(self):
        session = Session.__new__(Session)
        session.screen = Mock(columns=80, display=[" " * 10 + "╭" + "─" * 58 + "╮"])
        session.picker_rows = Mock(return_value=[
            "│View: Close All Editor Groups  Ctrl K Ctrl Shift W│",
            "│View: Close All Editors in Group                  │",
            "│View: Close Editor Group ⚙                         │",
        ])
        session.quick_open = Mock()
        session.wait = lambda predicate, _: self.assertTrue(predicate())
        session.click = Mock()
        session.command("Close Editor Group")
        session.quick_open.assert_called_once_with(">Close Editor Group")
        session.click.assert_called_once_with(4, 17)


class ProcessTreeTests(unittest.TestCase):
    def test_reparented_server_is_still_checked_after_quit(self):
        with patch("terminal.psutil.Process") as editor:
            tree = ProcessTree(41)
        server = Mock(pid=42)
        server.name.return_value = "node"
        server.cmdline.return_value = ["node", "/fixture/deps/typescript/lib/tsserver.js", "--syntaxOnly"]
        editor.return_value.children.side_effect = [[server], []]
        tree.observe()
        tree.observe()
        for match in ("node", "tsserver.js", "typescript/lib/tsserver.js", "--syntaxOnly"):
            self.assertEqual(tree.running(match), [server])
        self.assertFalse(tree.running("server.js"))
        with self.assertRaisesRegex(AssertionError, "survived editor exit: 42"):
            tree.expect_stopped(None, timeout=0)
        server.kill.assert_not_called()
        server.is_running.return_value = False
        tree.expect_stopped("tsserver.js", timeout=0)
        tree.cleanup()
        server.kill.assert_not_called()

    def test_absence_fails_if_a_server_starts_during_observation(self):
        session = Session.__new__(Session)
        session.pump = Mock()
        session.process = Mock()
        session.process.poll.return_value = None
        session.process_tree = Mock()
        session.process_tree.running.side_effect = [[], [Mock()]]
        with self.assertRaisesRegex(AssertionError, "Unexpected running process"):
            session.expect_process("tsserver.js", False, timeout=1)
        self.assertEqual(session.process_tree.observe.call_count, 2)


class FixtureLaunchTests(unittest.TestCase):
    def test_workspace_and_file_only_arguments(self):
        with TemporaryDirectory() as root:
            root = Path(root).resolve()
            fixture = Fixture(root, None, root / "artifacts")
            readme = fixture.file("README.md", "# Example\n")
            with patch("terminal.Session") as session:
                fixture.launch(readme)
                self.assertEqual(session.call_args.args[1], [fixture.workspace, readme])
                fixture.launch(readme, no_workspace=True)
                self.assertEqual(session.call_args.args[1], [Path("README.md")])


if __name__ == "__main__":
    unittest.main()
