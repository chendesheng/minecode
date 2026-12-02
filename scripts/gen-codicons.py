#!/usr/bin/env python3
"""Generate the Zig Codicon catalogs from the pinned vscode/ checkout.

Ports `src/vs/base/common/codiconsLibrary.ts` and the derived constants in
`src/vs/base/common/codicons.ts`. Run from the repository root:

    python3 scripts/gen-codicons.py

The upstream pin is read from the `vscode` submodule HEAD, so bumping the pin
and rerunning this script are the two halves of a catalog update.
"""
from __future__ import annotations

import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
VSCODE = ROOT / "vscode"
LIBRARY = VSCODE / "src/vs/base/common/codiconsLibrary.ts"
CODICONS = VSCODE / "src/vs/base/common/codicons.ts"
OUT_LIBRARY = ROOT / "src/vs/base/common/codiconsLibrary.zig"
OUT_CODICONS = ROOT / "src/vs/base/common/codicons.zig"

# Zig identifiers that cannot be used bare. Codicon names such as `error` need
# `@"error"` so the public spelling still matches upstream.
PRIMITIVES = {
    "addrspace", "align", "allowzero", "and", "anyerror", "anyframe",
    "anyopaque", "anytype", "asm", "async", "await", "bool", "break",
    "callconv", "catch", "comptime", "const", "continue", "defer", "else",
    "enum", "errdefer", "error", "export", "extern", "false", "f128", "f16",
    "f32", "f64", "f80", "fn", "for", "if", "inline", "isize", "linksection",
    "nakedcc", "noalias", "noinline", "noreturn", "nosuspend", "null", "opaque",
    "or", "orelse", "packed", "pub", "resume", "return", "stdcallcc", "struct",
    "suspend", "switch", "test", "threadlocal", "true", "try", "type",
    "undefined", "union", "unreachable", "usingnamespace", "u0", "u1", "u128",
    "u16", "u29", "u2", "u256", "u3", "u32", "u4", "u5", "u6", "u64", "u7",
    "u8", "usize", "var", "void", "volatile", "while",
}


def zig_ident(name: str) -> str:
    return f'@"{name}"' if name in PRIMITIVES else name


def zig_string(value: str) -> str:
    out = []
    for byte in value:
        if byte == "\\":
            out.append("\\\\")
        elif byte == '"':
            out.append('\\"')
        else:
            out.append(byte)
    return '"' + "".join(out) + '"'


def parse_library(text: str) -> list[tuple[str, str, int]]:
    entries: list[tuple[str, str, int]] = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("//") or "register(" not in line:
            continue
        # add: register('add', 0xea60),
        name, rest = line.split(":", 1)
        call = rest[rest.index("register(") + len("register("):]
        call = call[: call.index(")")]
        parts = [p.strip() for p in call.split(",")]
        if len(parts) != 2:
            raise ValueError(f"unexpected registration: {line}")
        icon_id = parts[0].strip("'")
        character = parts[1]
        if not character.startswith("0x"):
            raise ValueError(f"library entry is not numeric: {line}")
        entries.append((name.strip(), icon_id, int(character, 16)))
    return entries


def parse_derived(text: str, characters: dict[str, int]) -> list[tuple[str, str, int, str]]:
    entries: list[tuple[str, str, int, str]] = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("//") or "register(" not in line:
            continue
        if not line[0].isalpha():
            continue
        name, rest = line.split(":", 1)
        call = rest[rest.index("register(") + len("register("):]
        call = call[: call.index(")")]
        parts = [p.strip() for p in call.split(",")]
        if len(parts) != 2:
            raise ValueError(f"unexpected derived registration: {line}")
        icon_id = parts[0].strip("'")
        reference = parts[1]
        if reference.startswith("0x"):
            character = int(reference, 16)
            source = ""
        else:
            source = reference.strip("'")
            if source not in characters:
                raise ValueError(f"{icon_id} references unknown codicon {source}")
            character = characters[source]
        entries.append((name.strip(), icon_id, character, source))
    return entries


def emit_entries(entries: list[tuple[str, str, int]], indent: str) -> str:
    lines = []
    for _, icon_id, character in entries:
        text = f"\\u{{{character:x}}}"
        lines.append(
            f'{indent}.{{ .id = {zig_string(icon_id)}, .character = 0x{character:x}, .text = "{text}" }},'
        )
    return "\n".join(lines)


def main() -> int:
    if not LIBRARY.exists():
        print(f"missing {LIBRARY}; initialize the vscode submodule first", file=sys.stderr)
        return 1
    pin = subprocess.check_output(
        ["git", "-C", str(ROOT), "submodule", "status", "vscode"], text=True
    ).strip().lstrip("-").split()[0]

    library = parse_library(LIBRARY.read_text())
    characters = {icon_id: character for _, icon_id, character in library}
    derived = parse_derived(CODICONS.read_text(), characters)

    library_header = f"""// Port of `src/vs/base/common/codiconsLibrary.ts`.
//
// Generated by `scripts/gen-codicons.py` from the pinned vscode/ checkout at
// {pin}. Do not edit by hand: bump the `vscode` pin and rerun the script.
const util = @import("codiconsUtil.zig");
const ThemeIcon = @import("themables.zig").ThemeIcon;

/// Every upstream library registration, in catalog order. Aliases keep the
/// same character under distinct IDs exactly as upstream does.
pub const entries = [_]util.FontCharacter{{
{emit_entries(library, "    ")}
}};

/// Named library values (`Codicon.add`, `Codicon.lightbulb`, ...). The derived
/// values in `codicons.zig` are added to the combined `Codicon` namespace.
pub const codiconsLibrary = struct {{
"""
    for name, icon_id, character in library:
        library_header += f'    pub const {zig_ident(name)} = util.register({zig_string(icon_id)}, 0x{character:x});\n'
    library_header += "};\n"
    OUT_LIBRARY.write_text(library_header)

    derived_header = f"""// Port of the derived-codicon portion of `src/vs/base/common/codicons.ts`.
//
// Generated by `scripts/gen-codicons.py` from the pinned vscode/ checkout at
// {pin}. Do not edit by hand: bump the `vscode` pin and rerun the script.
const util = @import("codiconsUtil.zig");
const ThemeIcon = @import("themables.zig").ThemeIcon;
const library_module = @import("codiconsLibrary.zig");

/// Derived registrations. Upstream acquires the referenced Codicon's character
/// during catalog construction; the generator resolves and records the same
/// character here.
pub const derived_entries = [_]util.FontCharacter{{
{emit_entries([(name, icon_id, character) for name, icon_id, character, _ in derived], "    ")}
}};

pub const codiconsDerived = struct {{
"""
    for name, icon_id, character, source in derived:
        if source:
            derived_header += f"    /// Derived from `{source}`.\n"
        derived_header += f'    pub const {zig_ident(name)} = util.register({zig_string(icon_id)}, 0x{character:x});\n'
    derived_header += "};\n\n"

    derived_header += """/// The full Codicon namespace: library registrations followed by derived
/// aliases, matching upstream's `{ ...codiconsLibrary, ...codiconsDerived }`.
pub const Codicon = struct {
"""
    derived_names = {name for name, _, _, _ in derived}
    for name, icon_id, character in library:
        if name in derived_names:
            continue
        derived_header += f'    pub const {zig_ident(name)} = library_module.codiconsLibrary.{zig_ident(name)};\n'
    for name, _, _, _ in derived:
        derived_header += f'    pub const {zig_ident(name)} = codiconsDerived.{zig_ident(name)};\n'
    derived_header += "};\n\n"

    # Upstream stores font characters in one map keyed by icon ID, so a derived
    # registration replaces an earlier library entry with the same ID. `Codicon`
    # keys follow object-spread rules instead: a same-named derived value
    # replaces the library value.
    unique_entries: list[tuple[str, str, int]] = []
    seen_ids: set[str] = set()
    derived_by_id = {icon_id: character for _, icon_id, character, _ in derived}
    for name, icon_id, character in library:
        if icon_id in derived_by_id:
            character = derived_by_id[icon_id]
        unique_entries.append((name, icon_id, character))
        seen_ids.add(icon_id)
    for name, icon_id, character, _ in derived:
        if icon_id in seen_ids:
            continue
        unique_entries.append((name, icon_id, character))
        seen_ids.add(icon_id)

    derived_header += """/// `getCodiconFontCharacters` returns library and derived IDs together, as
/// upstream's module-level table does after both catalogs are constructed.
/// Derived registrations replace a library entry with the same icon ID.
pub const all_entries = [_]util.FontCharacter{
""" + emit_entries(unique_entries, "    ") + """};

pub fn getCodiconFontCharacters() []const util.FontCharacter {
    return &all_entries;
}

/// Upstream `getAllCodicons`.
pub fn getAllCodicons() []const ThemeIcon {
    return &all_codicons;
}

const all_codicons = [_]ThemeIcon{
"""
    for name, icon_id, character in library:
        if name in derived_names:
            continue
        derived_header += f"    library_module.codiconsLibrary.{zig_ident(name)},\n"
    for name, _, _, _ in derived:
        derived_header += f"    codiconsDerived.{zig_ident(name)},\n"
    derived_header += "};\n"
    OUT_CODICONS.write_text(derived_header)

    print(
        f"wrote {OUT_LIBRARY.relative_to(ROOT)} ({len(library)} library entries) and "
        f"{OUT_CODICONS.relative_to(ROOT)} ({len(derived)} derived entries)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
