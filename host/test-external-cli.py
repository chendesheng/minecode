"""Check GitHub publishing and private port forwarding with offline CLI fixtures."""
import os
from pathlib import Path

from smoke_install import add_e2e_driver, arguments, run_workflow


def run(fixture, tool):
    source = fixture.file("sample.txt", "ExternalCliFixture\n")
    bin_dir = fixture.root / "bin"
    bin_dir.mkdir()
    program = bin_dir / tool
    program.write_text(
        "#!/bin/sh\npwd > \"$FIXTURE_DIR/cwd\"\nprintf '%s\\n' \"$@\" > \"$FIXTURE_DIR/args\"\n"
        "trap 'echo stopped > \"$FIXTURE_DIR/stopped\"; exit 0' INT\n"
        "echo cli-fixture-ready\nwhile :; do sleep 1; done\n"
    )
    program.chmod(0o700)
    fixture.env.update(FIXTURE_DIR=str(fixture.root),
                       PATH=str(bin_dir) + os.pathsep + fixture.env["PATH"])
    with fixture.launch(source) as app:
        app.expect("ExternalCliFixture")
        label = "Publish to GitHub" if tool == "gh" else "Forward a Port"
        app.send(CTRL_P, ">" + label)
        app.pick_result(label)
        app.send(ENTER)
        if tool == "devtunnel":
            app.expect("Port number or address")
            app.send("43127", b"\r")
        app.expect("cli-fixture-ready")
        args = (fixture.root / "args").read_text().splitlines()
        assert args == (["repo", "create"] if tool == "gh" else ["host", "-p", "43127"]), args
        assert Path((fixture.root / "cwd").read_text().strip()).resolve() == fixture.workspace
        app.send(b"\x03")
        app.wait(lambda: (fixture.root / "stopped").exists(), "CLI fixture stopped", timeout=10)


if __name__ == "__main__":
    args = arguments()
    add_e2e_driver()
    from terminal import CTRL_P, ENTER, Installation

    installation = Installation(args.install_dir)
    for tool in ("gh", "devtunnel"):
        run_workflow(installation, tool, lambda fixture: run(fixture, tool))
        print(f"{tool} command, workspace and stop verified")
