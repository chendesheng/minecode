# Installed Minecode E2E scripts

Add a `.e2e` file to [cases/](cases/) to add a test. Each line is one
operation against the actual installed application, its current terminal
screen, or a disposable workspace. The Zig driver observes terminal cells, CLI output,
files, logs and child processes. Checks that need access to Minecode objects
belong in the owning Zig tests or `zig build test-extension-host`.

```text
# edit-example.e2e
file("hello.txt").write("Hello\n")
app.launch("hello.txt")
expect screen() contains "Hello"
app.type(key("Home"), "New ", key("Ctrl+S"))
expect file("hello.txt").text == "New Hello\n"
app.press("Alt+Q")
expect app.stopped
app.launch("hello.txt")
expect screen() contains "New Hello"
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
`app.installExtension("fixtures/tree-view.vsix")` packages the checked-in extension
using [package-fixture.mjs](../../host/package-fixture.mjs), calls
`minecode --install-extension` and verifies the ID and version with
`--list-extensions --show-versions` in the same isolated profile. For live
installs use `app.packageFixture("tree-view")` before launch and the editor's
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
assert the complete argument with `expect file("logs/external-opens.log").text contains "<https://example.org/>"`.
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
A fenced raw string tag naming any built-in language (`` ```json ``, `` ```md ``,
`` ```zig ``, `` ```cs ``, `` ```ts ``, `` ```py ``, `` ```ruby ``, `` ```rust ``,
`` ```swift ``, `` ```toml ``, `` ```yaml ``, `` ```sh ``, etc., case-insensitively)
highlights the body with that language's grammar until the closing fence; other
tags keep the plain raw-string scope. The grammar is generated from the pinned
built-in extension language contributions and their aliases/file extensions:

```sh
python3 scripts/e2e/generate_e2e_grammar.py
python3 scripts/e2e/generate_e2e_grammar.py --check
```

See [docs/e2e-dsl-redesign-plan.md](../../docs/e2e-dsl-redesign-plan.md) for the full
formal BNF grammar and type specification. Key rules:

- Blank lines and `#` comments are ignored.
- Every script is a straight-line sequence of **actions** (`obj.method(...)` / `sh(...)`),
  **assertions** (`expect [options] <expr>` or `expect [options] { <expr>... }`), and
  **resource scopes** (`fswatch(dir, log) { ... }`). There are no variables, loops, or branches.
- Strings are double-quoted JSON strings (`"Hello\n"`) or Markdown-style fenced raw
  strings (`` ```lang\n...\n``` ``). Use 4+ backticks if the content itself contains `` ``` ``.
  The leading whitespace before the closing `` ``` `` is stripped from every non-blank
  line in the block (put the closing fence at column 0 for exact literal indentation).
- Newlines inside `(...)` and `[...]` are ignored so multi-line calls and settings maps
  wrap naturally.
- Durations use explicit units: `500ms`, `2s`, `45s`, `2.5s`.
- Fixture paths are relative to the disposable workspace; paths beginning with
  `logs/` resolve under the fixture profile's logs directory. Absolute paths and
  paths escaping the fixture are rejected for writes.

````text
file("example.py").write(```py
def hello():
    print("Hello")
```)
app.setSettings({"editor.tabSize": 4})
app.launch("example.py")
expect screen() contains "Python"
````

### Source Control locators

Use `.sidepanel.scm` for the visible Source Control sidebar. Append
`.changes`, `.staged`, `.merge`, `.untracked`, `.input` or `.graph`
to target the corresponding expanded section. Matching groups in multiple
repositories contribute to the same count. Check `.visible` explicitly when a
negative check requires the section to remain visible, or check the parent for
a vanished group. These locators resolve the built-in `data-testid` attributes
of the SCM DOM nodes; separate repositories produce separate sections.

```text
screen(.sidepanel.scm.changes, onRow="notes.txt").click("+")
expect {
    screen(.sidepanel.scm.staged).count("notes.txt") == 1
    screen(.sidepanel.scm.changes).visible
    screen(.sidepanel.scm.changes) not contains "notes.txt"
}
```

### Actions

| Call | Description |
|---|---|
| `file("path").write("content")` | Create or overwrite a fixture file (supports fenced raw strings). During a session this writes to disk from outside the editor. |
| `app.setSettings({ ... })` | Merge a JSON settings map into the test profile while closed. |
| `app.launch("files"..., cols=140, rows=40, session=false, noWorkspace=false, shell=false, gitPager=null)` | Launch the installed app. Use `session=true` on both launches to test session restoration. Use `noWorkspace=true` to omit the workspace directory argument. `shell=true` (POSIX only) runs Minecode as the foreground job of an interactive shell so `Ctrl+Z` / `fg` can test real suspend/resume job control. `gitPager="diff"` or `"show"` pipes Git output to `minecode --pager`. |
| `app.installExtension("spec", proposedApi=false, timeout=120s)` | Install a workspace VSIX or Open VSX `publisher.name[@version]` while closed. |
| `app.packageFixture("name")` | Create `fixtures/name.vsix` in the workspace from `host/test-fixtures/name` while closed. |
| `fswatch("fixture/path", "changes.log") { ... }` | Monitor an existing directory recursively using native filesystem events. Paths are relative to the fixture root (e.g. `profile/User/workspaceStorage` or `workspace`); the log lives in profile logs and is retained in artifacts. |
| `app.crash()` | Kill the fixture Minecode process without running shutdown handlers to test recovery. |
| `app.press("Key", ...)` | Send one or more named key chords in order (e.g. `app.press("Ctrl+A", "Delete")`). |
| `app.type("text", key("Key"), ...)` | Send literal UTF-8 strings and `key("...")` chords in order (e.g. `app.type(key("Home"), "New ", key("Ctrl+S"))`). |
| `screen(...).click("text", button="left", count=1, timeout=20s)` | Wait for the first matching location and click its terminal cell. Use `button="right"` for context menus and `count=2`/`3` for double/triple clicks. |
| `screen(...).hover("text", timeout=20s)` | Move the mouse to the first matching cell without pressing a button. |
| `screen(...).drag("text", timeout=20s)` | Select a substring on one row with a left-button drag from its first cell to the cell immediately after it. |
| `screen(...).scroll("text", "up"\|"down"\|"left"\|"right", count=1, timeout=20s)` | Wait for the first matching location and send mouse wheel scroll events at its terminal cell. |
| `app.resize(cols, rows)` | Resize the PTY and wait for a repaint. |
| `sh("script", timeout=30s)` | Run a POSIX shell script in the fixture workspace with the isolated fixture environment and Git identity. Runs while open or closed. |

````text
sh(```sh
    git init -q
    git init -q --bare .git/origin.git
    git remote add origin .git/origin.git
    ```)
sh("git commit -q -m external")
````

`file(...).write(...)` and `sh(...)` may also run while the app is open; they
change the workspace from outside the editor. Setup commands (`app.setSettings`,
`app.installExtension`, `app.packageFixture`) require a closed session.

Supported named keys (in `app.press(...)` and `key(...)`): `Enter`, `Escape` (`Esc`),
`Tab`, `Shift+Tab`, `Space`, `Backspace`, `Delete`, `Insert`, `Home`, `End`, `Up`,
`Down`, `Left`, `Right`, `PageUp`, `PageDown`, `F1`–`F12`, `Ctrl+A`–`Ctrl+Z`,
`Ctrl+Space`, `Alt+letter/digit`, and `Ctrl`/`Alt`/`Shift` modifiers on navigation
and function keys. Names are case-insensitive.

To open a file through Quick Access, type its name and wait for the picker
result before pressing Enter. Prefix the query with `>` to run an editor command.

```text
app.type(key("Ctrl+P"), ">Format Selection")
expect screen(.picker) contains "Format Selection"
app.press("Enter")
```

### Assertions

All assertions use `expect`:

- `expect <expr>` retries against completed terminal frames (or filesystem/process state)
  up to the default timeout (`20s`; `45s` for `app.extensionHost.ready`; `15s` for
  `app.stopped`/`suspended`/`running` and `app.children.stopped`).
- `expect(timeout=45s) <expr>` overrides the retry deadline (`timeout=0s` checks immediately).
- `expect(for=2s) <expr>` asserts that `<expr>` stays true continuously for the whole
  interval (for example `expect(for=2s) not process("tsserver.js").running`).
- `expect { <expr>... }` / `expect(timeout=45s) { <expr>... }` requires every expression in
  the block to hold on the **same completed frame**.

Supported operators: `==`, `!=`, `<`, `<=`, `>`, `>=`, `contains`, `not contains`,
`matches`, `not matches`, `not`, `and`, `or`.

| Assertion | Description |
|---|---|
| `expect screen(...) contains "text"` | Wait for a case-sensitive substring in the selected region/styled spans. |
| `expect screen(...) not contains "text"` | Wait for zero occurrences in the selected region. |
| `expect screen(...).count("text") == N` | Compare the exact number of matching occurrences. |
| `expect screen().col("child") > screen().col("parent")` | Compare 1-based terminal columns of first matches (replaces `--right-of`). |
| `expect screen(.editor, text="needle").cursor.style == "steady-underline"` | Check cursor presence and DECSCUSR style (`steady-bar`, `blinking-block`, etc.). Use `.shape == "block"` for any blink mode, `.visible` for any shape, or `expect not cursor.visible` for hidden cursor. |
| `expect file("path").exists` | Wait for a regular workspace file (`logs/...` resolves under profile logs). |
| `expect file("path").text == "content"` | Wait for exact UTF-8 file contents (CRLF normalized to LF). |
| `expect file("path").text contains "text"` | Wait for substring in the file (combine with `and` for multiple substrings). |
| `expect file("path").text matches "pattern"` | Wait for PCRE2 regex match on the file contents. |
| `expect clipboard.text == "text"` | Wait for the text last written to the terminal clipboard (OSC 52). Supports `==`, `!=`, `contains`, `matches`. |
| `expect app.stopped` / `suspended` / `running` | Wait for process exit or POSIX job-control state transition. |
| `expect app.extensionHost.ready` | Wait for installed extension-host readiness (`45s` default). |
| `expect process("tsserver.js").running` | Wait for a matching descendant process. Use `expect(for=2s) not process(...).running` while active or `expect not process(...).running` after `expect app.stopped`. |
| `expect app.children.stopped` | After `expect app.stopped`, wait for all observed descendants to exit. |
| `expect screen(:2).snapshot == file("path").text` | Compare canonical ANSI SGR rendered rows against a snapshot file. |
| `expect screen(.editor.content).highlights == file("path").text` | Compare rendered line text, foreground colors, and font styles against a highlight snapshot JSON file. |

`file("path")` resolves to the fixture workspace when the path stays inside it
(including `logs/`), and otherwise relative to the `.e2e` script's directory.
On timeout, the runner writes `observed.txt` / `observed.snapshot` in the
failure artifacts.

### Syntax highlighting snapshot

[syntax/heredoc-languages.e2e](syntax/heredoc-languages.e2e) embeds one compact
multi-line example for every built-in language; it is opened as a file and its
blocks are never executed. [syntax-highlighting.e2e](cases/syntax-highlighting.e2e)
opens that file and checks every rendered line, foreground color and font style
against [syntax/heredoc-languages.snapshot.json](syntax/heredoc-languages.snapshot.json):

```text
expect screen(.editor.content).highlights == file("../syntax/heredoc-languages.snapshot.json").text
```

The snapshot is recorded once from a real VS Code window using the pinned Dark+
theme and pinned TextMate grammars (plus the vendored Zig, TOML and YAML
fallbacks) with editor decorations disabled:

```sh
node scripts/e2e/record-vscode-highlighting.mjs [--code-bin /path/to/code]
```

Re-run the recorder after changing the showcase, the `.e2e` grammar, the pinned
grammars or the theme, and commit the updated snapshot.

### Screen locators

Pass an optional CSS-style selector literal and named filters to `screen(...)`.
Prefer test IDs for controls that can move. Use screen coordinates only when
the position itself is under test.
The same `screen(...)` locator works for both assertions and pointer actions
(`.click`, `.hover`, `.drag`, `.scroll`).

| Selector | Where it searches |
|---|---|
| `screen()` or `screen(.screen)` | The whole terminal screen (no test-id lookup). |
| `:2` | The second screen row. |
| `.quick-input` | The whole Quick Input popup, including its title and frame. |
| `.picker-input` | The query or placeholder, also in a titled picker. |
| `.picker-count`, `.picker-ok` | The selection count and confirmation button in a multi-select picker. |
| `.picker-message` | The prompt or validation message below the list. |
| `.picker` | The visible Quick Access result rows, excluding the query field (`data-testid="picker"`). |
| `.picker:2` | The second visible result row. Row numbers start at 1 within the region. |
| `.activitybar` | The vertical activity bar. |
| `.sidebar` | The sidebar part DOM node. |
| `.editor` | The mounted visible editor group DOM nodes, including tabs and breadcrumbs. |
| `.editor.tabs`, `.editor.breadcrumbs` | The tab strip and breadcrumb bar of each visible editor group. |
| `.editor.content` | The mounted code editor view content (lines, gutter and scrollbar), excluding tabs and headers. |
| `.markdown.preview` | The rendered Markdown preview content area, including its find overlay. |
| `.panel` | The panel part DOM node (absent while hidden). |
| `.status` | The status bar part DOM node across the bottom of the terminal. |
| `:last` or `.picker:last` | The last row of the screen or of the picker results. |

Locators after the dot are the built-in `data-testid` values set by the
application. Other locators include `.context-menu` and the Source Control
sections described above. The e2e
launcher sets `MINECODE_E2E_TESTIDS=1`, which enables `Node.setTestId` and a
test-only OSC 777 metadata record containing the visible cell rectangles of
every `data-testid` node; normal launches create no test-id attributes or
metadata. Touching/overlapping rectangles sharing a test id are merged.

Named filter parameters accepted by `screen(...)`:

- `onRow="text"` / `excludeRow="text"`: include or skip rows containing the substring.
- `col=N`, `row=N`, `left=N`, `top=N`, `right=N`, `bottom=N`: 1-based inclusive bounds within the region.
- `fg="#RRGGBB"` / `bg="#RRGGBB"`: select only contiguous cell spans matching that truecolor foreground/background.
- `text="target"`: narrow to matches of `"target"` (used with `.cursor` or mouse actions).

```text
screen(onRow="nested").click("▸")
expect screen() contains "leaf.txt"
expect screen().col("leaf.txt") > screen().col("nested")
expect screen(:4).count("hello") == 2
expect screen(.editor, onRow="alpha:", bg="#345678") contains "needle"
```

See the existing [cases](cases/) for editor, Explorer, Git, terminal
completion, language-service, task and modal-editor examples.
