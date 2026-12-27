# Installed Minecode E2E scripts

Add a `.e2e` file to [cases/](cases/) to add a test. Each line is one
operation against the actual installed application, its current terminal
screen, or a disposable workspace. The Zig driver observes terminal cells, CLI output,
files, logs and child processes. Checks that need access to Minecode objects
belong in the owning Zig tests or `zig build test-extension-host`.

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

From the repository root, use Zig 0.17 and Bun 1.5+. For the full suite, run
`bun install --cwd host --frozen-lockfile --ignore-scripts` to prepare the
extension host and fixture packager.
The native SCM suite only needs the Zig build and a system Git executable.
Use a fresh prefix. The driver rejects packages containing the host entry
point and removes directories containing Node or Bun from the application PATH.
The runner uses the repository's PTY, ConPTY, Ghostty VT and PCRE2 implementations.

```sh
zig build test-e2e-runner

# Exercise Git without a JavaScript host.
zig build exe builtin-extensions --prefix /tmp/minecode-native
zig build test-e2e -- --package-dir /tmp/minecode-native --native-only --test 'scm*'

zig build test-e2e -- --list
zig build test-e2e -- --check --suite all

# Stage a fresh slim package, or use the installer in a separate prefix.
zig build test-e2e-local --prefix /tmp/minecode-slim
zig build host
scripts/install.sh --local --output-dir /tmp/minecode-e2e
zig build test-e2e -- --install-dir /tmp/minecode-e2e
zig build test-e2e -Dtest-workers=4 -- --install-dir /tmp/minecode-e2e
zig build test-e2e -- --install-dir /tmp/minecode-e2e --test editor --test 'terminal*'
zig build test-e2e -- --install-dir /tmp/minecode-e2e ./my-test.e2e
zig build test-e2e -- --install-dir /tmp/minecode-e2e --retries 1
zig build test-e2e -- --install-dir /tmp/minecode-e2e --case-timeout-ms 60000

# Test pinned language servers and SDK separately from the slim install.
zig build test-e2e-local -Dgallery-extensions=false --prefix /tmp/minecode-pinned -- --suite pinned

# Network-dependent qualification against Open VSX.
zig build test-gallery-typescript --prefix /tmp/minecode-slim
zig build test-e2e -- --package-dir /tmp/minecode-slim --suite gallery --test prettier
```

`--suite offline` is the default. It combines `cases` and `extensions`.
Use either name to run just that directory. The `pinned`, `gallery`,
`languages` and `smoke` suites are separate. Use `--suite all --check`
for syntax validation. A single installation cannot satisfy every suite's
runtime prerequisites.

**Parallel execution** uses the [unit-test worker pool](../parallel-tests.zig).
Each worker runs one entire script at a time, including its relaunches.
Available workers take the next script from the queue. The coordinator
prints results in selection order and groups diagnostics by script.
The default limit is the number of logical CPUs minus one, with at least
one worker and at most one per selected script. Use `-Dtest-workers=1`
to run serially. The same option applies to `test-e2e-local` and the
installed gallery workflows. Set `-Dtest-case-timeout-ms` to impose a
whole-script deadline in addition to individual step timeouts. The runner
receives that value as a graceful budget and the worker pool is killed five
seconds later if it does not return, leaving time to preserve diagnostics.
`--case-timeout-ms N` sets the same runner budget directly.

Every script has a whole-case wall-clock budget. The default is 120 seconds
for `offline`, `cases`, `extensions` and `pinned`, 90 seconds for `smoke` and
`languages`, and 600 seconds for `gallery` and `all`. All waits and fixture
commands are capped by the remaining budget, so an exhausted script reports
`CaseTimeout` at its active line and preserves artifacts before cleanup.
Failure cleanup gives the application a short fixed grace instead of waiting
for the successful-shutdown deadline.

`--retries N` reruns each failed script up to N times, in a fresh workspace
and profile, after all first attempts finish. It defaults to 0 locally; CI
passes `--retries 1`. A retry passes the suite and reports `FLAKY <case>`
with the first attempt's failure, while a script that still fails reports
both attempts. Each attempt is stored under
`<artifacts-dir>/<case>/attempt-<n>/`; the final diagnostic is also written
to `<artifacts-dir>/<case>/failure.txt` when the case exhausts its retries.

**Extension workflows** use the installed CLI. For example,
`install-extension fixtures/tree-view.vsix` packages the checked-in extension
using [package-fixture.mjs](../../host/package-fixture.mjs), calls
`minecode --install-extension` and verifies the ID and version with
`--list-extensions --show-versions` in the same isolated profile. For live
installs use `package-fixture tree-view` before launch and the editor's
Install from VSIX action. The command-client fixture runs public VS Code
commands from the palette and writes the result to the workspace. Keep RPC
ordering, registry contents, disposal and other internal assertions in
`test-extension-host` or `test-gallery-integration`.

**Optional smoke tests** use the same driver. Pass the installed or staged
prefix to each invocation.

```sh
zig build test-e2e -- --install-dir /tmp/minecode-e2e --suite languages
zig build test-e2e -- --install-dir /tmp/minecode-e2e --suite smoke
zig build test-e2e -- --install-dir /tmp/minecode-e2e --suite smoke --dependencies /path/to/task-project --test grunt
zig build test-e2e -- --install-dir /tmp/minecode-e2e --test terminal-suggest
```

`languages` generates a separate workflow per [sample](smoke/languages.json)
and installed theme. Theme discovery requires a prefix. `smoke` runs the
local Copilot protocol fixture, external CLI fixtures and a loopback website
for Simple Browser (requires Lynx). Supplying `--dependencies` adds the
Grunt, Gulp and Jake workflows using that directory's existing `node_modules`.
The npm workflow lives in [cases/tasks.e2e](cases/tasks.e2e).

### Windows

```powershell
$package = Join-Path $env:TEMP 'minecode-slim'
zig build test-e2e-local --prefix $package
zig build test-e2e -- --package-dir $package --test installation
```

Use a normal-integrity checkout and a staging directory outside the checkout.
ConPTY requires Windows 10 1809 or newer. Git Bash supplies the POSIX shell
for setup scripts.

The runner validates all selected scripts before launching Minecode. Each
script gets a fresh workspace, HOME, profile and extensions directory.
The fixture records desktop URL opens in `external-opens.log`. A case can
assert the complete argument with `expect file("logs/external-opens.log") contains "<https://example.org/>"`.
The sidebar-install case downloads the compatible TypeScript extension through
the Extensions view and checks server startup and cross-file type hover after
opening a TypeScript file from Explorer, without reloading the window.
Multiple launches in the same script reuse those directories. A test closes
the application automatically at completion, even on failure. Failure
reports include the script filename and line, the last screen, terminal
transcript, sent input, and application logs; use `--artifacts-dir DIR` to
choose the destination.

CI stages the native Debug executable with separate slim and pinned runtimes
on all three platforms. Downloaded packages and external toolchains are
opt-in via `zig build test-gallery-extensions`.

## Platform selection

A leading comment such as `# platforms: linux, macos` limits a case to the
listed platforms; without it every platform runs the case. `zig build test-e2e -- --list`
shows the cases for the current platform.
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
A `file` heredoc tag naming any built-in language (`JSON`, `MD`, `ZIG`, `CS`,
`TS`, `PY`, `RUBY`, `RUST`, `SWIFT`, `TOML`, `YAML`, `SH`, etc.,
case-insensitively) highlights the body with that language's grammar until the
delimiter line; other tags keep the plain heredoc scope. The grammar is
generated from the pinned built-in extension language contributions and their
aliases/file extensions:

```sh
python3 scripts/e2e/generate_e2e_grammar.py
python3 scripts/e2e/generate_e2e_grammar.py --check
```

- Blank lines and lines starting with `#` are ignored.
- A subject call identifies what an assertion observes. Put its argument inside parentheses and its comparison after the closing parenthesis. Other arguments are whitespace-separated. Use double-quoted JSON strings for
  spaces, escapes (such as `\n`, `\t`, `\"`, and `\\`), or values starting
  with `--`. Strings are literal, not shell expressions.
- Fixture paths are relative to the disposable workspace; paths beginning with
  `logs/` resolve under the fixture profile's logs directory. Absolute paths and
  paths escaping the fixture are rejected.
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

### Source Control locators

Use `.sidepanel.scm` for the visible Source Control sidebar. Append
`.changes`, `.staged`, `.merge`, `.untracked`, `.input` or `.graph`
to target the corresponding expanded section. Matching groups in multiple
repositories contribute to the same count. A negative check needs a visible
section. Check for a vanished group using its parent. These locators resolve
the built-in `data-testid` attributes of the SCM DOM nodes; separate
repositories produce separate sections.

```text
click .sidepanel.scm.changes, on-row="notes.txt", text="+"
expect-all
    expect screen(.sidepanel.scm.staged) "notes.txt" --count 1
    expect-not screen(.sidepanel.scm.changes) "notes.txt"
end
```

### Actions

| Command | Description |
|---|---|
| `file path "content"` | Create or overwrite a fixture file. During a session this writes to disk from outside the editor. |
| `settings {JSON object}` | Merge settings into the test profile while closed. |
| `launch [files...] [--cols N] [--rows N] [--session] [--no-workspace] [--shell]` | Launch the installed app; defaults to 140 columns and 40 rows. Use `--session` on both launches to test session restoration. Use `--no-workspace` to omit the workspace directory argument and pass only the listed relative paths from the fixture's working directory. `--shell` (POSIX only) starts an interactive fixture shell first and runs Minecode as its foreground job, so a case can send Ctrl+Z and type `fg` to test real suspend/resume job control. |
| `launch --git-pager diff` or `launch --git-pager show` | Run Git in the fixture terminal with the installed Minecode as `GIT_PAGER` for this launch. Git reads the workspace repository and pipes output to `minecode --pager` with the isolated test profile. Accepts `--cols` and `--rows`. See [git-pager.e2e](cases/git-pager.e2e). |
| `install-extension spec [--proposed-api] [--timeout seconds]` | Install a workspace VSIX or Open VSX `publisher.name[@version]` while closed. Default timeout is 120 seconds. The optional flag enables proposed APIs only for that extension on subsequent launches. |
| `package-fixture name` | Create `fixtures/name.vsix` in the workspace from `host/test-fixtures/name` while closed. |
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
| `sh "script"` | Run a POSIX shell script in the fixture workspace with the isolated fixture environment and Git identity (30s timeout). Use the heredoc form for multi-line setup. `sh` also runs while the app is open, so a script can create a remote, install an executable hook, or commit from outside the editor. |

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
with `--timeout seconds`. File assertions are immediate if
there is no active application session. Extension installation defaults to
120 seconds (`--timeout` overrides it); fixture packaging defaults to 60
seconds, and interactive shell startup defaults to 10 seconds. Successful
implicit shutdown at the end of a script waits up to 10 seconds.

| Command | Description |
|---|---|
| `expect screen(locator) "text" [screen options]` | Wait for a case-sensitive substring on screen. |
| `expect-not screen(locator) "text"` | Wait for zero occurrences in the selected region. |
| `expect screen(.editor, text="needle") has-cursor .steady-underline` | Wait for the visible terminal cursor. With `text=`, it must be on the first cell of a match. Omit the style to accept any shape. |
| `expect file("path") exists` | Wait for a regular workspace file. Paths beginning with `logs/` resolve under profile logs. |
| `expect file("path") equals "content"` | Wait for exact UTF-8 file contents. |
| `expect file("path") contains "text" ["more"...]` | Wait for all substrings in the file. |
| `expect file("path") matches "pattern" ["more"...]` | Wait for all regular expressions to match the file (PCRE2 syntax, JSON-escaped strings). |
| `expect clipboard() equals "text"` | Wait for the text the application last wrote to the terminal clipboard (OSC 52). |
| `expect clipboard() contains "text" ["more"...]` | Wait for all substrings in the clipboard text. |
| `expect clipboard() matches "pattern" ["more"...]` | Wait for all regular expressions to match the clipboard text. |
| `expect extension-host() ready` | Wait for installed extension-host readiness. |
| `expect screen() "child" --right-of "parent"` | Wait for the first child occurrence to be indented farther right than the first parent occurrence. |
| `highlights(locator) equals file("path")` | Compare rendered line text, foreground colors and font styles against a snapshot JSON file resolved relative to the test script. |
| `expect screen(:2) contains "text"` | Compare the visible text of a screen row or region with a literal string or `file(...)`. |
| `snapshot(:2) equals file("path")` | Compare rendered text, truecolor foreground/background and text styles of the selected screen rows against an ANSI snapshot file. |

Comparison operands are symmetric: either side of `equals`, `contains` or
`matches` can be a quoted string, `file("path")`, `clipboard()`,
`screen(locator)`, `snapshot(locator)` or `highlights(locator)`, and both sides use
the same parser and evaluator. A `screen(locator)` operand is the visible text
of the selected rows (trailing spaces trimmed, rows joined with `\n`), while
the `expect screen(locator) "text" [options]` shorthand remains available for
substring, style and cursor assertions. For example, both of these are
accepted:

```e2e
highlights(.editor.content) equals file("../syntax/heredoc-languages.snapshot.json")
expect file("../syntax/heredoc-languages.snapshot.json") equals highlights(.editor.content)
expect screen(.status) contains "Minecode"
expect file("../expected.txt") contains screen(.status)
```

`snapshot(locator)` encodes the selected rows as canonical ANSI SGR codes plus
text: truecolor foreground/background, bold, italic, underline and
strikethrough, with trailing spaces trimmed and rows separated by `\n`. This
captures the full rendered row, including layout and styling:

```e2e
expect snapshot(:2) equals file("../snapshots/resize-row.ansi")
```

On timeout the runner writes the observed snapshot to `observed.snapshot` in
the failure artifacts. File contents are compared with CRLF normalized to LF.

`file("path")` resolves to the fixture workspace when the path stays inside it
(including `logs/`), and otherwise relative to the `.e2e` script's directory.
The same resolution applies to `file(...)` on either side of the operator.

For example, `expect screen(.editor, text="needle") has-cursor .steady-bar` checks
the insertion point and its shape in the same frame. Use
`expect screen(ltrb=[40,4,40,4]) has-cursor` for an exact 1-based screen column and row.
Use `.block`, `.underline`, or `.bar` for a shape, or include the blink mode
as in `.blinking-block` or `.steady-bar`. The unspecified terminal style is `.default`.
Use `expect-not screen() has-cursor` to wait for the primary cursor to be hidden.

### Syntax highlighting snapshot

[syntax/heredoc-languages.e2e](syntax/heredoc-languages.e2e) embeds one compact
multi-line example for every built-in language; it is opened as a file and its
`file` blocks are never executed. [syntax-highlighting.e2e](cases/syntax-highlighting.e2e)
opens that file and checks every rendered line, foreground color and font style
against [syntax/heredoc-languages.snapshot.json](syntax/heredoc-languages.snapshot.json):

```e2e
highlights(.editor.content) equals file("../syntax/heredoc-languages.snapshot.json")
```

Snapshot paths use the same `file(...)` operand resolution, so
`../syntax/heredoc-languages.snapshot.json` resolves relative to the script's
directory.

The snapshot is recorded once from a real VS Code window using the pinned Dark+
theme and pinned TextMate grammars (plus the vendored Zig, TOML and YAML
fallbacks) with editor decorations disabled:

```sh
node scripts/e2e/record-vscode-highlighting.mjs [--code-bin /path/to/code]
```

Re-run the recorder after changing the showcase, the `.e2e` grammar, the pinned
grammars or the theme, and commit the updated snapshot.

### Screen locators

`expect` and `expect-not` name their subject explicitly. Use `screen()` for
the whole screen, `screen(:2)` for a row, or `screen(.status)` for the status bar.
A click takes the optional locator followed by `, text="target"`, as in `click :2, text="app.ts"` or `click .status, text="TypeScript"`.
Use `click text="target"` to search the whole screen. Quote literal targets such as `".picker"` or `":2"`.

| Locator | Where it searches |
|---|---|
| `.screen` | The whole terminal screen (no test-id lookup). |
| `:2` | The second screen row. |
| `.picker` | The visible Quick Access result rows, excluding the query field (the rows' shared `data-testid="picker"`). |
| `.picker:2` | The second visible result row. Row numbers start at 1 within the region. |
| `.sidebar` | The sidebar part DOM node. |
| `.editor` | The mounted visible editor group DOM nodes, including tabs and breadcrumbs. |
| `.editor.content` | The mounted code editor view content (lines, gutter and scrollbar), excluding tabs and headers. |
| `.markdown.preview` | The rendered Markdown preview content area, including its find overlay. |
| `.panel` | The panel part DOM node (absent while hidden). |
| `.status` | The status bar part DOM node across the bottom of the terminal. |
| `:last` or `.picker:last` | The last row of the screen or of the picker results. |

Locators after the dot are the built-in `data-testid` values set by the
application (`status`, `sidebar`, `panel`, `editor`, `editor.content`,
`markdown.preview`, `picker`, and the `sidepanel.scm*` ids; the mounted context
menu frame is `context-menu`). The
e2e launcher sets `MINECODE_E2E_TESTIDS=1`, which
enables `Node.setTestId` and a test-only OSC 777 metadata record containing the
visible cell rectangles of every `data-testid` node; normal launches create no
test-id attributes or metadata. Rectangles are clipped to the viewport and
clipping ancestors. Nodes sharing a test id contribute separate sections,
except that touching/overlapping rectangles (for example, adjacent picker
rows) are merged. All sections are searched and counted; a hidden or
maximized panel has no visible rectangle and yields no `.panel` rows.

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
