<div align="center">

<img src="docs/images/logo.jpg" alt="minecode" width="300">

**VS Code's editor and workbench internals, ported to Zig — in your terminal.**

[![CI](https://img.shields.io/github/actions/workflow/status/chendesheng/minecode/ci.yml?style=flat-square&logo=githubactions&logoColor=white)](https://github.com/chendesheng/minecode/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/chendesheng/minecode?style=flat-square)](https://github.com/chendesheng/minecode/releases)
[![Live demo](https://img.shields.io/badge/live_demo-open-2ea44f?style=flat-square)](https://chendesheng.github.io/minecode/)
[![Zig](https://img.shields.io/badge/zig-0.17-f7a41d?style=flat-square&logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)
[![Platforms](https://img.shields.io/badge/platform-linux_%7C_macos_%7C_windows-lightgrey?style=flat-square)](https://github.com/chendesheng/minecode/releases)

</div>

**minecode** ports VS Code's editor, workbench services, contributions and Node
extension host from a pinned VS Code 1.147.0 tree into native Zig 0.17,
replacing only the browser layer with a terminal cell UI, native PTY/ConPTY and
libghostty-vt. Upstream files are never modified; ported code mirrors
`vscode/src/vs/` and `vscode/extensions/`.

> **Live demo** — [try minecode in your browser](https://chendesheng.github.io/minecode/)
> (native aarch64 binary on Linux via unkernel + Ghostty, with live GitHub repository cloning).

## What works

| | |
| --- | --- |
| **Editor** | TextMate highlighting and VS Code themes, soft wrap, folding, sticky scroll, horizontal scrollbar, bracket colorization/guides, multi-cursor, find/replace, suggest/snippets, language-provider and diagnostic hover, comments and mouse selection, double/triple-click word/paragraph selection in inputs and selectable text, clickable links in Markdown previews, Mermaid diagram fences rendered as terminal images or Unicode diagrams in previews and extension details, sanitized raw HTML in Markdown hovers and previews (inline formatting, `kbd` keycaps, block containers and tables), and plain-text selection and copy in previews and hover documentation. Copied text flashes briefly in inputs, previews and editors, including Vim and Helix yanks. |
| **Workbench** | Activity bar, side bar, panel, status bar, tabs, split groups with drag and drop, quick open, command palette, live-previewing color/file-icon/product-icon theme pickers (`Ctrl+K Ctrl+T`), breadcrumbs, outline, the Problems/Output/Debug Console/Terminal panel tabs with drag-reorderable titles, a floating Settings editor with search, clear and filter icons, independently scrollable category and results trees, inline checkboxes and typed dropdowns for supported public editor options, JSON keybindings with a generated default-keybindings view, session restore and zen mode. The File palette opens files, folders and saved workspaces, manages recent entries, and compares a working copy with disk, clipboard text or another file. Files opened without a workspace show the full path in breadcrumbs, reload external edits and warn on conflicting saves. **Developer: Reload Window** restores the workbench; Hot Exit preserves unsaved files and untitled editors on reload or quit by default, with save confirmation when disabled. |
| **CLI** | `--help`/`--version`, `--goto`, file diff, three-way merge result editing, and headless Open VSX list/install/uninstall/update with local VSIX and Git repository installs. See [usage](docs/usage.md#command-line). |
| **Navigation** | File explorer with sticky folders, PCRE2 JIT workspace search with cross-file replace and undo, Search Editor, symbol navigation with side-by-side targets and inline peek lists, Git Source Control via the Node extension host and bundled `vscode.git` extension (Changes, file and hunk staging/unstaging, commit graph with multi-select branch and tag filters, quick diff, branch checkout and sync/publish from the status bar), a side-by-side/inline diff editor, and native Markdown outline/breadcrumbs/folding/sticky sections/links/definitions/rename/diagnostics. |
| **Extensions** | Open VSX gallery search, VSIX install/update/enablement, README images in the extension details (https/data sources, like the details webview), and **Developer: Restart Extension Host** without closing editors; the pinned Node extension host supports TypeScript/JS, JSON, Zig/ZLS, Go/gopls, C#/Roslyn, Git, Emmet, tasks, auth, tree views, Test Explorer, Simple Browser, Copilot inline completions and next edit suggestions. See [usage](docs/usage.md#extensions-side-panel) and [Open VSX status](docs/open-vsx-compatibility.md). |
| **Modal editing** | Built-in Vim and Helix engines sharing editor state, mode-dependent cursor shapes, system clipboard registers (`"+`/`"*`), plus VSCodeVim-style `h`/`j`/`k`/`l` list navigation and `/` search (no Vimscript/plugins; see [vim.md](docs/vim.md), [helix.md](docs/helix.md)). |
| **Terminal** | POSIX PTY / Windows ConPTY + libghostty-vt in the panel or editor area: tabs, splits, profiles, shell integration (OSC 133/7), mouse and bracketed paste. |
| **Terminal UI** | Standalone [`ui`](ui/README.md) package: DOM-like tree, style cascade, box layout, cell renderer with ANSI frame diff, kitty images and themed widgets. Files and folders follow `workbench.iconTheme`. Workbench controls use the ported Codicon catalog with Nerd Fonts, or `workbench.iconMode: "plain"` fallbacks. |

## Quick start

**Install or update** (macOS Apple Silicon, Linux x86_64/ARM64, or Windows x86_64 in Git Bash):

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/chendesheng/minecode/main/scripts/install.sh | sh
```

Installs to `~/.local/opt/minecode/` with a launcher at `~/.local/bin/minecode`
(add `~/.local/bin` to `PATH`). On **Windows without Git Bash**, extract the
ZIP from [Releases](https://github.com/chendesheng/minecode/releases) and run
`.\bin\minecode.exe .` (see [install layout](docs/usage.md#install-layout)).

Successful builds of `main` update a single rolling
[`nightly` prerelease](https://github.com/chendesheng/minecode/releases/tag/nightly)
with commit-versioned development archives.
Stable version-tagged releases remain the default for the installer.
To install or update to the newest published main build (requires `jq` or a
POSIX `awk`):

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/chendesheng/minecode/main/scripts/install.sh | sh -s -- --prerelease
```

**Build from source** (requires Zig 0.17+):

```sh
git clone https://github.com/chendesheng/minecode.git
cd minecode
git submodule update --init --depth 1 vscode third_party/oniguruma ui/third_party/libwcwidth ui/third_party/ImageMagick ui/third_party/zlib ui/third_party/libpng ui/third_party/libjpeg-turbo ui/third_party/libtiff ui/third_party/lunasvg
zig build -Doptimize=ReleaseSmall
zig build run -- ~/code/project
scripts/install.sh --local                     # install ReleaseFast without debug info to ~/.local
scripts/install.sh --local --debug-info        # keep debug info for source-level debugging
scripts/install.sh --local --output-dir /tmp/minecode-dev  # isolated installation
```

Use `minecode --zen` to start in Zen Mode. For programs that launch
[`$EDITOR`](docs/usage.md#use-minecode-as-editor), `minecode --editor --zen -- file`
waits for the requested files to close and reports discarded edits to the caller.

Try `git -c core.pager='minecode --pager' diff` to review text changes in
Minecode's diff editor. Use `git -c core.pager='minecode --pager' show <commit>`
to review a commit the same way. Changes across multiple files open in the Multi Diff
Editor. Hover over a file or focus it to see its actions. In Source Control,
you can stage or unstage that file from its header.
[`minecode --pager`](docs/usage.md#use-minecode-as-a-git-pager)
opens other output in a read-only text editor with your usual Helix or Vim
bindings. Close the editor or press `Alt+Q` to quit.

Open [**Text Editor → Diff Editor**](docs/usage.md#diff-editor-settings)
in Settings (`Ctrl+,`) to configure layout, wrapping, whitespace, folding
and the comparison algorithm. The external and Wasm choices fall back to
the built-in advanced algorithm.

Run package targets from the repository root to share its Zig cache, e.g.
`zig build ui-examples`, `zig build textmate-test`, or `zig build minimist-test`.
The standalone [JSON](json-language-server/) and [Markdown](markdown-language-server/)
servers share a [typed language service API](language-server/). Run their suites
with `zig build json-language-server-test markdown-language-server-test`.

JSON/JSONC intelligence, Markdown document symbols/folding/sticky
sections/links/definitions/rename/completions and syntax highlighting are built in with vendored Oniguruma; other language
services install via [Open VSX](docs/extension-gallery-plan.md) into
`~/.minecode/extensions`. For TypeScript and JavaScript intelligence, run
`minecode --install-extension vscode.typescript-language-features`. TypeScript,
HTML and CSS syntax highlighting works before installing their language servers. Build the optional Node extension host with
`zig build host`. The Extensions sidebar can install language services and
register their contributed settings, languages, grammars, snippets, themes,
commands, views and terminal profiles in the running window. See
[docs/usage.md](docs/usage.md) for keybindings, CLI flags
and extension setup, and [the command audit](docs/missing-commands.md) for
implemented and remaining user-facing commands.

Minecode reads folder settings, tasks, and extension recommendations from
`.minecode/settings.json`, `.minecode/tasks.json`, and `.minecode/extensions.json`.

Open this repository as a folder to highlight its `.e2e` test scripts. The
TextMate grammar lives in `.minecode/extensions/minecode-e2e/`.

## Architecture

| Path | Role |
| --- | --- |
| `src/vs/` | Portable VS Code port mirroring upstream paths and lifecycles (never imports `src/tui/`). |
| `src/tui/` | Terminal host: event loop, input routing, frame output and native service bindings. |
| `src/extensions/` | Built-in extension ports (Git, GitHub, etc.); `src/support/` holds fallback assets. |
| [`ui/`](ui/README.md) | Standalone terminal UI library (DOM, layout, paint/diff, input); no dependency on `src/`. |
| [`textmate/`](textmate/README.md) | Standalone `vscode-textmate` port; no dependency on `src/`. |
| `host/` | Unmodified Node extension host bundle and RPC table tied to VS Code 1.147.0. |
| `vscode/` | Read-only pinned upstream submodule (`1.147.0`); `web/` holds the browser demo. |

See [docs/design.md](docs/design.md) for architecture, upstream pins and
remaining gaps, and [docs/terminal-ui.md](docs/terminal-ui.md) for UI design.

## Development

```sh
zig build                     # Debug build
zig build test --summary all  # Editor + UI tests
zig build test-oracle         # Neovim/Helix conformance cassettes
zig build host -Dgallery-extensions=false # Prepare pinned fixtures after npm ci --prefix host
zig build test-extension-host # Node extension host integration
zig build test-e2e-runner     # Zig driver tests and script validation
zig build test-e2e-local --prefix /tmp/minecode-slim # Stage and exercise the app
zig build check-workbench     # Composition and import boundaries
```

The [Zig E2E runner](scripts/e2e/README.md) drives the installed or staged
launcher through a PTY on Linux and macOS or ConPTY on Windows. It runs
scripts in parallel using the unit-test pool. Set `-Dtest-workers=1` for
serial execution. See
[installed TUI tests](docs/usage.md#installed-tui-end-to-end-tests).

See [docs/usage.md](docs/usage.md#building-and-testing) for full build,
benchmark and watcher commands. Contributions following the upstream structure
are welcome — read [AGENTS.md](AGENTS.md) before porting; CI must pass on Linux,
macOS and Windows.

## License

[MIT](LICENSE). Upstream VS Code is MIT licensed; bundled third-party licenses
are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Independent
port, not affiliated with Microsoft.

<div align="center">
<sub>Built on pinned VS Code 1.147.0. VS Code is a trademark of Microsoft.</sub>
</div>
