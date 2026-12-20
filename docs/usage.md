# Using minecode

This is the feature guide for minecode: install layout, command line, key
reference and the optional extension-backed features. The README is the
project overview, [design.md](design.md) is the architecture and porting
ledger, and the porting rules are in [AGENTS.md](../AGENTS.md).

The editor is usable with no extension host installed. TypeScript, JSON,
Emmet, tasks and Copilot need the optional extension host described below.

## Contents

- [Command line](#command-line)
- [Install layout](#install-layout)
- [Building and testing](#building-and-testing)
- [Key reference](#key-reference)
- [Integrated terminal](#integrated-terminal)
- [Image preview](#image-preview)
- [Settings, themes, and keybindings](#settings-themes-and-keybindings)
- [Node extension host](#node-extension-host)
- [Extensions side panel](#extensions-side-panel)
- [Zig and ZLS](#zig-and-zls)
- [Extension accounts](#extension-accounts)
- [Extension tasks](#extension-tasks)
- [Simple Browser](#simple-browser)
- [Copilot inline completions](#copilot-inline-completions)
- [Vim](#vim)
- [Helix](#helix)
- [JSON, JSONC, TypeScript, and JavaScript](#json-jsonc-typescript-and-javascript)
- [Markdown language features](#markdown-language-features)
- [Logs and diagnostics](#logs-and-diagnostics)

## Command line

```text
minecode                              # open the current directory
minecode [<folder>] [<file>...]
minecode --session <file> [<folder>] [<file>...]
command | minecode --pager
minecode --zen [<folder>] [<file>...]
minecode --editor [--zen] [--] <file>...
minecode -g <file:line[:character]> [<file>...]
minecode -d <original> <modified>
minecode -m <input1> <input2> <base> <result>
minecode --help | --version
minecode --list-extensions [--show-versions] [--category <name>]
minecode --install-extension <id|vsix|git-url>... [--pre-release] [--force]
minecode --install-extension <git-url> [--git-arg=<arg>]... [--npm-script <name>]
minecode --uninstall-extension <id|vsix>... [--force]
minecode --update-extensions
minecode [--user-data-dir <dir>] [--extensions-dir <dir>] [--logsPath <dir>] [<file>...]
```

A directory argument opens a workspace folder; files open as tabs. With no
path argument the current directory becomes the workspace folder, so a bare
`minecode` starts in the directory it was launched from; upstream VS Code
shows an empty window instead. Passing only files opens an empty workspace
with the primary sidebar hidden by default, matching upstream VS Code.
A visible file reloads external changes while clean. In a Git repository its
gutter shows changes against the index. If an external edit conflicts with
unsaved work, Save warns and preserves both versions. To accept the disk
version and discard the buffer edits, run **File: Revert File**.
`--session` restores the saved tab/group session
and writes it back on exit; a missing session file falls back to the given
paths, so `--session` still needs a restorable file or a path of its own and
does not add the current directory. Without `--session`, the workspace profile
keeps the editor group state automatically.

For read-only text, use `minecode --pager < file` in a terminal. The pager
reads the stream without opening the original file for editing.

`--zen` enters Zen Mode before the first frame, using your `zenMode.*` settings.
Use `Ctrl+K Z` to toggle it or press Escape twice to leave it.

### Use Minecode as $EDITOR

`minecode --editor` opens the requested files as editable tabs in a fresh
window. It returns to the calling program when you close those files or
quit with `Alt+Q`. Saving alone keeps the window open. The window uses your
normal settings and extensions and skips session restore, layout storage
and Hot Exit backups. A new file is created on save.

To start in Zen Mode, put an executable script named `minecode-editor`
on your `PATH` with these contents.

```sh
#!/bin/sh
exec minecode --editor --zen -- "$@"
```

Set `export EDITOR=minecode-editor` in your shell configuration. Omit
`--zen` from the script for the normal layout. Git uses this setting when
`GIT_EDITOR`, `core.editor` and `VISUAL` are unset.

Closing a clean file or saving successfully returns status 0 once the
window exits. Choosing **Don't Save** returns status 1 when the window
exits, even if other files were saved. Previously saved changes remain on
disk. **Cancel** or a failed save keeps the editor open. Startup and file
open errors return a nonzero status.

### Use Minecode as a Git pager

Try a single command or send any text stream to the pager.

```sh
git -c core.pager='minecode --pager' diff
git --no-pager show HEAD | minecode --pager
```

After installing Minecode on your `PATH`, save your previous pager setting
and set the default for Git commands that use a pager.

```sh
git config --global --get core.pager
git config --global core.pager 'minecode --pager'
```

`GIT_PAGER` and command-specific pager settings can override this default.
Use `git --no-pager diff` to bypass it once. To restore Delta, run
`git config --global core.pager delta`. If you previously had no global
pager setting, run `git config --global --unset core.pager`.
The pager is independent of `interactive.diffFilter` and `$EDITOR`.

Every nonempty stream opens a read-only editor in Zen Mode, even when the
output fits on one screen. Your Zen Mode settings control the width and tabs.

- `git diff` and `git diff --cached` open text changes in the usual diff
  editor for one file or the Multi Diff Editor for several. These views use
  Minecode's existing diff controls. In the Multi Diff Editor, move through
  the focused file with arrow keys or your enabled Helix or Vim motions.
  Set `"zenMode.hideLineNumbers": false` to keep line numbers in Zen Mode.
  The pager reads the original Git object locally to fill in unchanged
  lines. If that object is unavailable, the comparison shows the excerpts
  supplied by Git.
- `git show <commit>` with the default commit format opens the same diff
  editors for text changes. Use **Open Previous Editor** to read the full
  commit message, pure renames and original patch. Closing the comparison
  returns to Git.
- Output such as `git log`, `git blame` and `git diff --stat` stays in the
  text editor. So do binary or combined patches, standalone diffs with
  pure renames, and commits without text changes. The pager strips ANSI
  sequences and highlights patch regions in the text using the Diff grammar.
  Your usual text editor bindings apply, including Helix or Vim if enabled.

The pager reserves no extra keys. Close the last view with `Ctrl+W` or
quit with `Alt+Q` to return to Git. Empty input exits immediately. Redirected
output and sessions without a controlling terminal pass through unchanged.

### Window and session behavior

**Developer: Restart Extension Host** restarts the Node host and replays
activation events without closing editors or integrated terminals.
Use **Restart Extensions** in Extensions to apply pending enablement changes.
**Developer: Reload Window** rebuilds the current workbench and reloads the
extension inventory, restoring supported editor tabs, groups and view state.

Hot Exit is enabled by default (`"files.hotExit": "onExit"`). Unsaved file and
untitled text is backed up under the Minecode profile's workspace storage
and restored on reload or quit; the original files are not saved by the
backup. Completed background backups also recover after a crash. Set
`"files.hotExit": "off"` for Save / Don't Save / Cancel on quit or reload.
The `onExitAndWindowClose` setting also permits backup for eligible workspace
close/load lifecycle reasons.
A failed backup prevents shutdown; simultaneous windows use separate backup
identities. If backup storage is unavailable, save confirmation remains available. Integrated terminal processes do not
reconnect after Reload Window.

`--help`, `-h`, `--version` and `-v` print to stdout and exit successfully with
redirected streams and no TTY. The help text is generated from the same option
table the parser uses; only implemented switches are listed. Unknown switches
produce the upstream warning on stderr. Malformed `--goto` operands print the
upstream validation message and exit like the pinned CLI.

`-g`/`--goto` splits a trailing `:line[:character]` (Windows drive letters are
preserved), opens the file, and reveals the one-based caret position. The
character counts UTF-16 code units. `-d`/
`--diff` opens one diff editor with the original operand on the left and the
modified operand on the right. Minecode opens the operands normally if
there are folders or the file count differs from two.

`-m`/`--merge` takes two modified inputs, the common base and the result file,
then opens the result in the workbench with the ported merge model attached.
The result is reset from base + auto-merge only when it contains conflict
markers. While the result tab is active, the Command Palette offers the
**Merge Editor** commands for navigating unhandled conflicts and toggling
the left and right changes. Switching to another tab disables them. Closing
the result tab ends the merge session.

| Key | Action |
| --- | --- |
| `Alt+1` | Toggle the current conflict's input 1 change |
| `Alt+2` | Toggle the current conflict's input 2 change |
| `F8` / `F7` | Next / previous unhandled conflict |
| `Ctrl+S` | Save the result operand |

The three source operands are read-only inputs and are never written. The
multi-pane merge view, gutter, conflict-action widgets and merge serializer
from the browser workbench are not ported; the result editor, conflict state
and save path are functional. The navigation and toggle shortcuts are
terminal defaults. `Ctrl+S` uses the normal file Save binding.

Headless extension management writes command output to stdout and failures to
stderr, returning exit status 1 when a command fails. It uses the default
profile's extensions directory and the same `--extensions-dir` override as an
interactive launch. `--list-extensions` sorts and deduplicates IDs;
`--show-versions` appends `@<version>`; `--category ''` lists the valid
categories and an invalid category prints the upstream message. Install accepts
repeated IDs, VSIX paths or Git remotes, exact `@<version>` selectors, `@prerelease` and
`--pre-release`. Update queries the Open VSX gallery for compatible versions,
honors each installed extension's release channel and reports per-extension
outcomes. Uninstall accepts IDs or VSIX paths and refuses system extensions and
user-installed extensions marked built-in unless `--force` is given. The native
`tunnel`, `serve-web`, `agent` and `chat` subcommands are not supported and are
rejected with the upstream message.

To install an extension from its Git repository, use either address form:

```sh
minecode --install-extension git@github.com:roc-lang/roc-vscode.git
minecode --install-extension https://github.com/roc-lang/roc-vscode.git
```

The `Extensions: Install from VSIX...` command also accepts a local VSIX path
or either Git address form from its input prompt. Git installs use the default
shallow clone and packaging script selection. Clone and packaging output is
streamed to the **Extensions** channel in the Output panel.

Minecode shallow-clones the default branch and initializes declared submodules.
Use `--git-arg=--branch=<branch-or-tag>` to choose a revision by name. Each
`--git-arg` contributes one argument to `git clone` in the supplied order.

The repository root must contain an extension `package.json`. Minecode installs
build dependencies using the declared package manager or lockfile (npm by
default). It runs the named npm script, defaulting to `vscode:package` when
present and then `package`. The script must produce one VSIX in the checkout.
For example, `--npm-script package:pre-release` selects a repository's
prerelease packaging script. These options apply to each Git URL in the command.

Source installs execute the repository's scripts with your account's permissions.
They require Git, Node.js, npm, and the project's build tools on PATH.

The CLI installs the resulting VSIX into the selected profile. Run the Git
install command again to build a newer commit, including one with the same
manifest version. `--update-extensions` queries the configured gallery.

The TUI user-data directory is selected in upstream order: `MINECODE_PORTABLE`
(`<portable>/user-data`), `VSCODE_APPDATA` (`<appdata>/minecode`),
`--user-data-dir <dir>`, then the platform application-data directory
(`~/Library/Application Support/minecode`, `$XDG_CONFIG_HOME/minecode`,
`%APPDATA%\minecode`). The extensions directory follows `--extensions-dir`,
`MINECODE_EXTENSIONS`, `MINECODE_PORTABLE`, then `~/.minecode/extensions`.
The default is independent of VS Code; extensions already installed in
`~/.vscode/extensions` are left untouched and are not automatically loaded
or migrated. Explicit overrides can still select a different directory.
`VSCODE_EXTENSIONS` and `VSCODE_PORTABLE` are not read by Minecode; use the
`MINECODE_` equivalents instead.

`--logsPath` overrides the log directory. `--extensions-dir` also controls
which user extensions and themes are scanned at startup.

To share a syntax extension with a project, put its VS Code `package.json`
and assets under `<workspace>/.minecode/extensions/<name>/`. Open the folder
with `minecode .`. Minecode reads languages, grammars, snippets, and themes
from each workspace folder at startup. An installed extension with the same
publisher and name takes precedence, including its enablement setting.
Executable extensions still require installation in the user profile.

For example, from this checkout run
`minecode . scripts/e2e/cases/editor.e2e` to open a highlighted E2E script.

## Editor and appearance commands

Hover over or click a color swatch, or run **Show or Focus Standalone
Color Picker**. Run it again to focus the picker. Click the color label
to cycle RGB, HSL and hex when using the default provider. Click the
original swatch to reset. Choose **Insert** or **Replace**, or press Enter
while focused. Escape closes the standalone picker.
`editor.colorDecorators`, `editor.colorDecoratorsLimit`,
`editor.colorDecoratorsActivatedOn` and `editor.defaultColorDecorators`
control swatches and provider fallback.

Enable `editor.linkedEditing` to edit matching ranges in languages with a
linked editing provider. Use **Start Linked Editing** for a single request.
Escape cancels the current linked ranges. Hover over highlighted Unicode
characters for explanations and exclusions. Set `editor.unusualLineTerminators`
to `prompt` (default), `auto` or `off` to control how the editor handles
Unicode line and paragraph separators.

In JavaScript and TypeScript, typing `{` after `function test() ` inserts
`}` and leaves the cursor inside the braces. In a template string, typing
`{` after `$` completes `${}`. Undo immediately after that completion removes
the inserted `}` and leaves `${` in place. Both use the built-in language
configuration and work without a language server.

Open the Command Palette to run Undo, Redo, Select All, Format Document,
Delete Line, Insert Line Above/Below, Add/Remove Line Comment, Detect
Indentation from Content, Fold Level 1–7, Go to Parent Fold, Add Cursors to
Line Ends/Top/Bottom, and Developer: Force Retokenize.

Type `File:` in the Command Palette to create a file or folder in the selected
Explorer directory, create an untitled text editor, or open a file, folder or
`.code-workspace` file. The path picker accepts typed paths and directory
navigation. On macOS, **Open...** accepts either a file or a folder.
The Explorer title bar also offers **New File...** and **New Folder...**.
With the Explorer focused, `F2` renames, `Delete` deletes, and
`Shift+Delete` permanently deletes. New names are validated as in VS Code
(duplicate, invalid character and reserved names are rejected); rename and
delete confirmations honor `explorer.confirmDelete`, and deletion warns about
unsaved changes and read-only files. Creating and renaming edit the name
inline in the Explorer row: Enter confirms, Escape cancels, moving focus
accepts valid names, and `F2` cycles the selected prefix, whole name and
extension while renaming a file.
**Open Recent...** lists folders, workspaces and files. **Clear Recently
Opened...** asks for confirmation before clearing both application-wide
recents and the current workspace's recent files. **Reopen Closed Editor**
restores the last closed editor at its former tab position. After closing
a group of editors together, the same command restores the batch.

With a file active, compare its current text with the saved file, the clipboard,
or a file selected from Go to File. **Compare New Untitled Text Files** opens
two editable buffers. **Open Active Editor in New Empty Workspace** launches
the file in a separate terminal window. **Reset Active Editor Read-only in
Session** restores the configured read-only behavior for that file.

View commands include Toggle Render Whitespace, Toggle Control Characters,
Toggle Status Bar Visibility, Toggle Primary Side Bar Position, Hide Editor
Tabs, Show Multiple Editor Tabs and Show Single Editor Tab. These update the
existing user configuration as in upstream VS Code. The five explicit render
whitespace modes are also available under their upstream command IDs for
custom keybindings (they are menu commands, not separate palette entries).
Open Next Editor and Open Next/Previous Editor in Group navigate tabs in
the same group order as the editor service. The indexed editor commands are
available to keybindings.

The palette also offers Cut, Copy, Paste, Cursor Undo/Redo, Move Selected Text
Left/Right, Transpose Letters, Toggle Column Selection Mode, find match
navigation and replacement, Trigger Suggest, and editor-tab pinning, movement,
closing (including Close All Editor Groups), maximization and locking. Column selection supports rectangular
selections with Shift and the configured cursor-navigation keys. Clipboard
commands remember linewise and multicursor copy metadata within the window;
external clipboard contents can be pasted using the terminal's paste action.
When a paste offers multiple edits, click the insert button below the
pasted text to choose a different edit. A checkmark shows the applied
choice. Moving the cursor outside the pasted range dismisses the button.

Copy briefly highlights the copied text in inputs, selectable text, and editor
views. Vim and Helix yanks use the same 150 ms highlight. In a focused editor,
**Ctrl+C** or **Ctrl+Insert** copies and **Ctrl+V** pastes; the integrated
terminal keeps **Ctrl+C** as the shell interrupt. Customize the highlight colors
with `editor.copyHighlightBackground` and `editor.copyHighlightForeground`
under `workbench.colorCustomizations`.
**Show or Focus Hover** displays content from language providers or diagnostics.
Without hover content, no popup appears. Hover or focus an individual part
to reveal its copy control; click it or Tab to it and press Enter to copy
that part. Click a file/web link label or focus it and press Enter to open
its destination; link URLs do not expand the popup.
The line-operation commands also include Trim Trailing Whitespace, Delete
Duplicate Lines, Reverse Lines, Join Lines, Delete All Left/Right and
Transpose Characters around the Cursor. View commands include Toggle
Breadcrumbs, Toggle Tree Sticky Scroll and Toggle Editor Area Visibility.
By default, opening a file by itself shows the full path in the breadcrumbs,
even when you run `minecode notes.md`. Files inside an open folder show the
path relative to that folder. Click a segment to browse its siblings.
Untitled files hide the breadcrumb row unless `breadcrumbs.showInUntitledFiles`
is enabled, and multi-diff editors show no breadcrumbs, matching VS Code.
When the breadcrumb row overflows, use the mouse wheel over it to scroll
horizontally, or run Focus Breadcrumbs and navigate with Left/Right.
A truncated item label ends in an ellipsis; an outline-root ellipsis opens
the symbol picker.

Expand **Outline** in Explorer to browse the active document’s symbols.
For a single-file diff, Outline follows the modified document even while
the original side has focus. A symbol provider must be available for that
document. Changes to `outline.problems.enabled`, `problems.visibility` and
the symbol filters take effect while the view is open. The **More Actions**
menu saves **Follow Cursor**, **Filter on Type** and the sort order for
this workspace on this machine. Expanded nodes and selection are temporary.

Indent Using Tabs/Spaces and Change Tab Display Size open a size picker for
the current file, not the global configuration. Go Back, Go Forward, Go
Previous and the edit/navigation-location commands use the scoped navigation
history. Go to Match accepts a positive or negative match number and previews
that match while the input is open.
Copy Path/Relative Path of Active File uses the Explorer selection when its
tree has focus. Reveal Active File in Explorer View opens and expands the
file tree. F6/Shift+F6 move between visible focusable workbench parts; Increase
and Decrease Current View Size resize the focused editor, sidebar or panel.
Terminal: Scroll to Top/Bottom and Select Default Profile are also available;
the profile choice applies to subsequently created terminals.

## Editor mouse navigation

Drag a selection to move it. Set `editor.dragAndDrop` to `false` to
disable moving text. Enable `editor.scrollOnMiddleClick` to start scrolling
from a middle click. Move away from the origin to increase speed. Click or
press a key to stop. Clicking the cutoff of a truncated line removes the
rendering limit for that editor.

Right-click text or press **Shift+F10** to open the editor context menu.
Clicking inside an existing selection preserves it. Set `editor.contextmenu`
to `false` to disable the menu. With a definition provider active, Ctrl-click
a symbol to go to its definition. Use Alt-click when `editor.multiCursorModifier`
is `ctrlCmd`. Set `editor.definitionLinkOpensInPeek` to open definitions in peek.

Click text to place the caret; Shift-click or drag extends the selection.
Double-click selects a word, triple-click selects a line, and four clicks
select the document. Click a line number to select the line (controlled by
`editor.selectOnLineNumbers`). Alt-click adds or removes a cursor with the
default multicursor modifier; `editor.multiCursorModifier` changes that
modifier where the terminal reports it (the mouse protocol does not report
the macOS Command key). Clicking below the last line places the caret at the end of the
document. Sticky scope rows navigate to the scope, and Shift-click navigates
to its end. When an editor line exceeds the available width, a horizontal
scrollbar appears below the text. Click its track or drag the thumb to scroll
without moving the caret. Horizontal wheel/Shift-wheel also scrolls the text;
use **View: Toggle Word Wrap** to switch between wrapping and horizontal scrolling.
Set `editor.scrollbar.horizontal` to `hidden` to hide the bar without disabling
horizontal scrolling; `editor.scrollbar.scrollByPage` makes track clicks page
instead of jump.

Double-click selects a word and triple-click selects a paragraph in Markdown
previews, extension documentation and other selectable text; a held-button drag
extends by the same unit. One-line inputs such as Find and Replace select a word
on double-click and their whole value on triple-click. In a Markdown preview,
`markdown.preview.doubleClickToSwitchToEditor` still switches to the source
editor on a double-click; set it to `false` to keep the word selected instead.
The editor keeps its own double/triple-click line and document selection
described above.

In the Multi Diff Editor, hover over a file or focus its header or text to
show **Open File**. For live Git changes, **Stage Changes** (`+`) or
**Unstage Changes** (`−`) acts on the file named in that header.

Git Source Control runs in the editor and requires Git on `PATH` or a
configured `git.path`. You can build it without Node.js with
`zig build exe builtin-extensions`. Set `git.enabled` to false to turn it off.
For untracked files, `git.untrackedChanges` accepts `mixed`, `separate` and
`hidden`. Use the Git commands in the Command Palette to create or check
out branches, stash changes, and apply or pop the latest stash.
**Git: Commit All** includes working changes even if some files are
already staged. The palette also offers staged, amended, signed-off and
empty commits. **Git: Fetch** lets you select a remote if several exist.
You can also fetch with pruning, pull with rebase or push with follow tags.
**Git: Merge...** and **Git: Rebase Branch...** open a reference picker.
Resolve conflicts, stage the files and choose **Continue**. A rebase
keeps the original commit message. To restore the pre-operation state,
use **Git: Abort Merge** or **Git: Abort Rebase**.
With staged changes, leave the message blank and choose **Commit** to edit
`COMMIT_EDITMSG`. Save and close the editor to finish. Closing an empty
message aborts the commit. Set `git.useEditorAsCommitInput` to false to
require a message in Source Control. If Git requests a username or password,
enter it in Quick Input or press Escape to cancel. Set `git.useIntegratedAskPass`
to false to leave authentication to your Git configuration.
Open a folder to see its repositories and Git gutter markers.
When you open a file without a workspace, Git can ask you to trust the
folder containing its Git metadata. Minecode remembers approval for that
folder and its descendants across launches using the same user data directory.
This covers submodules stored under the approved repository's `.git/modules`.
Cancel leaves the file open without granting trust. The repository stays
hidden in a single-file window. In a workspace with multiple
repositories, `scm.repositories.selectionMode` controls whether one or
multiple repositories can be visible together.

In Source Control, use the row’s `+` or `−` to stage or unstage a file. Open a
working-tree diff and click a changed line to reveal its **Stage Block**
(`+`) gutter button. To unstage lines, open the file under **Staged Changes**,
select the lines on the right, then right-click and choose **Unstage Selected
Ranges**. A right-click on a single changed line selects that line for the action.
In the commit message box, Enter inserts a newline and the box grows up to
`scm.inputMaxLineCount` lines; press Ctrl+Enter or click Commit to commit.

In the Source Control Graph, use **Open Changes** on a commit with a
parent to review its files in Multi Diff. Expand the commit to open an
individual file. A modification or rename shows both revisions. An addition
or deletion opens the one available revision read-only.

Click **Auto** (or the current filter) in the Source Control Graph header
to choose branches, remote branches and tags. Type to filter the list.
Click a row or use Up/Down and Space to toggle it. The count includes checked
references hidden by the filter. **All** and **Auto** each clear other choices.
Press Enter or click **OK** to apply. Escape or confirming with no checks keeps
the previous graph. Reopen the picker to see your checked references first.

## Extension tests

When an enabled extension registers a test controller, Testing appears in the
activity bar. Expand Test Explorer to see discovered tests and their live run
states. Run All Tests starts the default run profiles; Space runs the selected
test, and Enter opens its source when available. The command palette also
provides **Test: Rerun Failed Tests from Last Run**. Coverage rendering and editor
gutter actions are not yet available.

Choose **Test: Show Output** or the Test Explorer output button to open Test
Results. Select a run task, test or failure message from the history tree.
Tab switches between output and history; use the arrow and page keys to scroll
output. Results are retained for the current window, not across restart.

## Install layout

Stable tagged releases and successful `main` builds publish archives
for Linux (x86_64 and aarch64 musl), macOS (Apple Silicon) and Windows
(x86_64) on [GitHub Releases](https://github.com/chendesheng/minecode/releases).
Main builds update a rolling [`nightly` prerelease](https://github.com/chendesheng/minecode/releases/tag/nightly);
the default install script still selects the latest stable release.
Pass `--prerelease` to select the advertised nightly commit's archive and checksum for your platform
(requires `jq` or a POSIX `awk`):

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/chendesheng/minecode/main/scripts/install.sh | sh -s -- --prerelease
```

Omit `--prerelease` to switch back to the latest stable release. Both modes
support `--output-dir DIR` for an isolated installation. Alternatively,
extract an archive and run `bin/minecode` from it.

The executable itself is a single native binary: the editor, workbench, UI,
terminal engine, Oniguruma and the main syntax grammars are linked or embedded
at build time. It is **not a single-file installation**. It resolves two
sibling directories relative to its own location:

- `share/minecode/extensions` — the pinned built-in extension catalog
  (manifests, language configurations, grammars, snippets, themes, icons).
  Without it the editor still opens files with the embedded fallbacks, but the
  full built-in language/theme catalog and its contributions are missing.
- `lib/minecode` — the optional extension host and retained executable
  extensions. Default installs omit TypeScript, HTML, CSS and Emmet
  language-feature packages and their shared SDK; install them from Open VSX
  as user extensions. The explicit full test build retains the pinned fixtures.
  Without the host, extension-backed features stay disabled (native
  JSON/JSONC/snippets support remains built into the binary); Bun 1.5+ (preferred)
  or Node.js must also be on `PATH` when this directory is present.

`share/minecode/extensions` and `lib/minecode/extensions` are not duplicates of
the same layer. The workbench scans `share` for declarative contributions
(manifests, language configurations, grammars, snippets, themes and icons). For
a built-in whose basename also exists under `lib/minecode/extensions`, the
implementation passes that `lib` directory to the extension host instead,
because it contains the bundled executable `main` and native assets. `share`
therefore supplies the catalog and editor-facing metadata; `lib` supplies only
the executable extension code. Keeping both lets a minimal install ship the
catalog while leaving the Node-backed features optional.

Keep the `bin/`, `share/` and `lib/` directories together when installing or
moving the editor. A release archive already has this layout.

## Building and testing

Workspace search uses the bundled PCRE2 library and the Zig directory walker. Building and running it requires neither a Rust toolchain nor a ripgrep executable.

Run package commands from the repository root. `zig build -l` lists them. They use
the checkout's `.zig-cache/`, including in a fresh worktree.

```sh
zig build ui-examples           # interactive gallery
zig build ui-example-hello      # one example
zig build ui-example-markdown   # Quick Open and a collapsible Full-Markdown.md
zig build ui-test               # standalone UI suite
zig build textmate-test         # tokenizer and baseline tests
zig build minimist-test         # argument parser tests
zig build json-language-server-test      # standalone JSON server
zig build markdown-language-server-test  # standalone Markdown server
zig build test-json                      # JSON server and workbench client
zig build test-markdown-language-service # Markdown server and workbench client
```

For a standalone invocation from inside a package directory, pass
`--cache-dir ../.zig-cache` or set `ZIG_LOCAL_CACHE_DIR` to the absolute
checkout cache path. CI's Zig setup supplies that variable.

```sh
zig build                                      # Debug build with vendored Oniguruma
zig build -Donig-static=false                  # opt into a system Oniguruma library
zig build -Doptimize=ReleaseSmall -Donig-static=true
scripts/install.sh --local                     # install ReleaseFast without debug info to ~/.local
scripts/install.sh --local --debug-info        # keep debug info for source-level debugging
scripts/install.sh --local --output-dir /tmp/minecode-dev  # isolated installation
zig build run -- <folder> [<file>...]          # open a workspace folder and files
zig build run -- <file>...                     # open files in an empty workspace
zig build run -- --session <file> [<folder>] [<file>...]
zig build test                                 # editor and ui library tests
zig build test-terminal                        # terminal tests without the editor
zig build test-oracle                          # strict Neovim/Helix conformance
zig build test-oracle-vim                      # strict Vim lane (gated in CI)
zig build test-oracle-helix                    # strict Helix lane (gated in CI)
zig build test-watcher -Dwatcher-only=true     # watcher tests without the TUI
zig build bench-open                           # Debug open/edit benchmarks
zig build bench-ui -Dbench-args="--runs 5 --markdown"
scripts/bench-regression.sh                    # compare ui benchmarks with the committed baseline
scripts/bench-baseline.sh <file>               # record a candidate ui benchmark baseline
```

The Node host, JSON server and extension-host interoperability commands are in
[Node extension host](#node-extension-host). Release builds and the CI matrix
are described in [design.md](design.md#build-packaging-and-ci).

### Installed TUI end-to-end tests

Run the actual installed ReleaseFast application (not `zig-out/bin/minecode`)
in a disposable POSIX terminal:

```sh
zig build host
scripts/install.sh --local --output-dir /tmp/minecode-e2e
zig build test-e2e -- --install-dir /tmp/minecode-e2e
```

`--output-dir` works in both installer modes and defaults to `~/.local`.
The launcher is at `<output-dir>/bin/minecode`; runtime assets remain beside
the installed executable under `<output-dir>/opt/minecode/`.
The test runner requires the installed Node host. The TypeScript gallery case
installs its own server. The runner uses the same process pool as the unit
tests. It creates a fresh workspace, HOME, profile and extensions directory
for each script. Steps and relaunches in the same script run in order.
Use `zig build test-e2e -Dtest-workers=4 -- --install-dir /tmp/minecode-e2e`
to limit concurrency to four scripts, or `-Dtest-workers=1` to run serially.

Each installed TUI workflow is a plain-text `.e2e` script under
`scripts/e2e/`. See the [DSL command reference](../scripts/e2e/README.md)
for writing new tests, selecting screen content, and running custom scripts.
Use `--check` to validate syntax without launching the application.

Use `--list` to enumerate workflows and `--test editor --test terminal`
to select tests (glob patterns are also accepted). Use `--artifacts-dir DIR`
to retain the last screen, raw terminal output, input sequence, and application
logs for failures. The optional `--suite languages` and `--suite smoke` runs
cover the installed catalog, themes, external CLI commands, Copilot, and
Simple Browser. The browser test requires Lynx. The default suite includes
terminal suggestions and the platform-specific task workflow.

CI stages the installed TUI suite on Linux, macOS and Windows. The runner
uses a POSIX PTY on Linux and macOS and ConPTY on Windows.

## Key reference

The command palette (F1, or Alt-P in terminals that cannot report the chord)
lists every registered command. All of these can be rebound in
`keybindings.json`.

| Action | Keys |
| --- | --- |
| Quit / save | `Alt-Q` / `Ctrl-S` |
| Reopen Closed Editor | `Ctrl-Shift-T` when the terminal forwards it |
| Suspend to the shell (POSIX) | `Ctrl-Z` |
| Quick open (type `>` for commands) | `Ctrl-P` |
| Command palette | `F1`, `Alt-P` |
| Find / replace in editor | `Ctrl-F` / `Ctrl-R` |
| Find in files | `Ctrl-Shift-F`, `Alt-F` |
| Undo a workspace Replace All | **Undo** in any affected editor (`Ctrl-Z` suspends) |
| Toggle side bar / panel | `Ctrl-B` / `Ctrl-J` |
| Focus side bar / status bar | `Ctrl-0` / `Ctrl-Alt-S` |
| Next / previous tab | `Ctrl-PgDn` / `Ctrl-PgUp`, `Alt-1..9` by position |
| Close tab | `Ctrl-W` |
| Split editor right / down | `Alt-\` / `Alt-Shift-\` |
| Switch editor group | `Ctrl-Alt-Left` / `Ctrl-Alt-Right` |
| Toggle terminal | `Alt-Shift-T` |
| Problems | `Ctrl-Shift-M` |
| Filter Problems | `Ctrl-F` in Problems. Left and Right move the caret. Up and Down recall previous queries. |
| Zen mode | `Ctrl-K Z` |
| Markdown preview to the side / toggle selected Markdown tabs in place | `Ctrl-K V` / `Ctrl-Shift-V` |
| Find in Markdown preview | `Ctrl-F` in a preview. Type to highlight matches; `Enter` / `Shift-Enter` move next / previous; `Escape` closes and keeps the current match selected. Click the arrow or close controls or drag the left edge to resize the find bar. |
| Navigate a Markdown preview | `j` / `k` scroll one rendered row, `Ctrl-D` / `Ctrl-U` scroll half a viewport, `/` opens find (same as `Ctrl-F`). |
| Search Again in the Search Editor, keeping the cursor position | `Ctrl-Shift-R` |
| Show or Focus Hover | Command Palette, `Space k` in Helix or `gh` in Vim |
| Suggest, toggle details while open | `Ctrl-Space` |
| Open suggestion details with the mouse | Hover the focused row and click its chevron. Use the close icon to collapse the details. |
| Accept a suggestion | `Tab` or `Enter`. Use `Shift-Tab` or `Shift-Enter` to switch between insert and replace when the provider supplies both ranges. |
| Suggestion status bar | Set `editor.suggest.showStatusBar` to `true` for Insert and Show More / Show Less actions. It defaults to `false`. |
| Rename / go to definition | `F2` / `F12` |
| Go to symbol / workspace symbol | `Ctrl-Shift-O` / `Ctrl-T` |
| Next / previous problem | `F8` / `Shift-F8` |
| Add cursor below / select next occurrence | `Ctrl-Alt-Down` / `Ctrl-D` |
| Move / copy line | `Alt-Up`/`Alt-Down` / `Shift-Alt-Up`/`Shift-Alt-Down` |
| Toggle line / block comment | `Ctrl-/` / `Alt-/` |

The Problems filter updates the text as you type. After 300 ms without
another edit, the tree or table shows the matches. When filtering hides
diagnostics, a wide panel shows the matching count. Enter returns to the
list with the query intact. Escape clears the query and returns to the list.

Press Tab in the query to focus **More Filters**. Enter or Space opens
the menu. Use the arrows to choose a severity, limit results to the
active file or change whether excluded files appear. Enter toggles
the selected option. Shift+Tab returns from the button to the query.

`Ctrl-Z` stops the process for shell job control: the workbench restores the
terminal modes, the invoking shell's prompt returns, and `fg` resumes the
window with a full repaint. A focused integrated terminal keeps `Ctrl-Z` for
the process running in it, and Windows builds have no equivalent stop. The
shortcut takes precedence over the editor's upstream `Ctrl-Z` undo; **Undo**
stays available from the command palette, and both commands can be rebound in
`keybindings.json`.

The integrated terminal runs through the native pty-host process. The
workbench starts the hidden host child automatically and falls back to the
in-process backend only for extension-owned PTYs and test seams. The host
currently stops with its workbench; live-process reconnection across window
reload is not yet enabled.

The integrated terminal and the modal editors have additional keys; see
their sections below and [vim.md](vim.md) / [helix.md](helix.md).

## Integrated terminal

The TUI has a bottom terminal panel backed by a native POSIX PTY or Windows ConPTY and the
[libghostty-vt](https://libghostty.tip.ghostty.org/vt/) terminal engine
(pinned in `build.zig.zon`). It is the terminal counterpart of VS Code's
xterm.js instance: VS Code's portable profile/environment/title/service code is
ported under `src/vs/{platform,workbench}/.../terminal/`, the pty replaces
node-pty, and libghostty-vt replaces xterm.js. Process exit wakes the host while
idle. The terminal flushes its last output before notifying listeners and closing its tab.

| Action | Shortcut |
| --- | --- |
| Toggle terminal panel | `Alt+Shift+T` (also "Terminal: Toggle Terminal" in the command palette) |
| New terminal | `Alt+Shift+N` |
| Kill active terminal | `Alt+Shift+W` |
| Previous / next panel terminal group | `Ctrl+PageUp` / `Ctrl+PageDown` while the terminal has focus |
| Resize panel | `Alt+Shift+Up` / `Alt+Shift+Down` (mouse drag is a follow-up) |

The panel handles interactive programs (alternate screen, colors, cursor
addressing), UTF-8 and grapheme clusters, scrollback, native PTY resize,
mouse and focus reporting, and bracketed paste. By default `Alt+Q` runs
**Quit Minecode** and `Ctrl+P` opens Quick Open. `Ctrl+C` and `Ctrl+Z` reach
the process in the terminal.

To send `Ctrl+P` and the chord prefix `Ctrl+K` to the shell, use these settings.

```json
{
  "terminal.integrated.commandsToSkipShell": ["-workbench.action.quickOpen"],
  "terminal.integrated.allowChords": false
}
```

An entry without a leading minus gives the command to the workbench.
Entries apply in order. Set `terminal.integrated.sendKeybindingsToShell`
to `true` to send most shortcuts to the shell, including the default quit
shortcut. Chords still follow `terminal.integrated.allowChords`. Panel
tab navigation and split navigation have their own handlers.

Terminal tabs form a resizable list beside the shell. By default the list is on
the right and hides with one terminal. The `terminal.integrated.tabs` settings
control visibility, side, click-to-focus mode, and the active title and actions
in the panel toolbar. The toolbar opens new terminals and offers profile and terminal-switch dropdown menus.
Opening the Terminal panel tab with no existing terminal creates one;
`terminal.integrated.hideOnStartup` can hide the view before creating a
terminal on first open.
Panel tabs use labels by default; set `workbench.panel.showLabels` to `false`
for icon-only tabs.
Split groups share the terminal area; each pane has its own PTY size, and the
list shows branch markers for group members.

**Terminal: Create New Terminal in Editor Area** opens a shell in an editor tab.
The side command opens one in an adjacent group. The terminal editor title's
`+` opens a terminal in the same group. Its dropdown selects a profile, and
Alt-click splits to the side. The
terminal tab context menus and command palette move an existing shell between
the panel and the editor area while keeping its PTY and scrollback.
`terminal.integrated.defaultLocation` can make editor tabs the default for
**Terminal: New Terminal**.

- Local terminals use the native POSIX or Windows ConPTY backend. Windows
  compilation is verified; its runtime requires native CI verification. Remote
  terminals and restoring processes after closing the workbench are outside
  this port.
- Extensions can create native process terminals, send text, use process-start
  environment collections and observe process/output/close events. Extension
  pseudoterminals and contributed profiles in the panel menu work through the
  same service. Shell-execution API events and disk persistence of extension
  environment collections remain open.
- The TUI represents browser codicons and split geometry with terminal cells.
  The side-list width is saved per profile.
- Terminal text selection/copy, find, link opening, and shell-integration
  decorations remain outside this slice.

- The integrated terminal panel does not forward kitty images; the workbench
  editor uses them for image previews (see **Image preview**). WebGL/ligature/
  unicode addons, persistent/remote terminals and accessibility mode are not
  ported.
- The terminal cursor uses the outer terminal's cursor shape; bar/underline
  cursor settings are approximated.

The full rationale and the phased scope are in
[terminal-ui.md](terminal-ui.md). `zig build test-terminal` runs the
terminal-specific tests without compiling the editor.

## Image preview

Markdown previews and extension READMEs can display PNG, JPEG, GIF, BMP, ICO,
TIFF and static SVG images in terminals with kitty graphics support. Animated
GIFs play in terminals that support kitty graphics animation; terminals
without animation support show the first frame. The image preview uses the
first image in animated GIF, ICO and TIFF files. Local `.ico` and
`.svg` files open in the image preview. Use the **Reopen as Source Text**
title action (or **Image Preview: Reopen as Source Text**) to edit the SVG
source; **Reopen as Image Preview** switches an SVG source tab back. The
editor-type dropdown in the breadcrumbs row also switches between **Text
Editor** and **Image Preview** and can save the default for matching files.
**Image Preview: Open in Text Editor** remains available for the
unsupported-terminal message button.

The first click in an unfocused image viewer gives it focus. Click again
to zoom in. Hold **Alt** on macOS or **Ctrl** on Linux and Windows while
clicking to zoom out. Scroll to pan, or hold **Ctrl** while scrolling
to zoom in smaller steps. On macOS, **Alt** with the wheel also zooms.

SVG text uses installed system fonts. Labels may be missing on systems without
a matching font or a suitable fallback. External images, filters, scripts and
animation in SVG are unsupported.

## Settings, themes, and keybindings

Enable `editor.formatOnPaste` for languages with a range formatter or
`editor.autoIndentOnPaste` for languages with indentation rules and
`editor.autoIndent` set to `full`. Both paste options default to off and
apply to single-cursor pastes. Set `editor.autoIndentOnPasteWithinString`
to `false` to skip pastes starting or ending inside a string.

`editor.selectionHighlight` highlights other matches of selected text.
The default limit is 200 characters. Set `editor.selectionHighlightMaxLength`
to zero for unlimited length or enable `editor.selectionHighlightMultiline`
for multiline selections. `editor.selectedTextMatchMode` accepts
`findOptions`, `caseSensitive` or `caseInsensitive`.

The configuration service resolves defaults, the VS Code stable profile user
settings, the TUI profile user settings, the workspace-file settings and each
folder's `.minecode/settings.json`, in that order. When you open a single
folder directly, its settings file supplies the Workspace tab. The workbench
reads folder tasks from `.minecode/tasks.json` and extension recommendations
from `.minecode/extensions.json`. To use a task generated by an extension in
`.vscode/tasks.json`, copy its entry into `.minecode/tasks.json`. JSONC
comments and trailing commas are accepted. The TUI profile lives at
`<user-data-dir>/User/settings.json`; the VS Code profile layer is the normal
`Code/User` directory (`~/Library/Application Support/Code/User` on macOS,
`~/.config/Code/User` on Linux, `%APPDATA%\Code\User` on Windows).

In a configured user or workspace settings file, hover over the key text
to see **Unknown Configuration Setting** for an unregistered key. From the
keyboard, put the cursor on the key and run **Show or Focus Hover** from
the Command Palette. In normal mode, press `Space` then `k` in Helix or
`g` then `h` in Vim. This hint leaves the warning count unchanged. JSON
schema warnings still count. Other applications' files named `settings.json`
do not receive Minecode settings hints.

Press `Ctrl+,` or choose **Manage → Settings** to open Settings in a centered
floating editor. **Preferences: Open Settings (UI)** always opens the graphical
editor, even if `workbench.settings.editor` selects JSON. Both versions float
by default. Set `workbench.editor.useModal` to `"off"` to open them as tabs.
With an empty search, press `Esc`, click outside or use **×** to dismiss the
pane. The terminal must send a distinct key sequence for `Ctrl+,`, such as
CSI u or xterm modifyOtherKeys. The other title buttons move the editor into the main group (**↗**)
or maximize and restore the pane (**□**). Drag the header to move it, or
drag the sides or bottom to resize it.

The gear
sits just above the foot of the default activity bar (one blank cell below it)
or in the status bar beside the notification bell when
`workbench.activityBar.location` is `top` or `bottom`. Type to search, or
click **Filter Settings** at the right end of the search box. Click a checked
filter again to remove it. **Stable**,
**Preview** and **Experimental** replace one another. Type `@` for suggestions
such as `@modified`, `@feature:terminal`, `@lang:`, `@ext:` and `@id:`.
The clear icon beside the filter button erases the whole query and focuses
search. `Esc` dismisses open suggestions first, then clears the query.
When a tag filter leaves no matches, **Clear Filters** keeps your search words.
In plain icon mode the clear and filter buttons use `×` and `▽`.

Settings opens on **Commonly Used**. Expand a category
in the left tree to browse its subcategories. The category tree and the settings
list scroll independently. Use the wheel over either pane or drag its scrollbar.
The number beside each category shows its total while browsing and its
matching settings during a search. The header tabs select user, workspace or, in a
multi-root workspace, a specific folder; each edit is written through the
JSONC-preserving configuration-editing path, so comments and formatting stay
intact. Boolean, enum, number and string settings are editable in the list;
click a checkbox or press Space on its row to toggle it. Checkboxes use Nerd Font outlines by default and ☑ / ☐ with `workbench.iconMode` set to `plain`. Click a single-choice dropdown or
press Enter on its row. Hover or use the arrow keys to highlight an option, Enter to
save it, or Escape to cancel. Search for **Guides: Bracket Pairs** and choose
`true` to enable rainbow vertical bracket-pair guides, `active` for only
the active pair, or `false` (the upstream default). The Settings UI writes
booleans as booleans and enum strings as strings. A colored line along the left edge marks a
setting configured in the selected target. Text and number fields have their
own input background. Flat object settings show **Item** and **Value**
columns. Arrays and file patterns use lists. Click **Add Item** or **Add
Pattern** to add an entry. Enter accepts
the field, Escape cancels, and Delete removes a selected item. `Shift+F9` or a right-click opens the row menu (Reset
Setting, Copy Setting ID/JSON/URL, Edit in settings.json). In a recognized
settings resource, **Open Setting Under Cursor in Settings UI**
resolves the key on the cursor line and opens the filtered catalog. **Open
Default Settings** shows the generated defaults as read-only JSONC in the
Settings tab. The keybindings editor, settings sync, policy/managed settings and
workspace-trust filtering are not available; use
**Preferences: Open User Settings (JSON)** or
**Preferences: Open Keyboard Shortcuts (JSON)** for the raw files. All settings
files are watched and reload automatically.

Color themes are discovered from the enabled declarative extension catalog;
`workbench.colorTheme` defaults to `Dark 2026`. Syntax colors, `workbench.colorCustomizations`,
`editor.tokenColorCustomizations` and semantic token rules are applied live
when the theme or settings change. Set `workbench.iconTheme` to a file icon theme
ID such as `vs-seti`, or to `null` to hide file and folder icons across the
workbench. Workbench controls use the ported Codicon catalog and Nerd Font
glyphs by default; set `workbench.iconMode` to `plain` to render each
control's fallback text when your terminal font lacks the glyphs.

**Preferences: Color Theme** (`Ctrl+K Ctrl+T`), **Preferences: File Icon
Theme** and **Preferences: Product Icon Theme** open pickers for the installed
themes. Highlighting an entry previews it, Escape restores the previous theme,
and Enter writes the selection to the settings target that already carries the
setting (user or workspace). The color picker groups light/dark/high-contrast
themes and keeps `Dark 2026`/`Light 2026` first; its gear button opens the
system-color-mode setting. The file icon picker offers **None**, which stores
`"workbench.iconTheme": null`. **Preferences: Toggle between Light/Dark
Themes** switches to the opposite preferred theme (it explains instead when
`window.autoDetectColorScheme` is enabled), and **Preferences: Try New Default
Themes** switches between `Dark 2026` and `Light 2026` and resets the preferred
settings. "Install Additional ..." entries open the Extensions view search;
marketplace theme previews and `Developer: Generate Color Theme From Current
Settings` are not ported.

User keybindings are read from the VS Code profile `keybindings.json` and then
`<user-data-dir>/User/keybindings.json` (later entries win). The upstream
JSONC array format is supported: platform `key` variants, chords, `when`,
`args`, `systemWide` and `-command` removals. **Preferences: Open Keyboard
Shortcuts (JSON)** opens the TUI file; **Preferences: Open Default Keyboard
Shortcuts (JSON)** opens a generated, read-only listing of the registered
defaults (the upstream "other available commands" footer is not ported yet).
User bindings resolve before defaults; bindings whose command is not registered
in the terminal are ignored with a log entry rather than swallowing the key.
Extension-contributed keybindings and the Keyboard Shortcuts editor are not
ported.

In Search, **Ctrl+R** toggles Replace. **Alt+C**, **Alt+W**, **Alt+R** and
**Alt+P** toggle Match Case, Whole Word, Regular Expression and Preserve
Case. **Ctrl+Shift+J** or **Alt+D** toggles query details. **Alt+Enter**
opens results in an editor or replaces the selected result when the result
list has focus and replacement is active. **Ctrl+Alt+Enter** requests
Replace All. Use `searchViewletFocus` in a `when` clause to scope a binding
to Search. The terminal's **Alt+P** Command Palette shortcut applies
outside Search.

The full configuration, theming and keybinding implementation record is in
[design.md](design.md#settings-themes-and-keybindings).

### Diff Editor settings

Press `Ctrl+,` and expand **Text Editor → Diff Editor**. You can also search
for a specific setting, such as `@id:diffEditor.wordWrap`. Changes apply to
open comparisons. The separate **Multi-File Diff Editor** category controls
cards and the file list.

- With **Render Side By Side** and **Use Inline View When Space Is Limited**
  enabled, diffs switch to inline when the diff editor is 80 columns wide or
  narrower. Set `"diffEditor.renderSideBySideInlineBreakpoint": 120` to switch
  at 120 columns instead. When you widen the editor past the breakpoint,
  side-by-side view returns after you finish resizing.
  If you previously set a pixel value, replace it
  with a column count or remove the override to use the default.
  Disable the first option for inline view at any width, or leave the first
  enabled and disable the second to keep side-by-side layout.
- Enable **Hide Unchanged Regions** to fold unchanged lines. The context,
  minimum and reveal counts each accept whole numbers of at least one.
  Click **Show all** or double-click the hidden-line count to expand a
  region. Click its gutter arrow to collapse it again. On compact cards,
  the same control expands and collapses the region. Scrolling another
  file into view preserves these choices. Moving the cursor into a folded
  region reveals the lines needed to show the cursor.
- **Hide Original Line Numbers** opens `settings.json` so you can specify
  `true`, `false` or `null`. With `null`, compact multi-file comparisons hide
  the original numbers and other inline comparisons show them.
- Highlight a **Word Wrap** or **Diff Algorithm** choice to read its
  description. Press Enter to save or Escape to cancel. The external and
  WebAssembly algorithm choices use the built-in advanced algorithm in
  Minecode because the external `@vscode/diff` runtimes are unavailable.

## Node extension host

The workbench half of VS Code's extension system is ported under
`src/vs/workbench/services/extensions/` and `src/vs/workbench/api/`. The
upstream Node-compatible host is reused from the pinned tree, bundled with
esbuild. At runtime a supported Bun (`bun` 1.5+ on `PATH`) is preferred and
Node.js is the fallback. This is optional: the editor and workbench run
without it, with the embedded grammars and grammar fallbacks.

```sh
cd host && bun install --frozen-lockfile --ignore-scripts  # esbuild, @vscode/ripgrep, @vscode/spdlog
cd .. && zig build host -Dgallery-extensions=false  # include pinned language servers and TypeScript SDK
zig build run -- [--user-data-dir <dir>] [--extensions-dir <dir>] [--logsPath <dir>] [<file>...]
zig build test-extension-host             # boots the extension host and runs TypeScript extension interop
```

CI uses the reusable `extension-host.yml` workflow to build the launcher and
both extension sets once per cache miss. The key tracks the pinned VS Code commit,
host sources, bundling scripts, manifest and lockfile, and gallery list.
Editor builds and tests download only the extension data, VS Code license and search
fixtures they need. Host consumers also restore the portable bundles, select
the target's MSAL binaries and run `zig build host -Dprebuilt-host=true` to
install them with target-specific runtime dependencies. Local builds still
bundle from the pinned sources by default.

The native binary resolves executable extensions from its install prefix.
The full test fixture (`zig build host -Dgallery-extensions=false`) builds the launcher and executable
extensions from the pinned checkout. These provide TypeScript/JavaScript, HTML, CSS/Less/SCSS, Emmet,
PHP, Git Base, Search Result, configuration and manifest authoring, Merge Conflict,
Simple Browser, Terminal Suggest, GitHub and Microsoft authentication, and the
npm, Grunt, Gulp and Jake task providers. Tasks can launch native shell/process
executions and extension-owned custom pseudoterminals. Workspace
`.minecode/tasks.json`, the profile `User/tasks.json`, and the tasks section of
a `.code-workspace` are loaded; version 2.0 process/shell tasks support OS
overrides, build/test groups (multiple defaults open a picker), dependsOn graphs, presentation options and the
built-in `$msCompile`/`$tsc`/`$go`/`$gcc` problem matchers plus inline
single-line matcher objects. Legacy 1.0.0/0.1.0 configurations are converted (including
`suppressTaskName`/`taskSelector` and global-command default build tasks),
`${input:promptString}`/`${input:pickString}` prompts are supported
(pickString honors its `default` selection), and
`runOptions.runOn: "folderOpen"` tasks run when
`task.allowAutomaticTasks` is `"on"`. `dependsOn`-only compound tasks complete
after their dependencies without launching a terminal; `dependsOrder: "parallel"`
starts all dependencies before waiting, while `"sequence"` waits for each; a
failing dependency prevents the parent task from starting. Single-line and multi-line matcher objects, background watching
begin/end patterns, extension-contributed `problemPatterns`/
`problemMatchers`, `${config:key}` values, and matcher `applyTo`
open/closed-document filters are resolved too. Every configured matcher gets
its own collector, so one task can contribute markers from several matchers.
The workspace and profile task files are associated with a built-in JSON schema
for validation and completion. Exited task terminals are kept mounted and
relaunched on rerun unless `presentation.panel` is `"new"` or
`presentation.close` is true; `"shared"` terminals are reused across tasks in the same
`presentation.group`, while `"dedicated"` stays per-task; reusable terminals show the upstream reuse
message unless `presentation.showReuseMessage` is false, `presentation.clear`
clears the terminal before the next run, and `presentation.echo` writes the
command line into the terminal. Rerun Last Task reloads a configured task by id unless
`runOptions.reevaluateOnRerun` is false. Dirty file editors are saved before a task starts unless
`task.saveBeforeRun` is `"never"` (untitled editors are outside the terminal
save path). After the window is restored, `runOptions.runOn: "folderOpen"`
tasks run if you set `task.allowAutomaticTasks` to `"on"` in user settings.
An explicit `"off"` suppresses both the prompt and the tasks. Without an
explicit choice, Minecode can prompt once per workspace. A folder's own
settings cannot grant permission. **Manage Automatic Tasks** changes the
user setting. Select **Running Tasks** in the status bar to see active tasks.
`runOptions.instanceLimit` permits multiple concurrent instances of the same
task, and `runOptions.instancePolicy` is honored when the limit is reached
(`terminateNewest`/`terminateOldest` restart an instance, `silent` ignores the
rerun, `warn` logs the limit, and `prompt` opens an instance picker). Recently run
tasks are kept in profile storage and appear as a **Recent tasks** picker entry. The build installs their bundles, language
servers and TypeScript SDK under `lib/minecode` in the same prefix
as `zig build` (including `--prefix`). Default local builds and releases omit the four optional
language-feature packages and shared SDK. The ordinary native build requires
no Node or Bun installation. The host receives the same enabled, deduplicated installed
inventory as the declarative registry, including user and declarative-only
extensions. Bundled system extensions use the installed runtime bundle when
present; otherwise the catalog location is used.

Windows CI includes a pinned extension-host startup and extension activation/RPC
interop test. The integrated terminal's PTY support remains a separate
Windows gap. Host stderr is written to `<data dir>/extension-host.log`, normally
`<user-data-dir>/logs/extension-host.log`, so it cannot corrupt the TUI frame.
`zig build test-extension-host` is skipped unless `host/dist/extensionHost.mjs` and the
TypeScript extension fixture are present.

See [design.md](design.md#node-extension-host-experimental) for the transport,
RPC table pin and remaining host work, and [extensions.md](extensions.md) for
the port status.

## Extensions side panel

The Extensions activity (`Ctrl-Shift-X`, `View: Show Extensions`) has a shared
search header and registered query-specific views. Installed extensions are
shown by default; a fresh user inventory also shows Popular results, while
workspace recommendations come from `.minecode/extensions.json` or a workspace
configuration file, respecting unwanted recommendations. `@builtin` separates Features, Themes and Programming
Languages. `@installed`, `@enabled`, `@disabled`, `@updates`, `@outdated`,
`@recentlyUpdated`, `@recentlyPublished`, `@restartRequired`, `@recommended`,
`@popular`, `@contribute:<feature>`, category, tag, file-extension and ID
filters select local or gallery views. A sort-only search sorts the installed
view; exact IDs resolve installed extensions before querying Marketplace. Ctrl+Space or the search filter control completes query tokens.
Extensions can now open a quick pick or input box using the shared terminal
picker. Type to filter, use Up/Down to select, Enter to accept and Escape to
dismiss. In multi-select pickers, Ctrl+Space toggles the active item (or
click the row); Enter confirms the checked entries. Tab and Shift+Tab
navigate the extension's header and item buttons; Enter invokes the focused
button. Password inputs are masked. File/folder dialogs and richer
resource-specific presentation are not yet ported.

Extensions may contribute native sidebar or panel tree views. Open their activity
container, panel tab or Explorer section, or use the registered **Focus on … View**
command. Up/Down navigate, Left/Right collapse or expand, and Enter runs an
item command (or toggles a branch). Providers load children asynchronously;
conditional views appear when their extension sets the relevant context.
Secondary-sidebar contributions, custom menus and inline actions
are not yet fully supported.

The gallery is Open VSX by default, using its native search and identifier
APIs. `MINECODE_EXTENSION_GALLERY_URL` can override the gallery endpoint.
The compatible query transport remains available for other compatible
providers and search criteria the native API does not support. This registry
adaptation is an intentional difference from upstream VS Code. In a default release, install optional language
features by searching for `@id:vscode.typescript-language-features`,
`@id:vscode.html-language-features`, `@id:vscode.css-language-features` or
`@id:vscode.emmet`, then choosing Install. Syntax highlighting and basic
editing are available without these downloads. See the
[release inventory and qualification](design.md#open-vsx-gallery-and-slim-releases). Searches are delayed, cancellable and paged
on scroll; publisher, install counts, ratings, channel and update metadata
appear in list rows and the editor. The extension icon remains unchanged when
a pre-release bookmark is shown.

For Go, install `@id:golang.Go` and provision Go and gopls compatible with your
module. Open a Go module folder. Enable `go.inlayHints.parameterNames` for
parameter-name hints (the Go extension forwards its own hint settings to
gopls). The Go Explorer, Package Outline and Testing
activity use the genuine extension's providers. Run individual tests, all
tests or benchmarks from Testing Explorer, rerun failures and cancel a run.
Select a test and use **Execute Using Profile...** to choose **Go (Profile)**;
the extension's Profiles tree displays the run's CPU profile. **Go: Toggle
Test Coverage In Current Package** highlights covered and uncovered ranges,
and **Go: Locate Configured Go Tools** opens a read-only untitled report.
See [Go qualification](open-vsx-compatibility.md#go-qualification-on-macos).

For C#, install `@id:muhammad-sammy.csharp` and let the gallery install its
.NET runtime acquisition dependency. Install a .NET SDK compatible with your
project, then open the project or solution folder. The genuine Roslyn server
has been exercised with project references, completion, hover, signature help,
diagnostics, cross-project navigation/rename, quick fixes, formatting, CodeLens,
semantic colors, inlay hints, generated/metadata source and real xUnit tests.
The extension can generate project assets; use **Tasks: Run Task** →
**Workspace tasks** → **build** to run the generated build task. Its
`$msCompile` errors and warnings appear in Problems and are cleared on a
subsequent clean build. Interactive debugging and other task matcher types
remain gaps. See [C# qualification and remaining features](open-vsx-compatibility.md#c-qualification-on-macos).

Manifest-contributed tree views can appear in their own sidebar activity or
panel tab and receive normal focus/visibility events.

Extensions can request non-debug adapter launches (including Java Test JUnit
runs) through the real Node host. Interactive debugger views and breakpoint
controls are not available.

Clicking a row or pressing Enter opens a read-only, singleton extension editor
preview tab, not `package.json`. Its tabs display README, registered Features,
changelog, dependencies and extension pack when available. Dependency and pack
links open the corresponding extension detail editor. Features include
commands, settings/defaults, languages, themes, activation events, API
proposals, JSON validation, debugger declarations, colors, views and view
containers, custom editors, language packs, authentication providers,
notebooks and notebook renderers, plus actual local host activation status.
The contribution tables describe manifests; they do not imply that all of
those contribution runtimes are implemented. The responsive additional
details pane shows installation information, Marketplace dates, categories and
resource links. The terminal uses shared Markdown layout rather than browser
webviews, fetching gallery documentation asynchronously. README images render
through the terminal image layer when the terminal supports kitty graphics;
only `https:` and `data:` sources display, matching the details webview's
`img-src` policy, while local/relative sources keep their alt text. Fenced
code blocks in README and changelog use the active theme's TextMate syntax
colors. Arrow keys switch tabs or scroll; Tab moves between content, actions
and navigation. List and editor
actions expose Enable/Disable (global and workspace), Install/Update,
Uninstall, release/pre-release switching, and specific version selection. The
shared management menu (the detail editor gear and row context menu) includes
checked extension/publisher Auto Update preferences.
Dependency and pack relationships are resolved for installation and checked for
uninstall and enablement; confirmation is requested when other members change.

Gallery installation stages downloaded VSIX packages in the effective user
extensions directory (`--extensions-dir`, `MINECODE_EXTENSIONS`,
`MINECODE_PORTABLE`, or `~/.minecode/extensions`), validates identity, version,
engine and archive entries, and publishes the selected versions together.
The active version is recorded in the extension profile; cached versions can
be selected again. Open VSX Ed25519 signatures are verified natively when
available; unsupported signatures are not treated as verified. The command
`Extensions: Install from VSIX...` accepts a local package path or a Git
repository URL, building Git sources like `--install-extension <git-url>`.
Uninstalling removes the user extension package directories as well as the
profile selections. Built-ins cannot be uninstalled. Global enablement is
persisted in `<user-data-dir>/User/globalStorage/extensions.state.json` under
`extensionsIdentifiers/disabled`; workspace overrides are persisted separately.

Update checks are independent of sidebar searches. The configuration controls
`extensions.autoCheckUpdates`, `extensions.autoUpdate`,
`extensions.autoUpdateDelay` and `extensions.verifySignature` govern checks
and delayed unattended installation; unattended updates require verification
and the upstream automatic-update eligibility policy (enabled and unpinned by
default, with explicit selection when global automatic updates are off). Host inventory changes use
extension-host deltas where supported; activated extensions that cannot be
removed live expose Restart Extensions. Newly installed language services
such as TypeScript can activate without a restart, including their new
configuration defaults. Languages, grammars, snippets, color and file-icon
themes, contributed native views, terminal profiles and command declarations
update in the existing window when an inactive extension is installed,
removed or replaced. Active extensions still require a host restart when
removed or updated.

Proposed API names are validated against the pinned host. Installed user
extensions do not automatically receive the proposals they list in their
manifest. The bundled product authorization list takes precedence; for an
explicit local grant, start Minecode with
`--enable-proposed-api publisher.extension` (repeat for each extension, or use
`--enable-proposed-api=publisher.extension`). The flag without an ID explicitly
authorizes declared, known proposals for all extensions. Authorization does
not implement a missing proposal or guarantee extension compatibility.

Remaining portable parity gaps include full profile/server management,
additional recommendation sources, chat/MCP-specific feature renderers and
runtime error/access telemetry, dynamic declarative contribution
registration, and the complete trust and extension-policy services. The
terminal uses text/glyphs instead of gallery artwork and browser webviews;
remote/web extension hosts and browser file-picker multi-selection are not
implemented. See [the extension system documentation](extensions.md).

## Zig and ZLS

Install `ziglang.vscode-zig` in the effective extensions directory and build the
Node host (`zig build host` installs the current runtime; a native-only rebuild
leaves the installed Node bundle unchanged). With Zig and ZLS installed
locally, enable `"zig.zls.enabled": "on"` in the VS Code settings used by the
editor. The extension can discover Zig on PATH; set `"zig.path"` or
`"zig.zls.path"` explicitly to select a particular executable. The real Zig extension 0.7.0 with Zig/ZLS 0.17.0 has been
verified to activate from a standalone Zig file and a workspace containing
`build.zig`, return hover content from ZLS, and publish both Zig language
status items to the status bar. Incremental document edits are reflected in
subsequent ZLS hover responses. The Zig extension’s ZLS output command opens
the real file-backed Output panel. Go to Symbol in Workspace (`Ctrl-T` or
type `#` in Quick Access) queries real ZLS workspace symbols and opens their
source locations. Expand/Shrink Selection also consumes language-server
selection ranges, syntax folding uses the server’s folding ranges, and
Trigger Parameter Hints displays server-provided signatures and active
parameters in an editor content widget. Rich documentation and scrolling
remain outstanding. Rename Symbol (`F2`) prepares the symbol with its provider
and applies workspace edits or opens the existing refactoring preview. Semantic
tokens are applied to the normal syntax-token pipeline with document and
viewport-range providers, including theme rules and incremental result IDs.
Inlay hints display themed, tracked injected text, support provider resolution
and hover, and navigate on modifier-click without modifying document text. The
negotiated capabilities are recorded in
[the reference capture](zig-zls-reference-capabilities.json). The advertised
ZLS capability matrix is verified with the real extension/ZLS and the
mandatory mock languageclient fixture on macOS; full upstream fidelity and
Linux/Windows real-Zig runs remain unverified. The default end-to-end suite
also runs a real `vscode-languageclient` against a deterministic mock LSP server,
including nested save and workspace edits. The opt-in real-Zig suite also opens this repository as a workspace and
checks its actual `range.zig`/`position.zig` sources, including a semantic-color
change in the default Dark 2026 theme's terminal cells, cross-file navigation,
workspace symbols, inlay hints and rename preparation without writing source
files. It also paints and scrolls `src/tui/wakeSignal.zig` while real ZLS
semantic and inlay updates arrive.

The intermediate bundles under `host/dist` are also used by the repository's
interop tests. The host transports use Unix sockets on macOS/Linux and Windows
named pipes, with a shared Node launcher.

In a Markdown file preview, hover popup, completion documentation or extension
details/changelog, drag across the rendered text and press **Ctrl+C** to copy
the selection as plain text. Markdown syntax and popup controls are not
included; wrapped prose is copied as a continuous paragraph. A plain click
clears the selection; links still activate on a click rather than a drag.
The extension detail header (name, publisher/version metadata, description and
status) and empty-state messages are selectable in the same way; action
buttons, tabs and the feature list are not.

Markdown tables in previews and extension READMEs resize with the pane.
Column alignment applies to the header and body. In narrow panes, cells wrap
at word boundaries. Hover popups cap the width of each column at 24 cells.

Markdown lists keep wrapped lines aligned under the item text. Numbered lists
start at the first marker's number. In embedded HTML, `<ol>` accepts `start`
and `reversed`, and `<li value="…">` sets the number for that item and the
sequence that follows.

Markdown task lists show `- [x]` as ☑ and `- [ ]` as ☐. The checkboxes are
read-only. Edit the marker in the Markdown source to change the task state.

In Markdown previews and extension READMEs, icons and badges flow alongside
text and links. Use `<img src="icon.png" width="16" height="16">` to request
a 16-pixel square in a local preview. On an 8×16 cell grid, this occupies
two columns and one row. Specifying just one dimension preserves the image's
aspect ratio. Images without dimensions use their natural size, limited by
the available width. Animated GIFs play automatically where kitty graphics
animation is supported; otherwise the first frame is shown. A terminal without
kitty graphics shows the alt text.

In a Markdown preview or extension README, click the triangle or the summary
of a `<details>` section to open or close it. A section with `<details open>`
starts expanded. You can drag across the summary to select its text.

Click a link in a Markdown preview to follow it. Heading and footnote links
scroll to their targets. A link to another Markdown file opens its preview. A web link
opens in your browser. To open linked Markdown files as source, set
`"markdown.preview.openMarkdownLinks": "inEditor"`.

Press **Ctrl-F** or **/** in a Markdown preview to search the rendered text.
Matching text is highlighted, the current match scrolls into view, and
**Enter** or **Shift-Enter** (or the arrow controls) moves to the next or
previous match. **Escape** closes the find bar and keeps the current match
selected. **j**/**k** scroll one rendered row and **Ctrl-D**/**Ctrl-U** scroll
half a viewport. Editing the source clears the active search; the find bar
stays open so you can search again.

Markdown preview uses KaTeX from the optional host to render Greek symbols,
roots, fractions and scripts in inline, display and fenced math. Unsupported
expressions keep their TeX source. Set `markdown.math.enabled` to `false` to
turn off equation rendering. Math still uses the optional Node host; the Mermaid
renderer does not.

Mermaid fences render through the external
[`merman-cli`](https://github.com/Latias94/merman) renderer, with no Node.js or
browser involved. In kitty and Ghostty the diagram is drawn as a PNG image;
other terminals show Merman's Unicode diagram. If an image cannot be produced,
Merman's ASCII form is used, and a diagram it cannot parse keeps the original
fence. Install the renderer with `brew install merman-cli`,
`cargo install merman-cli --version 0.12.3 --locked`, or a prebuilt release and
put it on `PATH`. `MINECODE_MERMAN_CLI=/path/to/merman-cli` selects another
binary. Extension Details and Changelog tabs use the same renderer. Linux musl
and other platforms without a Merman build keep the code fence.

With shell integration enabled, **Ctrl+Space** opens completion suggestions for
the current command in Bash, Zsh, fish or PowerShell. Select a suggestion to
insert it at the prompt. Running the command takes a separate Enter.
Each terminal has its own completion session. Closing a terminal cancels its
outstanding requests.
The terminal reads prompt boundaries from OSC 133 and the directory from OSC 7.

**GitHub: Publish to GitHub** opens the GitHub CLI repository creation wizard
in the current repository or workspace. **Ports: Forward a Port** accepts a
port number or a local address such as `localhost:3000`. The tunnel view
asks the registered provider to run the Microsoft Dev Tunnels CLI in an
integrated terminal.
The temporary tunnel uses private access. Stop it from the Ports commands or
with Ctrl+C in that terminal. These commands require `gh` and `devtunnel`,
respectively, on PATH. [Dev Tunnels CLI](https://learn.microsoft.com/azure/developer/dev-tunnels/cli-commands)

## Extension accounts

Open **Accounts: Manage Accounts** and choose GitHub or Microsoft to list
accounts, start sign-in or sign out of a selected account. When an extension
requests a session, the editor shows its ID, provider and requested scopes for
approval. The secret store and consent grants persist in the profile: extension
secrets live in a `0600` `secrets.json` under the profile's global storage
directory, and account access is stored in application state. GitHub device-code
sign-in can be selected with
`"github-authentication.preferDeviceCodeFlow": true`. Terminals that support
OSC 52 can copy the displayed code. Copilot uses its own sign-in command below.

## Extension tasks

Run **Tasks: Run Task** in the command palette. Select the provider, then a
detected task. Its process starts in the integrated terminal using the working
directory supplied by the extension. For Grunt, Gulp and Jake, enable the
corresponding `grunt.autoDetect`, `gulp.autoDetect` or `jake.autoDetect`
setting with the value `"on"` and install the project’s task runner.

Workspace tasks are read from `.minecode/tasks.json` (not `.vscode/tasks.json`).
A minimal build task:

```json
{
  "version": "2.0.0",
  "tasks": [
    { "label": "build", "type": "shell", "command": "zig build",
      "group": { "kind": "build", "isDefault": true } }
  ]
}
```

Also available: **Run Build Task** (`Ctrl+Shift+B`), **Run Test Task**,
**Rerun Last Task**, **Restart Running Task**, **Terminate Task**, **Show
Running Tasks**, **Configure Tasks**, **Configure Default Build Task**, **Open
User/Workspace Tasks** and **Show Task Log**. The task log is the `tasks`
channel in the Output panel. Shell/process output remains in the integrated
terminal, as in VS Code.

## Simple Browser

Install Lynx on the terminal host and put `lynx` on `PATH`. Open the command
palette, select **Simple Browser: Show** and enter an HTTP or HTTPS URL. The
page opens in an editor tab. Press Enter on a link to follow it and Left to go
back. Pages that require a graphical browser or client-side JavaScript need a
different renderer. [Lynx](https://lynx.invisible-island.net/)

## Copilot inline completions

Build the native editor and host, install GitHub’s language server, then start
the editor with the server executable selected. The adapter reads its executable
from the process environment. Model content and cursor events schedule inline completion requests; changing editors or opening Suggest cancels them. [GitHub Copilot Language Server](https://github.com/github/copilot-language-server-release)

```sh
bun install --cwd host --frozen-lockfile --ignore-scripts
zig build
zig build host
npm install -g @github/copilot-language-server@1.574.1
MINECODE_COPILOT_SERVER=copilot-language-server zig-out/bin/minecode example.py
```

Open the command palette and run **GitHub Copilot: Sign In**. The status bar
shows a device code. Run the same command again to open GitHub and enter the
code. After signing in, type in a supported file. Inline suggestions can insert
text at the cursor or replace text that follows it. Strikethrough marks the
characters a suggestion would remove. Tab accepts the suggestion,
Escape dismisses it, and Undo restores the previous text. Multiline suggestions
show their first line with a return marker and insert the full text on acceptance.
When the server returns next edit suggestions, moving the cursor asks for one
and it is rendered at its target range. Tab jumps to an edit outside the cursor
(a second Tab accepts it), Escape rejects it, and Undo restores the previous
text. `github.copilot.nextEditSuggestions.enabled` turns next edit suggestions
off.
Use **GitHub Copilot: Sign Out** to end the session. The adapter honors
`github.copilot.enable` per language and `editor.inlineSuggest.enabled`.

## Vim

Vim is a compiled-in built-in extension (`minecode.vim`), enabled
with `"vim.enabled": true` in the user settings or after startup with the
`Vim: Enable` / `Vim: Disable` commands; both persist the user-level
`vim.enabled` setting. It does not use the Node extension
host. The editor core knows only the generic built-in extension and
key-input interfaces; the Vim extension registers its own key handler through
them. The normal/insert/replace/visual character/line/block modes, counts, motions
(`{`/`}`, `(`, `)`, `H`/`M`/`L`, `gj`/`gk`, `f`/`t`), operators, text objects, marks, macros,
registers, undo/redo (`u`/`U`/`Ctrl-R`), visual-block `I`/`A`, dot-repeat,
incremental regular-expression search (`/`, `?`, `n`, `N`) that previews the
match while the prompt is typed and highlights every match with the Ctrl+F
find-match colors, the workbench editor navigation history (`Ctrl-O`/`Ctrl-I`),
viewport commands (`zz`/`zt`/`zb`, `Ctrl-D`/`U`) and the
basic `:` commands (`:w`, `:q`, `:q!`, `:wq`, `:e`, `:bn`, `:bp`, `:bd`, `:sp`,
`:vsp`, `:noh`/`:nohlsearch`) are implemented in Zig.
Closing the last view with `:q`, `:q!`, `:wq` or `Ctrl-w q` quits Minecode.

Vim uses the editor's own state instead of a parallel history:

- `u`/`Ctrl-R` call `Editor.undo()`/`Editor.redo()`. One insert session or
  operator change is one editor undo group; no diff tracker is kept.
- Insert mode uses the regular editor key dispatch for typing, completion,
  snippet navigation, automatic closing pairs, and indentation.
- `j`/`k` use the editor's `leftoverVisibleColumns`, so the visible column is
  preserved across tabs, wide characters and short lines; at the first and last
  line the motion is a no-op that keeps the remembered column.
- In Visual mode, `o` swaps the anchor and cursor. In a block, `O` moves to
  the other corner on the same row. `gv` reselects the last Visual area.
  Use `gn` or `gN` to select a search match or extend to another match.
  `ip` selects the current paragraph and `ap` includes adjacent blank lines.
- With multiple lines selected, `Ctrl-A` and `Ctrl-X` change the first
  selected number on each line. Prefix either with `g` to increase the
  amount on each successive line containing a number.

Vim-style list navigation mirrors VSCodeVim and works regardless of
`vim.enabled`: with the Explorer, Search results, Source Control, Outline or
multi-diff file list focused, `j`/`k`, `h`/`l`/`o`, `g g`/`G` and
`Ctrl-D`/`Ctrl-U` run the ported `list.*` commands. Pressing `/` in the
Explorer or Outline opens a search input in the side bar title row; typing
jumps to the first visible label with that prefix, Enter keeps the match and
Escape restores the previous selection. Text inputs and views without a
registered list ignore the list keys. Override the keys in `keybindings.json`.
In the Explorer, `a` creates a new file, `r` renames the selected item and
`d` deletes it; these bindings follow the same always-on, `keybindings.json`-
overridable model and honor the Explorer root/read-only/writable conditions.

The status bar keeps the mode label visible while a separate item shows
pending keys such as `2d3`. In both Vim and Helix, press `:` to edit a command
next to the mode. Use Left, Right, Home, End or a click to position the caret,
Backspace or Delete to edit, `Ctrl-W` to delete the preceding word and
`Ctrl-U` to delete back to the start. Enter runs the command and Escape
cancels it. The `/` and `?` search prompts keep their existing behavior.

The Vim caret is a block in Normal and Visual modes,
a bar in Insert mode, and an underline in Replace mode. Disabling Vim restores
`editor.cursorStyle`. See [vim.md](vim.md) for the supported feature list
and the deliberate non-goals (Vimscript, plugins and `.vimrc`).

## Helix

Press `/` or `?` to search forward or backward in the status bar. Press
`s` to select matches inside the current selections or `S` to split them
at each match. For example, press `%` to select the file, then `s` and
type `[0-9]+` to preview a selection for each number. Edit the pattern
with the same controls as `:`. Enter accepts the preview and Escape
restores the original selections. While the search prompt is open, the
selection moves to the first match; Helix does not highlight the other
occurrences. `K` and `Alt-K` also preview which selections a pattern will
keep or remove.

Helix is the second compiled-in modal editor (`minecode.helix`),
enabled with `"helix.enabled": true` or with the `Helix: Enable` /
`Helix: Disable` commands; both persist the user-level `helix.enabled`
setting. It uses the same editor-state ownership and raw key-input contract as
Vim, but follows Helix's selection-first model: `w` selects a word, `d` acts on
the selection, `x` selects a line, `%` selects the file, `s` selects regex
matches, and editing commands work on every selection. The normal/insert/select
modes, multiple selections, registers, macros, `.` repeat, incremental search
that previews the first match, command line,
goto/match/view/window/space minor modes, LSP navigation (`gd`/`gD`/`gy`/`gr`/
`gi`), hover, rename, code actions, document/workspace symbols and diagnostics
(`space s`/`S`/`d`/`D`/`a`/`r`/`k`, `[d`/`]d`), `g.` last modification,
editor-only `gw` two-key word hints with reveal-on-jump, linewise, surround and text-object
operations (`mi`/`ma`), and the `:` commands (`:w`, `:q`, `:q!`, `:wq`, `:e`,
`:reload`, `:bn`, `:bp`, `:bd`, `:sp`, `:vsp`, `:noh`, `:set`) are implemented
in Zig. Vim and Helix are mutually exclusive: enabling one disables and
persists the other off. Helix Insert mode uses the regular editor key dispatch
for suggestions, snippets, auto-closing pairs, and indentation. The status
bar shows `NOR` for Normal, `SEL` for Select and `INS` for Insert. Pending
keys occupy a separate item. The position item shows `1 sel` for a single
selection or, for example, `2/3 sels` for the second of three selections in
document order. The line and column follow the primary selection. Clicking
this item still opens Go to Line/Column. Helix uses a block caret in Normal and
Select modes and a bar in Insert mode. In Select mode the primary block uses
Helix's Gruvbox `ui.cursor.primary.select` colors (`#fe8019` background,
`#3c3836` foreground) and the other blocks use `ui.cursor.select` (`#d65d0e`
background, `#3c3836` foreground). Disabling Helix restores
`editor.cursorStyle` and the theme cursor colors.
Closing the last view with `:q`, `:q!`, `:wq`, `:x` or `Ctrl-w q` quits
Minecode.

In Helix a selected line break belongs to the line it ends. On the break
after line 1, `o` opens a new line 2 and `J` joins lines 1 and 2. `Alt-J`
selects each space inserted by the join. `_` trims whitespace from the
selection without changing the text.

Bracket matching and bracket text objects in both engines use the ported VS
Code bracket-pair AST, so they honor the language's configured bracket pairs
and skip brackets inside comments and strings; `< >` text objects require a
language configuration that declares them.
Press `F4` to show focus hints across the workbench. To remap this
terminal-only shortcut, bind `minecode.action.focusHints` in `keybindings.json`.
Each visible interactive control gets a two-character label.
Typing it focuses or activates the control. In a diff, use the label
on the gutter triangle to fold an expanded unchanged region. Escape, Tab
or scrolling exits hint mode.
See [helix.md](helix.md) for the supported surface and deliberate gaps.

## JSON, JSONC, TypeScript, and JavaScript

JSON, JSONC and snippets editors use the built-in native Zig JSON language
service linked directly into `minecode` (activated lazily on first JSON/JSONC/snippets
document, with no Node or `lib/minecode` requirement). Diagnostics appear as
severity-colored squiggles, overview-ruler marks, Problems entries and status-bar
counts; `Ctrl-Space` completion, hover, formatting, document symbols and
breadcrumbs come from the same in-process service. The `json.schemas`,
`json.validate.enable`, `json.format.enable`, `json.format.keepLines`,
`json.maxItemsComputed`, `json.schemaDownload.enable`,
`json.schemaDownload.trustedDomains`, `editor.foldingMaximumRegions`,
`editor.colorDecoratorsLimit`, `http.proxy` and `http.proxyAuthorization`
settings drive validation, completion, hover, formatting and schema fetching.

TypeScript and JavaScript use the real `typescript-language-features`
extension through the Node host: tsserver diagnostics, completion, hover,
go-to-definition/implementation/references, go-to-symbol, formatting and
breadcrumb symbols. Open Definition to the Side opens the target in the
configured neighboring editor group. Peek Definition, Declaration, Type
Definition, Implementations and References show targets in the reference peek
widget: an embedded preview editor on the left and the grouped reference tree
on the right. The preview resolves other files asynchronously, highlights the
selected reference and falls back to a placeholder when a document cannot be
resolved. Click a tree row to preview it, use Enter or double-click to navigate,
Ctrl/Cmd+Enter to open to the side, F4/Shift+F4 (or F12/Shift+F12) for
next/previous reference, Ctrl/Cmd+K F2 to switch focus, and Escape to close
(unless `editor.stablePeek` is enabled). The split ratio and height persist in
storage. Without the host bundle, TS/JS tabs keep the bundled
grammar and indentation behavior. CodeLens, semantic tokens, inlay hints and
the remaining language features are forwarded through the ported
language-feature bridge.

The editor core is UTF-8. Position-bearing RPCs convert between the host's
UTF-16 code units and the editor's UTF-8 byte columns at the extension-host
and TextMate boundaries. See
[design.md](design.md#language-features-and-built-in-extensions) for the full
feature and RPC status.

## Markdown language features

**Open Link** (`editor.action.openLink`) looks for a link at the end of
each selection in the focused editor. With multiple cursors, place one
cursor on each link you want to open. Replacing the document cancels any
pending lookup for that editor.

`markdown` documents use a native in-process Markdown language service with no
Node or `lib/minecode` requirement. It supplies document symbols, folding,
document links and `editor.action.openLink`, definitions, references, rename,
document highlights, smart selection, path completions (including workspace
header completions through `markdown.suggest.paths.*`), hover, workspace
symbols, link-definition code actions, file-move link updates and Markdown
validation diagnostics. Outline, breadcrumbs and **Go to Symbol in Editor**
list `#`/`##`/`###` sections, folding covers heading sections,
`<!-- #region -->` markers, fenced blocks, lists, tables, block quotes, HTML
blocks and comments, and Sticky Scroll keeps the current nested section chain
visible while its prose scrolls. **Find File References**
(`markdown.findAllFileReferences`) shows every workspace link to the active
Markdown file in the reference peek widget. The service activates lazily on the
first Markdown document and keeps an immutable parse cache per document version;
edits resynchronize incrementally.

Copy/paste and drop of media files use the native Markdown paste/drop
providers; `markdown.editor.filePaste.videoSnippet` and `.audioSnippet` control
the inserted media markup and default to the upstream `<video>`/`<audio>`
templates. Preview rendering and scroll synchronization are unchanged. See
[design.md](design.md#markdown-language-features) and the
[service README](../markdown-language-server/README.md).

## Logs and diagnostics

The TUI writes one synchronous `main.log` in the terminal user data directory:

- macOS: `~/Library/Application Support/minecode/logs/main.log`
- Linux: `$XDG_CONFIG_HOME/minecode/logs/main.log`
- Windows: `%APPDATA%\minecode\logs\main.log`

`--logsPath <dir>` overrides the directory. Timestamps are UTC. Startup stage
timings (`workbench-init`, `themes`, `workspace-git`, `first-frame`,
`after-restored`) are logged for diagnosing slow starts. `std.log` output,
including libghostty-vt parser diagnostics, goes through the same ported
logger; nothing writes to stderr while the alternate screen is active.

Crash reports are the exception: the panic handler leaves the alternate screen,
restores raw mode and prints the Zig stack trace on the normal screen.
Extension-host stderr goes to `<user-data-dir>/logs/extension-host.log`. To
diagnose a runtime leak with allocation stack traces, run
`zig build run -Dallocator-stack-traces=true -- <folder> [<file>...]`.

See [design.md](design.md#logging) for the ported logging services and the
console/URI-keyed logger omissions.
