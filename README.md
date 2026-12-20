<div align="center">

<img src="docs/images/logo.jpg" alt="minecode" width="300">

**VSCode editor in terminal.**

[![CI](https://img.shields.io/github/actions/workflow/status/chendesheng/minecode/ci.yml?style=flat-square&logo=githubactions&logoColor=white)](https://github.com/chendesheng/minecode/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/chendesheng/minecode?style=flat-square)](https://github.com/chendesheng/minecode/releases)
[![Live demo](https://img.shields.io/badge/live_demo-open-2ea44f?style=flat-square)](https://chendesheng.github.io/minecode/)
[![Zig](https://img.shields.io/badge/zig-0.17-f7a41d?style=flat-square&logo=zig&logoColor=white)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)
[![Platforms](https://img.shields.io/badge/platform-linux_%7C_macos_%7C_windows-lightgrey?style=flat-square)](https://github.com/chendesheng/minecode/releases)

</div>

**minecode** ports VS Code's from a pinned VS Code 1.147.0 tree into native Zig 0.17
> **Live demo** — [try minecode in your browser](https://chendesheng.github.io/minecode/)
> (native aarch64 binary on Linux via unkernel + Ghostty, with live GitHub repository cloning).

## Quick start

**Install or update** (macOS Apple Silicon, Linux x86_64/ARM64, or Windows x86_64 in Git Bash):

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/chendesheng/minecode/main/scripts/install.sh | sh
```

Installs to `~/.local/opt/minecode/` with a launcher at `~/.local/bin/minecode`
(add `~/.local/bin` to `PATH`). On **Windows without Git Bash**, extract the
ZIP from [Releases](https://github.com/chendesheng/minecode/releases) and run
`.\bin\minecode.exe .` (see [install layout](docs/usage.md#install-layout)).

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/chendesheng/minecode/main/scripts/install.sh | sh -s -- --prerelease
```

**Build from source** (requires Zig 0.17+):

```sh
git clone https://github.com/chendesheng/minecode.git
cd minecode
git submodule update --init --depth 1 vscode third_party/oniguruma ui/third_party/ImageMagick ui/third_party/zlib ui/third_party/libpng ui/third_party/libjpeg-turbo ui/third_party/libtiff ui/third_party/lunasvg
scripts/install.sh --local                     # install ReleaseFast without debug info to ~/.local
```

Use `minecode --zen` to start in Zen Mode. For programs that launch
[`$EDITOR`](docs/usage.md#use-minecode-as-editor), `minecode --editor --zen -- file`
waits for the requested files to close and reports discarded edits to the caller.

With [`minecode --merge`](docs/usage.md#command-line), use the **Merge Editor**
commands in the Command Palette to navigate conflicts and toggle either
input while the result tab is active.

Use **Reopen Closed Editor** (`Ctrl-Shift-T`) to restore a closed tab.
If your terminal reserves that shortcut, use the Command Palette.
In the Explorer, create files and folders from the title bar or Command
Palette, rename with `F2` and delete with `Delete`; filenames are validated
inline in the Explorer row like VS Code, and delete confirmations warn about
unsaved and read-only files.

Use `Ctrl-Space` for completions. The selected suggestion can show its
signature inline. Press `Ctrl-Space` again or click the chevron on the
focused row to open documentation.

Git Source Control runs in Zig with the system Git executable. Open a
folder and use **Show Source Control** to review diffs, stage changes,
commit, merge, rebase and browse history. The Graph opens changed files
as revision comparisons and additions or deletions as read-only files.
Commit messages can also open in an editor.
Git username and password prompts use Quick Input. These workflows run
without Node.js. When Git discovers a repository from an open file, Minecode
remembers folder approvals across launches, including submodules whose Git
metadata lives under the approved folder.

Try `git -c core.pager='minecode --pager' diff` to review text changes in
Minecode's diff editor. Use `git -c core.pager='minecode --pager' show <commit>`
to review a commit the same way. Changes across multiple files open in the Multi Diff
Editor. Hover over a file or focus it to see its actions. In Source Control,
you can stage or unstage that file from its header. Each file keeps its
[folded unchanged regions](docs/usage.md#diff-editor-settings) as you scroll.
By default, diffs switch to inline view when the diff editor is 80 columns
wide or narrower. Set `diffEditor.renderSideBySideInlineBreakpoint` in columns
to change that threshold. In a single-file diff, Explorer’s Outline shows
symbols from the modified document when a provider is available.
Outline remembers Follow Cursor, Filter on Type and sort order per workspace.

The Output panel renders through the same read-only editor pane as files, with
TextMate syntax highlighting for log output channels and custom channel
language ids, editor selection/copy, wheel scrolling and smart scroll lock.

[`minecode --pager`](docs/usage.md#use-minecode-as-a-git-pager)
opens other output in a read-only text editor with your usual Helix or Vim
bindings. To read a text file this way, run `minecode --pager < file` in a
terminal. Close the editor or press `Alt+Q` to quit.

JavaScript and TypeScript [auto-close braces](docs/usage.md#editor-and-appearance-commands)
in code blocks and template strings without a language server.

In [Vim mode](docs/vim.md), use `v`, `V` or `Ctrl-V` to select characters,
lines or a rectangle. Use `gv` to restore the previous selection and `gn`
or `gN` to select a search match. With the Explorer focused, `a` creates a
file, `r` renames and `d` deletes, also outside Vim mode.

Press `:` in [Helix](docs/helix.md) or Vim to edit a command in the status
bar. Helix uses the same input for live search (`/`, `?`), selection (`s`)
and splitting (`S`). Enter accepts the result and Escape cancels. Helix
shows the primary selection and total beside the cursor position, for
example `2/3 sels`.

Minecode reads folder settings, tasks, and extension recommendations from
`.minecode/settings.json`, `.minecode/tasks.json`, and `.minecode/extensions.json`.
Install extensions from Open VSX, a VSIX file, or a Git repository URL with
**Extensions: Install from VSIX...**. Git installs stream their clone and
packaging output to the **Extensions** output channel.
For tasks that run when a folder opens, Minecode checks the user setting
`task.allowAutomaticTasks` and can prompt once per workspace. Use **Manage
Automatic Tasks** to change this choice. The **Running Tasks** status item
lists active tasks when selected.

Open **Problems** with `Ctrl-Shift-M` and press `Ctrl-F` to filter diagnostics.
Use the arrow keys to edit the query or recall its history. A count badge
shows how many diagnostics match when the panel has room. Press Tab and
then Enter for **More Filters** to change which diagnostics appear.

Hover over an unknown key in your user or workspace settings to see the
diagnostic. These hints leave the status bar warning count unchanged.

Use **Open Link** with multiple cursors to open several links in the focused
editor. Each editor manages its own link requests.

Use **Ctrl-K V** to preview Markdown beside its source, or **Ctrl-Shift-V**
to switch selected Markdown tabs between source and preview in place.

Markdown previews and extension READMEs show nested lists, aligned numbers,
read-only task checkboxes and tables that wrap to fit the pane. Click a
disclosure triangle or its summary to open or close a section. Terminals
with kitty graphics support show images inline with text and links, with
HTML dimensions rounded to terminal cells. Animated GIFs play where the
terminal supports kitty graphics animation. Other terminals show the alt text.
Press **Ctrl-F** in a Markdown preview to find rendered text; **Enter** and
**Shift-Enter** move through matches and **Escape** keeps the current match
selected. **/** opens find, **j**/**k** scroll a rendered row and
**Ctrl-D**/**Ctrl-U** scroll half a screen.
In a focused [image preview](docs/usage.md#image-preview), click to zoom in
or use **Ctrl** with the scroll wheel for finer adjustments.

Right-click or press **Shift+F10** for the editor context menu. See
[editor navigation](docs/usage.md#editor-mouse-navigation) and
[editor settings](docs/usage.md#settings-themes-and-keybindings) for definition
links, selection highlighting, formatting and indentation on paste.
Definition, declaration, implementation and references peeks open the
reference widget with an embedded preview editor and a grouped reference tree;
`F4`/`Shift+F4` walk references, `Enter` navigates and `Escape` closes.
When several paste edits are available, the insert button below the text
opens the list of alternatives.

The [editor](docs/usage.md#editor-and-appearance-commands) supports color
swatches and a standalone color picker, provider-backed linked editing,
Unicode warnings and drag-and-drop editing. Enable middle-button scrolling
with `editor.scrollOnMiddleClick`.

The [integrated terminal](docs/usage.md#integrated-terminal) lets you
choose which shortcuts run workbench commands and which reach the shell.

## Architecture

| Path | Role |
| --- | --- |
| `src/vs/` | Portable VS Code port mirroring upstream paths and lifecycles (never imports `src/tui/`). |
| `src/vs/workbench/electron-browser/` | Desktop startup, native window, terminal event loop and service bindings. |
| `src/tui/` | Terminal integration tests, fixtures and benchmarks. |
| `src/extensions/` | Built-in extension ports (Git, GitHub, etc.); `src/support/` holds fallback assets. |
| [`ui/`](ui/README.md) | Standalone terminal UI library (DOM, layout, paint/diff, input); no dependency on `src/`. |
| [`textmate/`](textmate/README.md) | Standalone `vscode-textmate` port; no dependency on `src/`. |
| `host/` | Extension host bundle (Bun 1.5+ preferred, Node.js fallback) and RPC table tied to VS Code 1.147.0. |
| `vscode/` | Read-only pinned upstream submodule (`1.147.0`); `web/` holds the browser demo. |

See [docs/design.md](docs/design.md) for architecture, upstream pins and
remaining gaps, and [docs/terminal-ui.md](docs/terminal-ui.md) for UI design.

## Development

```sh
zig build                     # Debug build
zig build test --summary all  # Editor + UI tests
zig build test-oracle         # Neovim/Helix conformance cassettes
bun install --cwd host --frozen-lockfile --ignore-scripts # extension-host dependencies (Bun 1.5+)
zig build host -Dgallery-extensions=false # Prepare pinned fixtures
zig build test-extension-host # Extension host integration (Bun preferred, Node fallback)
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
