#!/usr/bin/env python3
"""List the editor default keybindings declared by the port.

The source of truth is the manifest snapshotted from the declarations next to
each command:

    src/vs/editor/test/browser/defaultKeybindings.jsonl

Refresh it after changing a declaration:

    MINECODE_UPDATE_KEYBINDINGS=1 zig build test-editor

Review the manifest diff; the test rejects duplicate chords that share a
weight and `when` expression.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "src/vs/editor/test/browser/defaultKeybindings.jsonl"


def load() -> list[dict]:
    entries = []
    for line in MANIFEST.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line:
            entries.append(json.loads(line))
    return entries


def format_entry(entry: dict) -> str:
    keys = [entry["primary"] or "-"]
    keys.extend(entry["secondary"])
    when = entry["when"] or ""
    return f"{entry['id']:<48} {' '.join(keys):<28} {when}"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--command", help="only commands containing this text")
    parser.add_argument("--when", help="only entries whose when contains this text")
    args = parser.parse_args()

    entries = load()
    if args.command:
        entries = [entry for entry in entries if args.command in entry["id"]]
    if args.when:
        entries = [entry for entry in entries if args.when in (entry["when"] or "")]

    for entry in entries:
        print(format_entry(entry))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
