"""POSIX installed-TUI smoke test. Run zig build and zig build host first."""
import fcntl
import os
from pathlib import Path
import pty
import select
import struct
import subprocess
import tempfile
import termios
import time

HOST = Path(__file__).resolve().parent
EDITOR = HOST.parent / "zig-out/bin/minecode"


def run(root):
    profile = root / "profile"
    (profile / "User").mkdir(parents=True)
    (profile / "User/settings.json").write_text(
        '{"editor.quickSuggestions":false,"editor.wordBasedSuggestions":"off"}'
    )
    source = root / "example.py"
    source.touch()
    events = root / "events"
    events.touch()
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 140, 0, 0))
    env = {
        "HOME": str(root), "XDG_CONFIG_HOME": str(root / "config"),
        "PATH": os.environ["PATH"], "TERM": "xterm-256color",
        "MINECODE_COPILOT_SERVER": str(HOST / "test-fixtures/copilot-server.cjs"),
        "COPILOT_TEST_EVENTS": str(events),
    }
    process = subprocess.Popen([EDITOR, "--user-data-dir", profile, source],
                               cwd=root, env=env, stdin=slave, stdout=slave, stderr=slave)
    os.close(slave)

    def wait_for(predicate):
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            if predicate():
                return
            if process.poll() is not None:
                break
            if select.select([master], [], [], 0.1)[0]:
                os.read(master, 65536)
        raise AssertionError(f"Editor exit={process.poll()}, server events={events.read_text()!r}")

    try:
        wait_for(lambda: "initialize" in events.read_text())
        # Registration and document mirroring finish asynchronously at startup.
        # A second edit after a presented suggestion also exercises didChange.
        os.write(master, b"val")
        wait_for(lambda: "shown val = 42" in events.read_text())
        os.write(master, b"ue")
        wait_for(lambda: "shown value = 42" in events.read_text())
        assert "changed value" in events.read_text() and "focused" in events.read_text()
        os.write(master, b"\t")
        wait_for(lambda: "github.copilot.didAcceptCompletionItem fixture" in events.read_text())
        os.write(master, b"\x13")
        wait_for(lambda: source.read_text() == "value = 42")
        os.write(master, b"\x1a\x13")
        wait_for(lambda: source.read_text() == "value")

        # A cursor move requests the next edit; Tab accepts it at the target
        # range and the provider's acceptance command is forwarded.
        shown = events.read_text().count("shownEdit const value = 1")
        os.write(master, b"\x1b[D\x1b[C")
        wait_for(lambda: events.read_text().count("shownEdit const value = 1") > shown)
        os.write(master, b"\t\x13")
        wait_for(lambda: source.read_text() == "const value = 1")
        wait_for(lambda: "github.copilot.didAcceptNextEditSuggestionItem fixture-nes" in events.read_text())
        os.write(master, b"\x1a\x13")
        wait_for(lambda: source.read_text() == "value")

        # Rejection is reported as the documented ignore command.
        shown = events.read_text().count("shownEdit const value = 1")
        os.write(master, b"\x1b[D\x1b[C")
        wait_for(lambda: events.read_text().count("shownEdit const value = 1") > shown)
        os.write(master, b"\x1b")
        wait_for(lambda: "github.copilot.didIgnoreNextEditSuggestionItem" in events.read_text())

        # Tab jumps to an edit outside the cursor first, then accepts it.
        shown = events.read_text().count("shownEdit const ")
        os.write(master, b"\x1b[D\x1b[C")
        wait_for(lambda: events.read_text().count("shownEdit const ") > shown)
        os.write(master, b"\t")
        time.sleep(0.2)
        assert source.read_text() == "value"
        os.write(master, b"\t\x13")
        wait_for(lambda: source.read_text() == "const value")
        os.write(master, b"\x1a\x13")
        wait_for(lambda: source.read_text() == "value")

        os.write(master, b"\x1b[H+")
        wait_for(lambda: "shown + 2 + value" in events.read_text())
        os.write(master, b"\t\x13")
        wait_for(lambda: source.read_text() == "+ 2 + value")
        os.write(master, b"\x1a\x13")
        wait_for(lambda: source.read_text() == "+value")
        os.write(master, b"\x1b[H~")
        wait_for(lambda: "shown ~result" in events.read_text())
        os.write(master, b"\t\x13")
        wait_for(lambda: source.read_text() == "~result")
        os.write(master, b"\x1a\x13")
        wait_for(lambda: source.read_text() == "~+value")
        os.write(master, b"\x11")
        while process.poll() is None:
            if select.select([master], [], [], 0.1)[0]:
                os.read(master, 65536)
        process.wait(timeout=15)
        assert process.returncode == 0
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=40)
        os.close(master)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as temp:
        run(Path(temp))
    print("Copilot inline completion, acceptance notification and undo passed")
