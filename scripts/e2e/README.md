# Installed Minecode E2E scripts

Add a `.e2e` file to [cases/](cases/) to add a test. Each line is one
operation against the actual installed application, its current terminal
screen, or a disposable workspace. There is no application-specific Python
code needed for ordinary tests.

```text
# edit-example.e2e
file hello.txt "Hello\n"
launch hello.txt
expect screen() "Hello"
type Home "New " Ctrl+S
expect file("hello.txt") equals "New Hello\n"
type Alt+Q
expect app() stopped
launch hello.txt
expect screen() "New Hello"
```

## Run

Prepare the slim local install once (the normal installation is untouched):

```sh
python3 -m venv /tmp/minecode-e2e-venv
. /tmp/minecode-e2e-venv/bin/activate
python -m pip install -r scripts/e2e/requirements.txt
zig build host
scripts/install.sh --local --output-dir /tmp/minecode-e2e
```

```sh
# List or validate scripts without launching the app.
python scripts/e2e/run.py --list
python scripts/e2e/run.py --check

# Discover and run the built-in cases; filter by name or glob if desired.
python scripts/e2e/run.py --install-dir /tmp/minecode-e2e
python scripts/e2e/run.py --install-dir /tmp/minecode-e2e --test editor --test 'terminal*'

# Open VSX qualification: TypeScript language workflows and live sidebar install.
python scripts/e2e/run.py --install-dir /tmp/minecode-e2e scripts/e2e/gallery/typescript-server.e2e
python scripts/e2e/run.py --install-dir /tmp/minecode-e2e scripts/e2e/gallery/typescript-sidebar-install.e2e
# Or build the staged slim package and run both cases in one step.
zig build test-gallery-typescript --prefix /tmp/minecode-slim

# The offline diagnostics regression uses the pinned full fixture.
zig build install host -Dgallery-extensions=false --prefix /tmp/minecode-pinned
python scripts/e2e/run.py --package-dir /tmp/minecode-pinned scripts/e2e/pinned/typescript.e2e

# Run a script from any path.
python scripts/e2e/run.py --install-dir /tmp/minecode-e2e ./my-test.e2e
```

### Windows

Stage the runtime outside the checkout and run with a normal-integrity Python.
The driver creates the ConPTY directly, so no extra package is required:

```powershell
python -m venv "$env:TEMP\minecode-e2e-venv"
& "$env:TEMP\minecode-e2e-venv\Scripts\python.exe" -m pip install -r scripts\e2e\requirements.txt
zig build exe -Dcpu=baseline -Dstrip=true
$package = "$env:TEMP\minecode-e2e-package"
zig build builtin-extensions host -Dcpu=baseline -Dstrip=true --prefix $package -Dgallery-extensions=true
New-Item -ItemType Directory -Force "$package\bin" | Out-Null
Copy-Item zig-out\bin\minecode.exe "$package\bin" -Force
& "$env:TEMP\minecode-e2e-venv\Scripts\python.exe" scripts\e2e\run.py --package-dir $package
```

Keep the staged package and the Python environment outside a checkout that a
sandbox marks Low integrity: Windows lowers a process to the integrity of its
image. CI stages into `$RUNNER_TEMP` for the same reason. ConPTY requires
Windows 10 1809 or newer.

The runner validates all selected scripts before starting anything. The
`zig build test-gallery-extensions` target (POSIX) includes both TypeScript gallery
cases and requires the Python dependencies above. Each script gets a fresh
workspace, HOME, profile, and extensions directory.
The fixture records desktop URL opens in `external-opens.log`. A case can
assert the complete argument with `expect log("external-opens.log") contains "<https://example.org/>"`.
The sidebar-install case downloads the compatible TypeScript extension through
the Extensions view and checks server startup and cross-file type hover after
opening a TypeScript file from Explorer, without reloading the window.
Multiple launches in the same script reuse those directories. A test closes
the application automatically at completion, even on failure. Failure
reports include the script filename and line, the last screen, terminal
transcript, sent input, and application logs; use `--artifacts-dir DIR` to
choose the destination.

On Linux and macOS, CI copies the Debug executable from the native build into
two package directories outside the checkout; Windows stages the Debug
executable and slim runtime into `$RUNNER_TEMP`. The default cases use the
slim runtime. The offline TypeScript case uses the same executable with the
pinned language server and SDK. CI runs the driver unit tests and the portable
workflow cases on Windows as well.

## Platform selection

A leading comment such as `# platforms: linux, macos` limits a case to the
listed platforms; without it every platform runs the case. `run.py --list`
shows the cases for the current platform. Windows runs the 22 portable cases.
The platform-specific cases cover integrated-terminal POSIX shell commands
(`terminal`, `terminal-suggest`, `extension-host-restart`), editor
undo and close control chords (`basic-editing`, `editor`, `dirty-buffer-close`),
POSIX job control through the invoking shell (`suspend`), the task picker on
Linux (`tasks`), external URL opener capture (`markdown`), workspace-settings
EOL formatting (`editor-guide-settings`), the SCM hunk workflow
(`scm-workflow`), and the quarantined Windows external-change/save race
(`external-file-changes`).

## Syntax

Open the repository folder in Minecode to highlight `.e2e` files with the
[workspace grammar](../../.minecode/extensions/minecode-e2e/syntaxes/minecode-e2e.tmLanguage.json).

- Blank lines and lines starting with `#` are ignored.
- A subject call identifies what an assertion observes. Put its argument inside parentheses and its comparison after the closing parenthesis. Other arguments are whitespace-separated. Use double-quoted JSON strings for
  spaces, escapes (such as `\n`, `\t`, `\"`, and `\\`), or values starting
  with `--`. Strings are literal, not shell expressions.
- Fixture paths are relative to the disposable workspace (or profile logs
  for `log("path")`). Absolute paths and paths escaping the fixture are rejected.
- `file` also accepts a heredoc. Content is copied literally, including
  newlines and comments, up to a line containing only the delimiter:

```text
file example.py <<PY
def hello():
    print("Hello")
PY
settings {"editor.tabSize": 4}
launch example.py
expect screen() "Python"
```

### Actions

| Command | Description |
|---|---|
| `file path "content"` | Create or overwrite a fixture file. During a session this writes to disk from outside the editor. |
| `settings {JSON object}` | Merge settings into the test profile while closed. |
| `launch [files...] [--cols N] [--rows N] [--session] [--no-workspace] [--shell]` | Launch the installed app; defaults to 140 columns and 40 rows. Use `--session` on both launches to test session restoration. Use `--no-workspace` to omit the workspace directory argument and pass only the listed relative paths from the fixture's working directory. `--shell` (POSIX only) starts an interactive fixture shell first and runs Minecode as its foreground job, so a case can send Ctrl+Z and type `fg` to test real suspend/resume job control. |
| `install-extension publisher.name[@version] [--timeout seconds]` | Install from Open VSX with the installed CLI while the editor is closed. Verify the fixture’s user inventory. Default timeout is 120 seconds. |
| `fswatch "fixture/path" "changes.log"` / `end` | Monitor an existing directory recursively using native filesystem events. Paths are relative to the fixture root (e.g. `profile/User/workspaceStorage` or `workspace`); the log lives in profile logs and is also retained in artifacts. Records file creation and deletion, including removal/creation of names during rename. Wait for expected events before ending the region. An inner `expect-all` has its own `end`. |
| `crash` | Kill the fixture Minecode process without running shutdown handlers to test recovery. |
| `expect app() stopped [--timeout seconds]` | Wait for a successful process exit before fixture setup, child-process checks, or another launch. Defaults to 15 seconds. |
| `expect app() suspended [--timeout seconds]` | Wait until the operating system reports the Minecode job as suspended (for example after Ctrl+Z). Defaults to 10 seconds. |
| `expect app() running [--timeout seconds]` | Wait until a suspended Minecode job resumes (for example after `fg`). Defaults to 10 seconds. |
| `type inputs...` | Send quoted UTF-8 text and unquoted named keys in order. For example, `type "Enter" Enter` types the word and then presses the Enter key. |
| `click [locator,] text="text" [--right] [--count N] [--timeout N]` | Wait for the first matching location and click its terminal cell. Use `--right` to open a context menu. `--count N` sends N press/release pairs at that cell as one multi-click gesture (2 = word, 3 = paragraph). |
| `hover [locator,] text="text" [--timeout N]` | Move the mouse to the first matching cell without pressing a button. |
| `drag [locator,] text="text" [--timeout N]` | Select a substring on one row with a left-button drag from its first cell to the cell immediately after it. |
| `scroll [locator,] text="text" <up\|down\|left\|right> [N] [--timeout N]` | Wait for the first matching location and send mouse wheel scroll events at its terminal cell. |
| `resize columns rows` | Resize the PTY and wait for a repaint. |
| `remember-row name row` | Save the current text of a screen row for a later comparison. |
| `sh "script"` | Run a POSIX shell script in the fixture workspace with the isolated fixture environment and Git identity. Use the heredoc form for multi-line setup. `sh` also runs while the app is open, so a script can create a remote, install an executable hook, or commit from outside the editor. |

```text
sh <<SETUP
    git init -q
    git init -q --bare .git/origin.git
    git remote add origin .git/origin.git
SETUP
sh "git commit -q -m external"
```

Indent a `sh` heredoc body like other block children: its common indentation
is removed before the script runs, and the terminator closes the block.
A nested heredoc inside the script (for example writing a hook with
`cat <<'HOOK'`) must keep its body and delimiter at column 0, as shell
requires, so that block is left as written; leading spaces before commands
are harmless. `file` heredoc content stays literal.

`file` and `sh` may also run while the app is open; they change the workspace
from outside the editor, like edits made in another terminal. The other setup
commands require a closed session.

Supported named keys: Enter, Escape (Esc), Tab, Shift+Tab, Space, Backspace,
Delete, Insert, Home, End, Up, Down, Left, Right, PageUp, PageDown, F1–F12,
Ctrl+A–Ctrl+Z, Ctrl+Space, Alt+letter/digit, and Ctrl/Alt/Shift modifiers on
navigation and function keys. Names are case-insensitive.

To open a file through Quick Access, type its name and wait for the picker
result before pressing Enter. Prefix the query with `>` to run an editor command.

```text
type Ctrl+P ">Format Selection"
expect screen(.picker) "Format Selection"
type Enter
```

### Assertions

`expect-not` accepts the same subject and comparison as `expect` and succeeds
when that comparison is false. For example, `expect-not file("app.ts") equals
"draft"` succeeds if the file is missing or has different contents.

Process assertions match a child process name, an exact argument, or a path
suffix in an argument. They follow only descendants of this editor instance,
including servers in their own process group.

- `expect process("tsserver.js") running [--timeout seconds]` waits for a running match.
- `expect-not process("tsserver.js") running [--timeout seconds]` observes absence for the
  whole interval while the editor runs (default one second). After `expect app() stopped`, it
  waits for previously observed matching processes to exit (default 15 seconds).
- `expect children() stopped [--timeout seconds]` follows `expect app() stopped` and checks that every
  observed descendant has stopped. Put these process assertions on separate lines outside `expect-all`.


Assertions wait against the current completed terminal frame (or the
associated filesystem/log state) rather than old terminal output. The
default timeout is 20 seconds; `expect extension-host() ready` defaults to 45 seconds. Override
with `--timeout seconds`. File, log and Git assertions are immediate if
there is no active application session.

| Command | Description |
|---|---|
| `expect screen(locator) "text" [screen options]` | Wait for a case-sensitive substring on screen. |
| `expect-not screen(locator) "text"` | Wait for zero occurrences in the selected region. |
| `expect screen(.editor, text="needle") has-cursor .steady-underline` | Wait for the visible terminal cursor. With `text=`, it must be on the first cell of a match. Omit the style to accept any shape. |
| `expect file("path") equals "content"` | Wait for exact UTF-8 file contents. |
| `expect extension-host() ready` | Wait for installed Node extension-host readiness. |
| `expect log("path") contains "text" ["more"...]` | Wait for all substrings in a profile log. |
| `expect log("path") matches "pattern" ["more"...]` | Wait for all regular expressions to match a profile log (Python regex syntax, JSON-escaped strings). |
| `expect screen() "child" --right-of "parent"` | Wait for the first child occurrence to be indented farther right than the first parent occurrence. |
| `expect row(:2) equals name` | Compare a single row locator with a snapshot saved by `remember-row`. |
| `expect git() staged [paths...]` | Verify the exact list of staged paths (empty list means none). |
| `expect git() status "porcelain output"` | Verify exact Git porcelain status, including newlines. |

For example, `expect screen(.editor, text="needle") has-cursor .steady-bar` checks
the insertion point and its shape in the same frame. Use
`expect screen(ltrb=[40,4,40,4]) has-cursor` for an exact 1-based screen column and row.
Use `.block`, `.underline`, or `.bar` for a shape, or include the blink mode
as in `.blinking-block` or `.steady-bar`. The unspecified terminal style is `.default`.
Use `expect-not screen() has-cursor` to wait for the primary cursor to be hidden.

### Screen locators

`expect` and `expect-not` name their subject explicitly. Use `screen()` for
the whole screen, `screen(:2)` for a row, or `screen(.status)` for the status bar.
A click takes the optional locator followed by `, text="target"`, as in `click :2, text="app.ts"` or `click .status, text="TypeScript"`.
Use `click text="target"` to search the whole screen. Quote literal targets such as `".picker"` or `":2"`.

| Locator | Where it searches |
|---|---|
| `.screen` | The whole terminal screen. |
| `:2` | The second screen row. |
| `.picker` | The visible Quick Access result rows, excluding the query field. |
| `.picker:2` | The second visible result row. Row numbers start at 1 within the region. |
| `.sidebar` | Inside the primary sidebar frame, excluding the activity bar. |
| `.editor` | Inside the editor group frame, including its tabs and breadcrumbs. |
| `.status` | The workbench status bar area across the bottom of the terminal. |
| `:last` or `.picker:last` | The last row of the screen or of the picker results. |

The pane locators read the rounded borders drawn by the default installed-test
layout. They follow the visible sash after resizing and support one editor group
with the sidebar beside the activity bar. An unrecognized layout yields no rows.

A click waits for a match, then clicks its first terminal cell. For example,
`click .picker, text="View: Close Editor Group"` selects that result even when it
appears below another command. `--count 2` and `--count 3` issue a double or
triple click in one gesture, which select a word or paragraph in selectable
text.

Row and column filters can follow a region and precede `, text=...`, as in
`click .picker, on-row="app.ts", text="Open"`, or stand alone. Use the same
locator inside `screen(...)` for assertions.

- `on-row="text"` selects rows containing the substring. `exclude-row="text"` skips them.
- `ltrb=[l,t,r,b]` restricts the search to a 1-based inclusive rectangle (left, top, right, bottom); leave any slot empty for an unbounded edge (for example, `ltrb=[71,4,,]` or `ltrb=[,4,68,]`).

Comparison and wait options follow the target text:

- `--count N` compares the number of occurrences to N. With `expect-not`, any other count matches.
- `--bg "#RRGGBB"` counts only occurrences whose entire visible span has that
  background in the completed frame. Set an opaque fixture theme color to assert
  a specific highlight, e.g. `expect screen(.editor, on-row="alpha:") "needle" --bg "#345678"`.
- `--fg "#RRGGBB"` matches the visible foreground using the same rules; it
  can be combined with `--bg`.
- `--timeout N`: override the wait deadline.

For example:

```text
click on-row="nested", text="▸"
expect screen() "leaf.txt"
expect screen() "leaf.txt" --right-of "nested"
expect screen(:4) "hello" --count 2
```

Use `expect-all [--timeout N]` and `end` to require multiple assertions to
hold in the same completed frame or poll:

```text
expect-all --timeout 45
    expect-not screen() "is not assignable"
    expect screen(.status) "✖ 0"
end
```

The block accepts only assertions, not nested blocks, individual timeouts
or actions. All commands and options are checked before launching Minecode.

See the existing [cases](cases/) for editor, Explorer, Git, terminal
completion, language-service, task and modal-editor examples.
