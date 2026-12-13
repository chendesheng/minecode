#!/usr/bin/env python3
"""Record Vim reference cassettes from a real Neovim.

Development-only. The committed cassettes are replayed by `zig build
test-oracle`; CI and normal builds never need Neovim installed.

Run through the virtualenv created by `scripts/oracle/setup.sh`:

    scripts/oracle/.venv/bin/python scripts/oracle/record_nvim.py --all
    scripts/oracle/.venv/bin/python scripts/oracle/record_nvim.py --check --all
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

from cassette_files import CassetteFileError, load_cases, tracked_names

try:
    import pynvim
except ImportError:  # pragma: no cover - developer guidance
    sys.exit(
        "pynvim is missing. Run scripts/oracle/setup.sh, then use "
        "scripts/oracle/.venv/bin/python to run this script."
    )

ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_DIR = ROOT / "src/vs/editor/contrib/vim/test/data/oracle"

NAMED = {
    "Esc": "<Esc>",
    "Escape": "<Esc>",
    "CR": "<CR>",
    "Enter": "<CR>",
    "Tab": "<Tab>",
    "BS": "<BS>",
    "Backspace": "<BS>",
    "Del": "<Del>",
    "Delete": "<Del>",
    "Space": "<Space>",
    "Up": "<Up>",
    "Down": "<Down>",
    "Left": "<Left>",
    "Right": "<Right>",
    "Home": "<Home>",
    "End": "<End>",
    "PageUp": "<PageUp>",
    "PageDown": "<PageDown>",
}


def nvim_key_sequence(nvim, tokens: list[str]) -> str:
    """Translate cassette key tokens into the literal bytes feedkeys executes.

    `feedkeys()` with the `x` flag is synchronous, unlike `nvim_input()`, whose
    typeahead is not consumed before the next RPC request. Special keys are
    represented by their terminal bytes (ESC, CR, TAB, control bytes); the
    `<...>` notation is not interpreted by feedkeys.
    """
    parts: list[str] = []
    for token in tokens:
        if len(token) == 1:
            parts.append(token)
            continue
        if not (token.startswith("<") and token.endswith(">")):
            raise SystemExit(f"invalid key token {token!r}: expected one character or <Name>")
        inner = token[1:-1]
        if inner in ("Esc", "Escape"):
            parts.append("\x1b")
        elif inner in ("CR", "Enter"):
            parts.append("\r")
        elif inner == "Tab":
            parts.append("\t")
        elif inner in ("BS", "Backspace"):
            parts.append("\x08")
        elif inner == "Space":
            parts.append(" ")
        elif inner == "lt":
            parts.append("<")
        elif inner in ("Up", "Down", "Left", "Right", "Home", "End", "Del", "Delete"):
            parts.append(nvim.api.replace_termcodes(token, True, False, True))
        elif len(inner) == 3 and inner[0] == "C" and inner[1] == "-":
            parts.append(chr(ord(inner[2].lower()) & 0x1F))
        elif len(inner) == 3 and inner[0] == "A" and inner[1] == "-":
            parts.append("\x1b" + inner[2])
        else:
            raise SystemExit(
                f"key token {token!r} is not supported by the synchronous recorder; "
                "use a literal byte-mapped key or extend nvim_key_sequence"
            )
    return "".join(parts)


VISUAL_MODES = {"v": "visual", "V": "visual_line", "\x16": "visual_block"}


def visual_selections(nvim, lines, mode, anchor, cursor):
    """Project Neovim's inclusive endpoints onto directed, half-open ranges."""
    def after(row, col):
        data = lines[row - 1].encode()
        if col > len(data):
            return [row + 1, 1] if row < len(lines) else [row, len(data) + 1]
        while col < len(data) and data[col] & 0xc0 == 0x80:
            col += 1
        return [row, col + 1]

    def directed(start, end, reverse):
        return dict(anchor=end, head=start) if reverse else dict(anchor=start, head=end)

    first, last = sorted((anchor, cursor))
    if mode == "v":
        return [directed(first, after(*last), cursor < anchor)]
    if mode == "V":
        end = after(last[0], len(lines[last[0] - 1].encode()) + 1)
        return [directed([first[0], 1], end, cursor < anchor)]

    # A block spans display cells. Translate each row independently, clipping
    # to its byte length. After $ Neovim extends each row to its own end.
    a = nvim.funcs.virtcol("v", 1)
    b = nvim.funcs.virtcol(".", 1)
    left, right = min(a[0], b[0]), max(a[1], b[1])
    to_eol = nvim.funcs.getcurpos()[4] == 0x7fffffff
    ranges = []
    for row in range(first[0], last[0] + 1):
        eol = len(lines[row - 1].encode()) + 1
        width = nvim.funcs.virtcol([row, "$"]) - 1
        start = eol if left > width else nvim.funcs.virtcol2col(0, row, left)
        end = eol if to_eol or right >= width else after(row, nvim.funcs.virtcol2col(0, row, right))[1]
        ranges.append(directed([row, start], [row, end], b[0] < a[0]))
    return ranges


def record_state(nvim) -> dict:
    mode = nvim.eval("mode()")
    modes = {"n": "normal", "i": "insert", "R": "replace", **VISUAL_MODES}
    if mode not in modes:
        raise RuntimeError(f"unsupported final mode {mode!r}")
    lines = nvim.current.buffer[:]
    text = "\n".join(lines)
    _, line, column, _ = nvim.eval("getcurpos()")[:4]
    view = nvim.funcs.winsaveview()
    state = {
        "text": text,
        "cursor": [int(line), int(column)],
        "mode": modes[mode],
        "scroll": {
            "top_line": int(view["topline"]),
            "left": int(view["leftcol"]),
        },
    }
    if mode in VISUAL_MODES:
        anchor = nvim.funcs.getpos("v")[1:3]
        state["visual_anchor"] = anchor
        state["selections"] = visual_selections(nvim, lines, mode, anchor, state["cursor"])
    return state


def active_seed_buffer(case: dict) -> dict:
    seed = case["seed"]
    active = int(seed.get("active", 0))
    buffers = seed["buffers"]
    if active >= len(buffers):
        raise SystemExit(f"{case['case']}: seed.active is past the buffer list")
    return buffers[active]


def seed(nvim, case: dict) -> dict:
    buffer_seed = active_seed_buffer(case)
    text = buffer_seed["text"]
    cursor = buffer_seed["cursor"]
    # A preceding workbench case can leave a split that consumes columns.
    if len(nvim.current.tabpage.windows) > 1:
        nvim.command("only!")
    nvim.command("enew!")
    nvim.current.buffer[:] = text.split("\n")
    # Match the replay editor's viewport: `height` is the number of text rows
    # (Neovim's window height excludes the statusline), and `width` is the
    # text column count. The replay editor reserves one row for its own status
    # line and adds it to the cassette height.
    window = nvim.current.window
    # A single window fills the screen, so set 'columns' for wrapped motions.
    if case.get("wrap"):
        nvim.options["columns"] = int(case["width"])
        nvim.options["lines"] = int(case["height"]) + 2
    window.height = int(case.get("height", 12))
    window.width = int(case.get("width", 60))
    nvim.funcs.cursor(cursor[0], cursor[1])
    actual = "\n".join(nvim.current.buffer[:])
    if actual != text:
        raise SystemExit(
            f"seed text round-trip failed for {case['case']!r}:\n"
            f"  expected {text!r}\n  actual   {actual!r}"
        )
    _, line, column, _ = nvim.eval("getcurpos()")[:4]
    if [int(line), int(column)] != [cursor[0], cursor[1]]:
        raise SystemExit(
            f"seed cursor round-trip failed for {case['case']!r}: "
            f"expected {cursor}, got {[int(line), int(column)]}"
        )
    return buffer_seed


def feed_keys(nvim, tokens: list[str], flags: str) -> dict | None:
    keys = nvim_key_sequence(nvim, tokens)
    if ":" not in tokens:
        nvim.funcs.feedkeys(keys, flags)
        return None

    # feedkeys('x') leaves an unfinished command line before returning.
    # A final expression mapping observes it synchronously, while the
    # getcmd* functions still refer to the live prompt. In other modes the
    # marker does nothing (e.g. after the command was submitted or aborted).
    marker = "<F24>"
    nvim.vars["oracle_prompt"] = []
    try:
        for mode in ("n", "x", "i"):
            nvim.api.set_keymap(mode, marker, "<Nop>", {"noremap": True})
        nvim.api.set_keymap(
            "c", marker,
            "execute('let g:oracle_prompt = [getcmdtype(), getcmdline(), getcmdpos()]')",
            {"expr": True, "noremap": True},
        )
        nvim.funcs.feedkeys(keys + nvim.api.replace_termcodes(marker, True, False, True), flags)
        prompt = nvim.vars["oracle_prompt"]
        if prompt and prompt[0] == ":":
            return {"text": prompt[1], "cursor": prompt[2]}
        return None
    finally:
        for mode in ("n", "x", "i", "c"):
            nvim.api.del_keymap(mode, marker)
        del nvim.vars["oracle_prompt"]


def record_case(nvim, case: dict) -> dict:
    columns = nvim.options["columns"]
    rows = nvim.options["lines"]
    seed(nvim, case)
    if nvim.eval("mode()") != "n":
        raise SystemExit(f"{case['case']}: seed did not leave Neovim in normal mode")
    nvim.current.buffer.options["shiftwidth"] = case.get("shiftwidth", 8)
    # Mapped input groups undo and stops on a failed motion. Typed input is
    # needed for Esc to cancel a command-line search instead of accepting it.
    prompt = feed_keys(nvim, case["keys"], "xt" if case.get("typed") else "x")
    # Scroll state is only updated by the redraw loop; force it so the cassette
    # records the viewport a UI would show.
    nvim.command("redraw")
    state = record_state(nvim)
    if prompt is not None:
        state.update(mode="command_line", command_line=prompt)
    if "visual_anchor" in state:
        nvim.funcs.feedkeys("\x1b", "x")
    if case.get("wrap"):
        nvim.options["columns"] = columns
        nvim.options["lines"] = rows
    return {
        "active": 0,
        "buffers": [state],
    }


def record_workbench_case(nvim, case: dict, root: pathlib.Path) -> dict:
    buffers = case["seed"]["buffers"]
    if not buffers:
        raise SystemExit(f"{case['case']}: window seed has no buffers")
    height = int(case.get("height", 24))
    width = int(case.get("width", 80))
    with tempfile.TemporaryDirectory(prefix="vim-window-", dir=root) as tmp:
        tmp_dir = pathlib.Path(tmp)
        paths = []
        for buffer_seed in buffers:
            path = tmp_dir / buffer_seed["name"]
            path.write_text(buffer_seed["text"], encoding="utf-8")
            paths.append(path)
        nvim.command("silent! %bwipeout!")
        for path, buffer_seed in zip(paths, buffers):
            nvim.command("edit " + str(path))
            cursor = buffer_seed.get("cursor", [1, 1])
            nvim.funcs.cursor(cursor[0], cursor[1])
        active = int(case["seed"].get("active", 0))
        if active >= len(paths):
            raise SystemExit(f"{case['case']}: seed.active is past the buffer list")
        nvim.command("buffer " + str(paths[active]))
        nvim.current.window.height = height
        nvim.current.window.width = width
        prompt = feed_keys(nvim, case["keys"], "x")
        nvim.command("redraw")

        active_file = pathlib.Path(nvim.current.buffer.name).name
        _, line, column, _ = nvim.eval("getcurpos()")[:4]
        windows = list(nvim.current.tabpage.windows)
        current = nvim.current.window
        ordered = sorted(
            windows,
            key=lambda window: tuple(nvim.api.win_get_position(window.handle)),
        )
        active_window = next(
            (index for index, window in enumerate(ordered) if window.handle == current.handle),
            0,
        )
        recorded_buffers = []
        for window in windows:
            buffer = window.buffer
            path = pathlib.Path(buffer.name)
            if path.parent.resolve() != tmp_dir.resolve():
                continue
            if any(entry["name"] == path.name for entry in recorded_buffers):
                continue
            text = "\n".join(buffer[:])
            recorded_buffers.append({"name": path.name, "text": text})
        # Hidden buffers (opened through :edit before the active one) are not
        # windows; include every loaded buffer from the seed directory. `:bd`
        # keeps the deleted buffer in `nvim.buffers` but unloads it, so an
        # unloaded entry no longer represents an open buffer/tab.
        for buffer in nvim.buffers:
            if not buffer.loaded:
                continue
            path = pathlib.Path(buffer.name)
            if path.parent.resolve() != tmp_dir.resolve():
                continue
            if any(entry["name"] == path.name for entry in recorded_buffers):
                continue
            recorded_buffers.append({"name": path.name, "text": "\n".join(buffer[:])})
        recorded_buffers.sort(key=lambda entry: entry["name"])
        active_index = next(
            (index for index, entry in enumerate(recorded_buffers) if entry["name"] == active_file),
            None,
        )
        if active_index is None:
            raise SystemExit(f"{case['case']}: active buffer was not recorded")
        recorded_buffers[active_index]["cursor"] = [int(line), int(column)]
        if prompt is not None:
            recorded_buffers[active_index].update(mode="command_line", command_line=prompt)
        if len(ordered) > 1:
            positions = [tuple(nvim.api.win_get_position(window.handle)) for window in ordered]
            xs = {position[1] for position in positions}
            ys = {position[0] for position in positions}
            if len(xs) > 1 and len(ys) == 1:
                split = "vertical"
            elif len(ys) > 1 and len(xs) == 1:
                split = "horizontal"
            else:
                split = "mixed"
            groups = [
                {"tabs": [pathlib.Path(window.buffer.name).name], "active_tab": 0}
                for window in ordered
            ]
            active_group = active_window
        else:
            # Tabs follow the loaded buffers, not the seed list: closing a
            # buffer must drop its tab from the recorded layout.
            open_names = [entry["name"] for entry in recorded_buffers]
            active_tab = next(
                (index for index, name in enumerate(open_names) if name == active_file),
                None,
            )
            if active_tab is None:
                raise SystemExit(f"{case['case']}: active buffer was not recorded")
            groups = [{"tabs": open_names, "active_tab": active_tab}]
            split = "none"
            active_group = 0
        return {
            "active": active_index,
            "buffers": recorded_buffers,
            "layout": {
                "split": split,
                "groups": groups,
                "active_group": active_group,
            },
        }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=pathlib.Path, default=DEFAULT_DIR)
    parser.add_argument("--case", help="record one cassette by name")
    parser.add_argument("--all", action="store_true", help="record every cassette (default)")
    parser.add_argument("--out", type=pathlib.Path, help="write recordings under this directory")
    parser.add_argument("--check", action="store_true", help="re-record and compare to committed states")
    parser.add_argument("--force", action="store_true", help="overwrite existing states")
    parser.add_argument("--accept-reference-version", action="store_true")
    parser.add_argument("--nvim", default=os.environ.get("NVIM", "nvim"))
    args = parser.parse_args()

    try:
        files = load_cases(args.dir, args.case, tracked_names=tracked_names(args.dir, ROOT))
    except CassetteFileError as error:
        raise SystemExit(str(error)) from error

    if shutil.which(args.nvim) is None:
        raise SystemExit(f"{args.nvim}: Neovim not found; install the pinned version or pass --nvim")

    version = subprocess.check_output([args.nvim, "--version"], text=True).splitlines()[0]
    nvim = pynvim.attach("child", argv=[args.nvim, "--embed", "--clean", "-n"])
    changed = 0
    checked = 0
    try:
        for path in files:
            case = json.loads(path.read_text())
            if case.get("engine") != "vim" or case.get("reference") != "neovim":
                raise SystemExit(f"{path}: not a Vim/Neovim cassette")
            recorded_version = case.get("reference_version", "")
            if recorded_version and recorded_version != version and not args.accept_reference_version:
                raise SystemExit(
                    f"{path}: recorded with {recorded_version!r} but running {version!r}; "
                    "pass --accept-reference-version to refresh"
                )
            if case.get("states") and not (args.check or args.force):
                continue
            if case.get("kind") == "workbench":
                state = record_workbench_case(nvim, case, pathlib.Path(tempfile.gettempdir()))
                case["height"] = int(case.get("height", 24))
            else:
                state = record_case(nvim, case)
                case["height"] = int(case.get("height", 12))
            case["reference_version"] = version
            new_states = [state]
            if args.check:
                checked += 1
                if case.get("states") != new_states:
                    print(f"drift: {path} ({case['case']})", file=sys.stderr)
                    print(f"  committed: {json.dumps(case.get('states'))}", file=sys.stderr)
                    print(f"  recorded:  {json.dumps(new_states)}", file=sys.stderr)
                    return 1
                continue
            case["states"] = new_states
            out_dir = args.out if args.out is not None else path.parent
            out_dir.mkdir(parents=True, exist_ok=True)
            (out_dir / path.name).write_text(json.dumps(case, indent=2) + "\n")
            changed += 1
            print(f"recorded {case['case']} ({len(case['keys'])} keys)")

    finally:
        try:
            nvim.command("qa!")
        except Exception:
            pass

    if args.check:
        print(f"checked {checked} cassettes against {version}")
    else:
        print(f"recorded {changed} cassettes with {version}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
