"""Exercise installed grammar detection, colors, editing and themes in a POSIX PTY."""
import json
import re

from smoke_install import add_e2e_driver, arguments, run_workflow

# One independently recognizable token and filename per language-basics package.
# Empty initial lines keep the syntax probe off the highlighted cursor row.
SAMPLES = (
    ("example.bat", "Batch", "REM Marker"),
    ("example.clj", "Clojure", "; Marker"),
    ("example.coffee", "CoffeeScript", "# Marker"),
    ("example.c", "C", "// Marker"),
    ("example.cs", "C#", "// Marker"),
    ("example.css", "CSS", "/* Marker */"),
    ("example.dart", "Dart", "// Marker"),
    ("example.diff", "Diff", "+Marker"),
    ("Dockerfile", "Docker", "# Marker"),
    (".env", "Dotenv", "# Marker"),
    ("example.fs", "F#", "// Marker"),
    ("example.go", "Go", "// Marker"),
    ("Jenkinsfile", "Groovy", "// Marker"),
    ("example.handlebars", "Handlebars", "{{! Marker }}"),
    ("example.hlsl", "HLSL", "// Marker"),
    ("example.html", "HTML", "<!-- Marker -->"),
    ("example.ini", "Ini", "; Marker"),
    ("example.java", "Java", "// Marker"),
    ("example.jsx", "JavaScript JSX", "// Marker"),
    ("example.json", "JSON", '{"name": "Marker"}'),
    ("example.jl", "Julia", "# Marker"),
    ("example.sty", "TeX", "% Marker"),
    ("example.less", "Less", "/* Marker */"),
    ("example.log", "Log", "TRACE"),
    ("example.lua", "Lua", "-- Marker"),
    ("Makefile", "Makefile", "# Marker"),
    ("example.md", "Markdown", "# Marker"),
    ("example.m", "Objective-C", "// Marker"),
    ("example.pl", "Perl", "# Marker"),
    ("example.php", "PHP", "<?php // Marker"),
    ("example.ps1", "PowerShell", "# Marker"),
    ("example.prompt.md", "Prompt", "# Marker"),
    ("example.pug", "Pug", "//- Marker"),
    ("example.py", "Python", "# Marker"),
    ("example.r", "R", "# Marker"),
    ("example.cshtml", "Razor", "@* Marker *@"),
    ("example.rst", "reStructuredText", ".. Marker"),
    ("example.rb", "Ruby", "# Marker"),
    ("example.rs", "Rust", "// Marker"),
    ("example.scss", "SCSS", "/* Marker */"),
    ("example.shader", "ShaderLab", "// Marker"),
    ("example.sh", "Shell Script", "# Marker"),
    ("example.sql", "MS SQL", "-- Marker"),
    ("example.swift", "Swift", "// Marker"),
    ("example.ts", "TypeScript", "// Marker"),
    ("example.vb", "Visual Basic", "' Marker"),
    ("example.xml", "XML", "<!-- Marker -->"),
    ("example.yaml", "YAML", "# Marker"),
)


def check(fixture, filename, language, code, theme="Dark+", background="1e1e1e"):
    original = "\n" + code + "\n"
    source = fixture.file(filename, original)
    fixture.settings({"workbench.colorTheme": theme})
    token = "TRACE" if filename.endswith(".log") else "Marker"
    with fixture.launch(source, cols=140, rows=30) as app:
        def highlighted():
            if not re.search(r"\bLF\b.* " + re.escape(language) + r"( |$)", app.screen.display[-1]):
                return False
            for row, line in enumerate(app.screen.display[:-1]):
                col = line.find(token)
                if col < 0:
                    continue
                cell = app.screen.buffer[row][col]
                if cell.bg.lower() == background and (theme != "Dark+" or cell.fg.lower() != "d4d4d4"):
                    return True
            return False

        app.wait(highlighted, f"{filename}: {language} token color on {theme}", timeout=30)
        app.send("x", b"\x13")
        app.wait(lambda: source.read_text() == "x" + original, "typed edit saved")


def editor_background(path, ui_theme):
    # Upstream themes are JSON with comments and can inherit a base palette.
    source = path.read_text()
    match = re.search(r'^\s*"editor\.background"\s*:\s*"#([0-9a-f]{6})"', source, re.I | re.M)
    if match:
        return match[1].lower()
    base = re.search(r'"include"\s*:\s*"([^"]+)"', source)
    if base:
        return editor_background(path.parent / base[1], ui_theme)
    return {"vs": "ffffff", "vs-dark": "1e1e1e", "hc-light": "ffffff",
            "hc-black": "000000"}[ui_theme]


if __name__ == "__main__":
    args = arguments()
    add_e2e_driver()
    from terminal import Installation

    installation = Installation(args.install_dir)
    catalog = installation.package / "share/minecode/extensions"
    for filename, language, code in SAMPLES:
        run_workflow(installation, language,
                     lambda fixture: check(fixture, filename, language, code))
        print(language, flush=True)
    for manifest in sorted(catalog.glob("theme-*/package.json")):
        for theme in json.loads(manifest.read_text())["contributes"].get("themes", []):
            background = editor_background(manifest.parent / theme["path"], theme["uiTheme"])
            run_workflow(installation, theme["id"], lambda fixture: check(
                fixture, "sample.py", "Python", "# Marker", theme["id"], background))
            print(theme["id"], flush=True)
