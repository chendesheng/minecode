# Installed Minecode E2E scripts

Add a `.e2e` file to [cases/](cases/) to add a test. Each line is one
operation against the actual installed application, its current terminal
screen, or a disposable workspace. There is no application-specific Python
code needed for ordinary tests.

```text
# edit-example.e2e
file hello.txt "Hello\n"
launch hello.txt
expect "Hello"
press Home
type "New "
press Ctrl+S
expect-file hello.txt "New Hello\n"
quit
launch hello.txt
expect "New Hello"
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

# Open VSX qualification: one installed TypeScript workflow, including shutdown.
python scripts/e2e/run.py --install-dir /tmp/minecode-e2e scripts/e2e/gallery/typescript-server.e2e
# Or build the staged package and run the same case in one step.
zig build test-gallery-typescript --prefix /tmp/minecode-slim

# The offline diagnostics regression uses the pinned full fixture.
zig build install host -Dgallery-extensions=false --prefix /tmp/minecode-pinned
python scripts/e2e/run.py --package-dir /tmp/minecode-pinned scripts/e2e/pinned/typescript.e2e

# Run a script from any path.
python scripts/e2e/run.py --install-dir /tmp/minecode-e2e ./my-test.e2e
```

The runner validates all selected scripts before starting anything. The POSIX `zig build test-gallery-extensions` target includes the TypeScript gallery case and requires the Python dependencies above. Each
script gets a fresh workspace, HOME, profile, and extensions directory.
Multiple launches in the same script reuse those directories. A test closes
the application automatically at completion, even on failure. Failure
reports include the script filename and line, the last screen, terminal
transcript, sent input, and application logs; use `--artifacts-dir DIR` to
choose the destination.

The POSIX PTY suite runs on Linux and macOS. The existing Zig extension-host
E2E and native test suites are separate and unchanged.

## Syntax

- Blank lines and lines starting with `#` are ignored.
- Arguments are whitespace-separated. Use double-quoted JSON strings for
  spaces, escapes (such as `\n`, `\t`, `\"`, and `\\`), or values starting
  with `--`. Strings are literal, not shell expressions.
- Fixture paths are relative to the disposable workspace (or profile logs
  for `expect-log`). Absolute paths and paths escaping the fixture are rejected.
- `file` also accepts a heredoc. Content is copied literally, including
  newlines and comments, up to a line containing only the delimiter:

```text
file example.py <<PY
def hello():
    print("Hello")
PY
settings {"editor.tabSize": 4}
launch example.py
expect "Python"
```

### Actions

| Command | Description |
|---|---|
| `file path "content"` | Create or overwrite a fixture while the application is closed. |
| `settings {JSON object}` | Merge settings into the test profile while closed. |
| `launch [files...] [--cols N] [--rows N] [--session] [--no-workspace]` | Launch the installed app; defaults to 140 columns and 40 rows. Use `--session` on both launches to test session restoration. Use `--no-workspace` to omit the workspace directory argument and pass only the listed relative paths from the fixture's working directory. |
| `install-extension publisher.name[@version] [--timeout seconds]` | Install from Open VSX with the installed CLI while the editor is closed. Verify the fixture’s user inventory. Default timeout is 120 seconds. |
| `quit` | Close the current app cleanly; required before launching again. |
| `type "text"` | Send literal UTF-8 text. |
| `press keys...` | Send named keys in order. Examples: `press Home Ctrl+S`, `press Ctrl+Z Ctrl+S`. |
| `command "title"` | Use the command palette and wait for a matching result before accepting it. |
| `quick-open "query"` | Open the file picker and type the query. |
| `click "text" [screen options]` | Wait for the first matching location and click its terminal cell. |
| `resize columns rows` | Resize the PTY and wait for a repaint. |
| `remember-row name row` | Save the current text of a screen row for a later comparison. |
| `git-init` | Initialize a Git repository in the fixture workspace. |
| `git-add paths...` | Stage specified fixture files. |
| `git-commit "message"` | Create a commit using the isolated test identity. |

Supported named keys: Enter, Escape (Esc), Tab, Shift+Tab, Space, Backspace,
Delete, Insert, Home, End, Up, Down, Left, Right, PageUp, PageDown, F1–F12,
Ctrl+A–Ctrl+Z, Ctrl+Space, Alt+letter/digit, and Ctrl/Alt/Shift modifiers on
navigation and function keys. Names are case-insensitive. Unsupported
terminal chords are rejected; use the available terminal shortcut or
`command` instead. Use `type` for printable characters. The interpreter has
no arbitrary host-shell execution or Python-evaluation command.

### Assertions

Process assertions match a child process name, an exact argument, or a path
suffix in an argument. They follow only descendants of this editor instance,
including servers in their own process group.

- `expect-process tsserver.js [--timeout seconds]` waits for a running match.
- `expect-no-process tsserver.js [--timeout seconds]` observes absence for the
  whole interval while the editor runs (default one second). After `quit`, it
  waits for previously observed matching processes to exit (default 15 seconds).
- `expect-exit [--timeout seconds]` follows `quit` and checks that every
  observed descendant has stopped. The editor itself must exit successfully
  on `quit`. Put these process assertions on separate lines outside `expect-all`.


Assertions wait against the current completed terminal frame (or the
associated filesystem/log state) rather than old terminal output. The
default timeout is 20 seconds; `expect-host` defaults to 45 seconds. Override
with `--timeout seconds`. File, log and Git assertions are immediate if
there is no active application session.

| Command | Description |
|---|---|
| `expect "text" [screen options]` | Wait for a case-sensitive substring on screen. |
| `expect-not "text" [screen options]` | Wait for a substring to disappear. |
| `expect-pick "text"` | Wait for the picker result, excluding the input field. |
| `expect-file path "content"` | Wait for exact UTF-8 file contents. |
| `expect-host` | Wait for installed Node extension-host readiness. |
| `expect-log path "text" ["more"...]` | Wait for all substrings in a profile log. |
| `expect-indent "child" "parent"` | Wait for the first child occurrence to be indented farther right than the first parent occurrence. |
| `expect-same-row name row` | Wait until a row equals the previously remembered row. |
| `expect-git-staged [paths...]` | Verify the exact list of staged paths (empty list means none). |
| `expect-git-status "porcelain output"` | Verify exact Git porcelain status, including newlines. |

Screen options accepted by `expect`, `expect-not` and `click`:

- `--row N` or `--row last`: inspect one row (1-based).
- `--from-row N`: inspect only row N and below; mutually exclusive with
  `--row`.
- `--max-col N`: limit the search to the first N terminal cells of each row.
- `--on-row "text"` / `--exclude-row "text"`: select or exclude rows
  containing the specified substring.
- `--count N` (only `expect`): require exactly N occurrences in the region.
- `--timeout N`: override the wait deadline.

For example:

```text
click "▸" --on-row "nested"
expect "leaf.txt"
expect-indent "leaf.txt" "nested"
expect "hello" --row 4 --count 2
```

Use `expect-all [--timeout N]` and `end` to require multiple assertions to
hold in the same completed frame or poll:

```text
expect-all --timeout 45
    expect-not "is not assignable"
    expect "✖ 0" --row last
end
```

The block accepts only assertions, not nested blocks, individual timeouts
or actions. All commands and options are checked before launching Minecode.

See the existing [cases](cases/) for editor, Explorer, Git, terminal
completion, language-service, task and modal-editor examples.
