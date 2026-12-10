"""Black-box POSIX PTY driver for the installed Minecode launcher."""
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import time

import psutil
import pyte

ENTER = b"\r"
ESC = b"\x1b"
CTRL_P = b"\x10"
CTRL_S = b"\x13"
ALT_Q = ESC + b"q"
UP = b"\x1b[A"
DOWN = b"\x1b[B"
LEFT = b"\x1b[D"
RIGHT = b"\x1b[C"
HOME = b"\x1b[H"
END = b"\x1b[F"
WHEEL_CODES = {"up": 64, "down": 65, "left": 66, "right": 67}


class TerminalScreen:
    """Track the live terminal buffer, including split synchronized frames."""
    marker = re.compile(rb"\x1b\[\?2026([hl])")
    # Sequences emitted by the renderer that pyte doesn't model.
    extended_sgr = {f"\x1b[4:{n}m".encode() for n in range(2, 6)}
    cursor_styles = {
        b"\x1b[ q": "default", b"\x1b[0 q": "default",
        b"\x1b[1 q": "blinking-block", b"\x1b[2 q": "steady-block",
        b"\x1b[3 q": "blinking-underline", b"\x1b[4 q": "steady-underline",
        b"\x1b[5 q": "blinking-bar", b"\x1b[6 q": "steady-bar",
    }
    sequences = extended_sgr | cursor_styles.keys()
    sequence_pattern = re.compile(b"|".join(re.escape(seq) for seq in sequences))
    prefixes = {seq[:n] for seq in sequences for n in range(1, len(seq))}
    max_prefix = max(map(len, prefixes))

    def __init__(self, cols, rows):
        self.screen = pyte.Screen(cols, rows)
        self.stream = pyte.ByteStream(self.screen)
        self.pending = False
        self.frames = 0
        self.tail = b""
        self.ansi_tail = b""
        self.cursor_style = "default"

    def normalize_sequence(self, match):
        if match[0] in self.cursor_styles:
            self.cursor_style = self.cursor_styles[match[0]]
            return b""
        return b"\x1b[4m"

    def feed(self, data):
        # A PTY read can end in the middle of the synchronized-output marker.
        combined = self.tail + data
        for match in self.marker.finditer(combined):
            self.pending = match[1] == b"h"
            if not self.pending:
                self.frames += 1
        self.tail = combined[-7:]
        # Buffer partial DECSCUSR and extended underline sequences between reads.
        # Pyte handles cursor movement and visibility independently.
        data = self.ansi_tail + data
        self.ansi_tail = b""
        for length in range(min(len(data), self.max_prefix), 0, -1):
            if data[-length:] in self.prefixes:
                self.ansi_tail, data = data[-length:], data[:-length]
                break
        self.stream.feed(self.sequence_pattern.sub(self.normalize_sequence, data))


class Installation:
    def __init__(self, prefix, *, staged=False):
        self.prefix = Path(prefix).resolve(strict=True)
        self.launcher = self.prefix / "bin/minecode"
        self.package = self.launcher.resolve(strict=True).parent.parent
        if staged and self.package != self.prefix:
            raise ValueError(f"Launcher is outside the staged package: {self.launcher}")
        if not staged and not self.package.is_relative_to(self.prefix / "opt/minecode"):
            raise ValueError(f"Launcher is not inside the requested installation: {self.launcher}")
        for asset in ("share/minecode/extensions", "lib/minecode/extensionHost.mjs"):
            if not (self.package / asset).exists():
                raise ValueError(f"Required installed asset missing: {self.package / asset}")
        if not os.access(self.launcher, os.X_OK):
            raise ValueError(f"Launcher is not executable: {self.launcher}")


class Fixture:
    def __init__(self, root, installation, artifacts):
        self.root = root
        self.installation = installation
        self.artifacts = artifacts
        self.workspace = root / "workspace"
        self.profile = root / "profile"
        self.home = root / "home"
        self.extensions = root / "extensions"
        for directory in (self.workspace, self.profile / "User", self.home, self.extensions):
            directory.mkdir(parents=True)
        # Keep desktop URL opens inside the fixture and record their exact argument.
        helpers = root / "bin"
        helpers.mkdir()
        opener = helpers / ("open" if sys.platform == "darwin" else "xdg-open")
        opener.write_text(
            '#!/bin/sh\n[ "$#" -eq 1 ] || exit 1\n'
            'printf "<%s>\\n" "$1" >> "$MINECODE_E2E_OPEN_LOG"\n'
        )
        opener.chmod(0o755)
        self.settings({
            "workbench.iconMode": "plain",
            "files.autoSave": "off",
            "editor.quickSuggestions": False,
            "editor.wordBasedSuggestions": "off",
            "terminal.integrated.defaultProfile.linux": "bash",
            "terminal.integrated.defaultProfile.osx": "bash",
        })
        # Do not inherit user profiles, extension paths, credentials or Git
        # settings; only explicitly required process/locale settings.
        self.env = {
            "PATH": os.pathsep.join((str(helpers), os.environ["PATH"])), "HOME": str(self.home),
            "MINECODE_E2E_OPEN_LOG": str(self.profile / "logs/external-opens.log"),
            "XDG_CONFIG_HOME": str(self.home / "config"),
            "XDG_DATA_HOME": str(self.home / "data"),
            "XDG_CACHE_HOME": str(self.home / "cache"),
            "TERM": "xterm-256color", "COLORTERM": "truecolor",
            "LANG": "en_US.UTF-8", "SHELL": "/bin/bash",
            "BASH_SILENCE_DEPRECATION_WARNING": "1",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
        }
        if "TMPDIR" in os.environ:
            self.env["TMPDIR"] = os.environ["TMPDIR"]
        self.session_count = 0

    def settings(self, values):
        path = self.profile / "User/settings.json"
        settings = json.loads(path.read_text()) if path.exists() else {}
        settings.update(values)
        path.write_text(json.dumps(settings))

    def file(self, name, text):
        path = self.workspace / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def sh(self, script):
        """Run a POSIX shell script in the fixture workspace and environment."""
        result = subprocess.run(["/bin/sh", "-c", script], cwd=self.workspace,
                                env=self.env, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if result.returncode:
            raise AssertionError(f"shell script exited {result.returncode}\n{result.stdout}")
        return result.stdout

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.workspace,
                                       env=self.env, text=True, stderr=subprocess.STDOUT)

    def cli(self, *args):
        return [self.installation.launcher, "--user-data-dir", self.profile,
                "--extensions-dir", self.extensions, *args]

    def install_extension(self, spec, timeout):
        try:
            result = subprocess.run(self.cli("--install-extension", spec), cwd=self.workspace,
                                    env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True, timeout=timeout)
        except subprocess.TimeoutExpired as error:
            output = (error.stdout or b"").decode(errors="replace")
            raise AssertionError(f"Installation timed out after {timeout}s\n{output}") from error
        if result.returncode:
            raise AssertionError(f"Installer exited {result.returncode}\n{result.stdout}")
        # The CLI can return success for an already bundled extension. Require
        # the requested user installation in this fixture's actual inventory.
        inventory = self.extensions / "extensions.json"
        entries = json.loads(inventory.read_text()) if inventory.is_file() else []
        identifier, _, version = spec.partition("@")
        if not any(entry["identifier"]["id"].lower() == identifier.lower() and
                   (not version or version == "prerelease" or entry["version"] == version)
                   for entry in entries):
            raise AssertionError(f"{spec} missing from fixture extensions\n{result.stdout}")

    def launch(self, *files, cols=140, rows=40, session=False, no_workspace=False):
        self.session_count += 1
        args = ["--session", self.root / "session.json"] if session else []
        # The process still runs in the fixture directory, but file-only CLI
        # launches must not pass that directory as a workspace argument.
        targets = ([path.relative_to(self.workspace) for path in files]
                   if no_workspace else [self.workspace, *files])
        return Session(self, [*args, *targets], cols, rows,
                       self.artifacts / f"session-{self.session_count}")


class ProcessTree:
    """Track this editor's children by PID and creation time across reparenting."""

    def __init__(self, pid):
        self.editor = psutil.Process(pid)
        self.children = {}

    def observe(self):
        for child in self.editor.children(recursive=True):
            try:
                name = child.name()
                try:
                    self.children[child] = [name, *child.cmdline()]
                except psutil.AccessDenied:
                    # macOS can hide argv for a system helper even while its
                    # process name and lifetime are observable.
                    self.children.setdefault(child, [name])
            except psutil.NoSuchProcess:
                continue

    def running(self, match=None):
        alive = []
        for child, args in self.children.items():
            if match is not None and not any(arg == match or arg.endswith("/" + match) for arg in args):
                continue
            try:
                if child.is_running() and child.status() != psutil.STATUS_ZOMBIE:
                    alive.append(child)
            except psutil.NoSuchProcess:
                continue
        return alive

    def expect_stopped(self, match, timeout):
        deadline = time.monotonic() + timeout
        while alive := self.running(match):
            if time.monotonic() >= deadline:
                details = [f"{child.pid} {self.children[child]}" for child in alive]
                raise AssertionError("Processes survived editor exit: " + ", ".join(details))
            time.sleep(0.05)

    def cleanup(self):
        for child in self.running():
            try:
                child.kill()
            except psutil.NoSuchProcess:
                pass


class Session:
    def __init__(self, fixture, files, cols, rows, artifacts):
        self.fixture = fixture
        self.artifacts = artifacts
        self.terminal = TerminalScreen(cols, rows)
        self.screen = self.terminal.screen
        self.transcript = bytearray()
        self.inputs = []
        self.expected_crash = False
        self.master, slave = pty.openpty()
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            self.process = subprocess.Popen(
                fixture.cli(*files),
                cwd=fixture.workspace, env=fixture.env, stdin=slave,
                stdout=slave, stderr=slave, start_new_session=True)
        except BaseException:
            os.close(self.master)
            raise
        finally:
            os.close(slave)

        self.process_tree = ProcessTree(self.process.pid)

    @property
    def text(self):
        return "\n".join(self.screen.display)

    def pump(self, timeout=0.05):
        if not select.select([self.master], [], [], timeout)[0]:
            return
        # Drain everything already available before evaluating a predicate.
        # Bound each batch so a noisy child cannot starve the timeout.
        for _ in range(32):
            try:
                data = os.read(self.master, 65536)
            except OSError as error:
                if error.errno == errno.EIO:  # PTY slave closed
                    return
                raise
            if not data:
                return
            self.transcript.extend(data)
            self.terminal.feed(data)
            if not select.select([self.master], [], [], 0)[0]:
                return

    def wait(self, predicate, description, timeout=20):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.pump()
            if self.process.poll() is not None:
                raise AssertionError(f"Minecode exited {self.process.returncode}: {description}")
            if not self.terminal.pending and predicate():
                return
        raise AssertionError(f"Timed out: {description}\n{self.text}")

    def expect(self, text, timeout=20):
        self.wait(lambda: text in self.text, f"visible {text!r}", timeout)

    def absent(self, text, timeout=20):
        self.wait(lambda: text not in self.text, f"not visible {text!r}", timeout)

    def wait_host(self):
        log = self.fixture.profile / "logs/main.log"
        self.wait(lambda: log.exists() and "startup: extension-host-ready=" in log.read_text(),
                  "installed Node extension host ready", timeout=45)

    def send(self, *keys):
        data = b"".join(key.encode() if isinstance(key, str) else key for key in keys)
        self.inputs.append(repr(data))
        view = memoryview(data)
        while view:
            view = view[os.write(self.master, view):]

    def click(self, row, col, *, right=False, count=1):
        # SGR mouse coordinates are 1-based; screen coordinates are 0-based.
        # Repeated press/release pairs at one cell are one multi-click gesture
        # in the UI's click tracker.
        button = 2 if right else 0
        press = f"\x1b[<{button};{col + 1};{row + 1}M"
        release = f"\x1b[<{button};{col + 1};{row + 1}m"
        self.send(*(event for _ in range(count) for event in (press, release)))

    def hover(self, row, col):
        # SGR all-motion event with no button held.
        self.send(f"\x1b[<35;{col + 1};{row + 1}M")

    def drag(self, row, col, end_col):
        # SGR left press, motion with button held, then release at the endpoint.
        self.send(f"\x1b[<0;{col + 1};{row + 1}M", f"\x1b[<32;{end_col + 1};{row + 1}M",
                  f"\x1b[<0;{end_col + 1};{row + 1}m")

    def scroll(self, row, col, direction, count=1):
        # SGR mouse wheel coordinates are 1-based and have no release event.
        code = WHEEL_CODES[direction]
        event = f"\x1b[<{code};{col + 1};{row + 1}M"
        self.send(*(event for _ in range(count)))

    def locate(self, text):
        self.expect(text)
        for row, line in enumerate(self.screen.display):
            col = line.find(text)
            if col != -1:
                return row, col
        raise AssertionError(f"Missing {text!r}")

    def pane_rows(self, region):
        # The default PTY layout draws rounded frames around the primary
        # sidebar and editor group. The activity bar is outside those frames.
        screen = self.screen
        top = "".join(screen.buffer[0][x].data for x in range(screen.columns))
        frames = list(re.finditer("╭─+╮", top))
        if len(frames) == 1 and region == "editor":
            frame = frames[0]
        elif len(frames) == 2:
            if frames[0].start() > 0 and frames[1].end() == screen.columns:
                sidebar, editor = frames
            elif frames[0].start() == 0 and frames[1].end() < screen.columns:
                editor, sidebar = frames
            else:
                return []
            frame = sidebar if region == "sidebar" else editor
        else:
            return []
        left, right = frame.start(), frame.end() - 1
        rows = []
        for y in range(1, screen.lines):
            cells = screen.buffer[y]
            if cells[left].data == "╰" and cells[right].data == "╯":
                return rows
            rows.append((y, left + 1, "".join(cells[x].data for x in range(left + 1, right))))
        return []

    def picker_rows(self):
        # Quick Access is centered on the top row. Return result text with its
        # screen coordinates so assertions and mouse input use the same cells.
        top = self.screen.buffer[0]
        center = self.screen.columns // 2
        left = next((x for x in range(center - 1, -1, -1) if top[x].data == "╭"), None)
        right = next((x for x in range(center, self.screen.columns) if top[x].data == "╮"), None)
        if left is None or right is None:
            return []
        rows = []
        for y in range(2, self.screen.lines):
            cells = self.screen.buffer[y]
            if cells[left].data == "╰":
                return rows
            text = "".join(cells[x].data for x in range(left + 1, right))
            rows.append((y, left + 1, text))
        return []

    def pick_result(self, label, timeout=20):
        self.wait(lambda: any(label in text for _, _, text in self.picker_rows()),
                  f"picker result {label!r}", timeout)

    def resize(self, cols, rows):
        frames = self.terminal.frames
        self.screen.resize(lines=rows, columns=cols)
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        os.kill(self.process.pid, signal.SIGWINCH)
        self.wait(lambda: self.terminal.frames > frames, "repaint after terminal resize")

    def expect_process(self, match, present, timeout):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.pump()
            if self.process.poll() is not None:
                raise AssertionError("Editor exited while observing child processes")
            self.process_tree.observe()
            if self.process_tree.running(match):
                if present:
                    return
                raise AssertionError(f"Unexpected running process {match!r}")
        if present:
            raise AssertionError(f"Timed out waiting for child process {match!r}")

    def quit(self, timeout=15):
        # A terminal can split the two bytes of Alt+Q across reads; the app
        # then sees Escape followed by q and keeps running. Retry the chord
        # while pumping so a transient split cannot fail a test.
        deadline = time.monotonic() + timeout
        while self.process.poll() is None and time.monotonic() < deadline:
            self.send(ALT_Q)
            wake = min(deadline, time.monotonic() + 0.25)
            while self.process.poll() is None and time.monotonic() < wake:
                self.pump()
        self.wait_for_exit(0)

    def crash(self):
        # Only the disposable fixture process is killed. Do not run shutdown
        # handlers: recovery must use the already committed background backup.
        self.process_tree.observe()
        if self.process.poll() is not None:
            raise AssertionError("Fixture already stopped before crash")
        self.process.kill()
        if self.process.wait(timeout=10) != -signal.SIGKILL:
            raise AssertionError(f"Fixture did not terminate with SIGKILL: {self.process.returncode}")
        self.expected_crash = True
        self.process_tree.cleanup()

    def wait_for_exit(self, timeout):
        deadline = time.monotonic() + timeout
        while self.process.poll() is None and time.monotonic() < deadline:
            self.pump()
        if self.process.poll() != 0:
            raise AssertionError(f"Minecode did not quit cleanly: {self.process.poll()}")

    def dump(self):
        self.artifacts.mkdir(parents=True, exist_ok=True)
        (self.artifacts / "screen.txt").write_text(self.text)
        (self.artifacts / "terminal.ansi").write_bytes(self.transcript)
        (self.artifacts / "input.txt").write_text("\n".join(self.inputs))
        logs = self.fixture.profile / "logs"
        if logs.exists():
            shutil.copytree(logs, self.artifacts / "logs", dirs_exist_ok=True)

    def close(self):
        # The app normally owns and cleans up its Node and terminal children.
        # A bounded forced shutdown also cleans its process group on failures.
        try:
            if self.process.poll() is None:
                try:
                    self.quit(timeout=3)
                except (AssertionError, OSError):
                    self.terminate_group(signal.SIGTERM)
                    try:
                        self.process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        self.terminate_group(signal.SIGKILL)
                        self.process.wait()
        finally:
            os.close(self.master)

    def terminate_group(self, sig):
        # Never signal a PGID after the leader has been reaped: the OS can
        # reuse that identifier for an unrelated process group.
        if self.process.poll() is not None:
            return
        try:
            os.killpg(self.process.pid, sig)
        except ProcessLookupError:
            pass

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, traceback):
        try:
            if exc_type is not None:
                self.dump()
            elif self.process.poll() is None:
                try:
                    self.quit()
                except BaseException:
                    self.dump()
                    raise
            elif self.process.returncode != 0 and not self.expected_crash:
                self.dump()
                raise AssertionError(f"Minecode exited {self.process.returncode}")
        finally:
            self.close()
            if exc_type is not None:
                self.process_tree.cleanup()
