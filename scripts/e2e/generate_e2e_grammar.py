#!/usr/bin/env python3
"""Regenerate the built-in language heredoc embeds in the .e2e grammar.

The pinned VS Code checkout owns the built-in language contributions and
grammar scopes; the embedded Zig/TOML fallbacks cover languages without an
upstream extension. Run from anywhere:

    scripts/e2e/generate_e2e_grammar.py [--check]
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXTENSIONS = ROOT / "vscode" / "extensions"
GRAMMAR_PATH = ROOT / ".minecode" / "extensions" / "minecode-e2e" / "syntaxes" / "minecode-e2e.tmLanguage.json"
GALLERY = {
    line.strip()
    for line in (ROOT / "src/vs/platform/product/common/galleryExtensions.txt").read_text().splitlines()
    if line.strip()
}
DEFERRED = {
    "debug-auto-launch", "debug-server-ready", "ipynb", "notebook-renderers",
    "vscode-api-tests", "vscode-colorize-tests", "vscode-colorize-perf-tests",
    "vscode-test-resolver",
}
# Vendored grammars embedded by `vscodeSyntaxAssets` when no extension ships them.
FALLBACK_LANGUAGES = {"zig": "source.zig", "toml": "source.toml"}
# Tags that predate manifest-derived aliases or are conventional fence names.
LEGACY_TAGS = {
    "zig": ["zig"],
    "json": ["json"],
    "jsonc": ["jsonc"],
    "javascript": ["javascript", "js", "mjs", "cjs", "node"],
    "javascriptreact": ["javascriptreact", "jsx"],
    "typescript": ["typescript", "ts", "mts", "cts"],
    "typescriptreact": ["typescriptreact", "tsx"],
    "python": ["python", "py", "python3"],
    "ruby": ["ruby", "rb"],
    "rust": ["rust", "rs"],
    "go": ["go"],
    "c": ["h", "c"],
    "cpp": ["cpp", "cc", "cxx", "hpp", "hxx"],
    "csharp": ["cs", "csharp"],
    "java": ["java"],
    "swift": ["swift"],
    "html": ["html", "htm"],
    "css": ["css"],
    "scss": ["scss"],
    "markdown": ["markdown", "md"],
    "yaml": ["yaml", "yml"],
    "toml": ["toml"],
    "shellscript": ["shellscript", "shell", "bash", "zsh", "sh"],
}
EXTRA_TAGS = {
    "bat": ["dosbatch"],
    "objective-c": ["objc"],
    "objective-cpp": ["objcpp"],
}
CONTENT_NAMES = {
    "javascriptreact": "jsx",
    "typescriptreact": "tsx",
    "shellscript": "shell",
}
# HTML/PHP files rely on root-scope injections; embed the plain PHP grammar.
EMBED_SCOPES = {
    "php": "source.php",
}
IDENTIFIER = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")


def load_builtin_languages() -> tuple[dict[str, dict], dict[str, str]]:
    meta: dict[str, dict[str, list[str]]] = {}
    scopes: dict[str, str] = {}
    for extension in sorted(EXTENSIONS.iterdir(), key=lambda path: path.name):
        if not extension.is_dir() or extension.name in DEFERRED or extension.name in GALLERY:
            continue
        manifest = extension / "package.json"
        if not manifest.is_file():
            continue
        try:
            data = json.loads(manifest.read_text())
        except (OSError, ValueError):
            continue
        engines = data.get("engines")
        if not isinstance(engines, dict) or "vscode" not in engines:
            continue
        contributes = data.get("contributes") or {}
        for language in contributes.get("languages") or []:
            language_id = language.get("id")
            if not language_id:
                continue
            fields = meta.setdefault(language_id, {"aliases": [], "extensions": []})
            for key, name in (("aliases", "aliases"), ("extensions", "extensions")):
                for value in language.get(key) or []:
                    if isinstance(value, str) and value not in fields[name]:
                        fields[name].append(value)
        for grammar in contributes.get("grammars") or []:
            language_id = grammar.get("language")
            scope = grammar.get("scopeName")
            if language_id and scope:
                scopes[language_id] = scope
    for language_id, scope in FALLBACK_LANGUAGES.items():
        meta.setdefault(language_id, {"aliases": [], "extensions": []})
        scopes[language_id] = scope
    return meta, scopes


def build_tags(meta: dict[str, dict], scopes: dict[str, str]) -> dict[str, list[str]]:
    tags_by_language: dict[str, list[str]] = {}
    taken: dict[str, str] = {}

    def add(language_id: str, tag: str) -> None:
        if language_id not in scopes:
            return
        key = tag.lower()
        if key in taken:
            return
        taken[key] = language_id
        tags_by_language.setdefault(language_id, []).append(tag)

    # Stable legacy tags win over newly derived extension tags.
    for language_id, tags in LEGACY_TAGS.items():
        for tag in tags:
            add(language_id, tag)
    # Language ids and their delimiter-friendly forms.
    for language_id in sorted(scopes):
        if IDENTIFIER.match(language_id):
            add(language_id, language_id)
        simplified = re.sub(r"[^A-Za-z0-9_]", "", language_id)
        if simplified and IDENTIFIER.match(simplified):
            add(language_id, simplified)
    # Manifest aliases, then unambiguous file extensions.
    for language_id in sorted(scopes):
        for alias in meta.get(language_id, {}).get("aliases", []):
            if IDENTIFIER.match(alias):
                add(language_id, alias)
    for language_id in sorted(scopes):
        for extension in meta.get(language_id, {}).get("extensions", []):
            tag = extension[1:] if extension.startswith(".") else extension
            if IDENTIFIER.match(tag):
                add(language_id, tag)
    for language_id, tags in EXTRA_TAGS.items():
        for tag in tags:
            add(language_id, tag)
    for language_id in tags_by_language:
        tags_by_language[language_id].sort(key=str.lower)
    return tags_by_language


def heredoc_rule(language_id: str, scope: str, tags: list[str]) -> dict:
    alternatives = "|".join(re.escape(tag) for tag in tags)
    scope = EMBED_SCOPES.get(language_id, scope)
    content = CONTENT_NAMES.get(language_id, language_id)
    return {
        "begin": rf"^\s*(file)\s+(\"(?:\\.|[^\"\\])*\"|[^\s\"]+)\s+(<<)((?i:(?:{alternatives})))\s*$",
        "beginCaptures": {
            "1": {"name": "keyword.control.minecode-e2e"},
            "2": {"name": "string.unquoted.filename.minecode-e2e"},
            "3": {"name": "keyword.operator.heredoc.minecode-e2e"},
            "4": {"name": "entity.name.tag.heredoc.minecode-e2e"},
        },
        "contentName": f"meta.embedded.block.{content}",
        "end": r"^(\4)$",
        "endCaptures": {"1": {"name": "entity.name.tag.heredoc.minecode-e2e"}},
        "patterns": [{"include": scope}],
    }


def is_embedded_heredoc(pattern: dict) -> bool:
    return (
        isinstance(pattern, dict)
        and str(pattern.get("begin", "")).startswith(r"^\s*(file)")
        and str(pattern.get("contentName", "")).startswith("meta.embedded.block.")
    )


def render(value, indent: int = 0) -> str:
    pad = " " * indent
    compact = json.dumps(value, ensure_ascii=False, separators=(", ", ": "))
    if not isinstance(value, (dict, list)) or len(compact) <= 110 or not value:
        return compact
    if isinstance(value, dict):
        lines = ["{"]
        items = list(value.items())
        for index, (key, item) in enumerate(items):
            comma = "," if index + 1 < len(items) else ""
            lines.append(f'{pad}  {json.dumps(key)}: {render(item, indent + 2)}{comma}')
        lines.append(f"{pad}}}")
        return "\n".join(lines)
    lines = ["["]
    for index, item in enumerate(value):
        comma = "," if index + 1 < len(value) else ""
        lines.append(f"{pad}  {render(item, indent + 2)}{comma}")
    lines.append(f"{pad}]")
    return "\n".join(lines)


def generate(grammar: dict) -> dict:
    meta, scopes = load_builtin_languages()
    tags = build_tags(meta, scopes)
    rules = [heredoc_rule(language_id, scopes[language_id], tags[language_id]) for language_id in sorted(tags)]
    patterns = grammar["patterns"]
    first = next((i for i, pattern in enumerate(patterns) if is_embedded_heredoc(pattern)), None)
    kept = [pattern for pattern in patterns if not is_embedded_heredoc(pattern)]
    if first is None:
        first = 1 if kept and isinstance(kept[0], dict) and str(kept[0].get("name", "")).startswith("comment.") else 0
    patterns = kept[:first] + rules + kept[first:]
    grammar["patterns"] = patterns
    return grammar


def main() -> int:
    dump = "--check" in sys.argv[1:]
    original = json.loads(GRAMMAR_PATH.read_text())
    generated = generate(original)
    text = render(generated) + "\n"
    if dump:
        if GRAMMAR_PATH.read_text() != text:
            print(f"{GRAMMAR_PATH.relative_to(ROOT)} is out of date", file=sys.stderr)
            return 1
        return 0
    GRAMMAR_PATH.write_text(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
