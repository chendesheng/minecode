# Helix reference cassettes

Canonical cassettes are generated in GitHub Actions by the `record-cassettes` workflow from the pinned
`helix/` submodule plus `scripts/oracle/helix/record.patch`. The recording is
not built on developer machines.

The [pinned recorder run for `8b2482e3a`](https://github.com/chendesheng/minecode/actions/runs/49064192374/job/150922641225)
regenerated all 1,297 Helix cassettes at that commit, including the 654
cases described below. Every JSON file matched the committed recording.

Replay with:

```sh
zig build test-oracle-helix
```

The main corpus covers ASCII and UTF-8 documents, one or more seeded cursors, and final
`normal`, `select`, `insert` or `command_line` mode. The `ex_*` cases check
command text and its one-based byte caret independently of the editor cursor. Cases store their seed and recorded states as
`buffers` arrays; a single-document case has one buffer. Workbench cases use
`kind: "workbench"` and record one or more named buffers plus the view layout.
Editor cases have a `height` (visible text rows, default 12) and record the
viewport as `scroll.top_line`/`scroll.left`. Their replay asserts text,
mode, selection count, every raw anchor/head selection,
the cursor set and the scroll position. Cases cover text objects (brackets,
quotes, word/paragraph), surround add/delete/replace, multiple cursors,
scrolling (`Ctrl-d`/`Ctrl-u`, `Ctrl-f`/`Ctrl-b`, `z` view commands) and the
basic edit/motion surface.

Fifteen `helix_lsp_*` cases record the LSP action key sequences (goto
definition/declaration/type definition/references/implementation, hover, code
actions, rename, document and workspace symbols, document and workspace
diagnostics, select references, and `]d`/`[d`). The pinned Helix integration
harness disables LSP (`lsp.enable = false`), so these cases record unchanged
editor state; the native engine tests assert the command each key dispatches.
The pinned `record-cassettes` check verifies their states.

The character-find/till and additional basic-command cases were captured
locally from the installed Helix 25.07.1 release binary (`2d903f82`), without
building Helix or running the remote workflow. Their cursor and mode were
observed in the terminal, and selection bounds were checked by deleting the
selection in a disposable document.

These cases cover `f/F/t/T` (including count, adjacency, no match, select mode
and repeat), long-word motion `W/B/E`, line boundaries `gh/gl/gs`, reverse
search `?/N`, `P/R`, `U`, indent/unindent `>/<`, and regex split `S`.

The line-break regressions and cases migrated from `helixEngine.test.zig`
were captured in a local terminal with the official Helix 25.07.1 release
(`a05c151b`). The captures use the saved document, mode, viewport and cursor
positions. Flipping and rotating selections exposed their other endpoints.
Separate key prefixes preserve intermediate checks.

In `open_o_on_line_break`, the selected newline after `abc` ends line 1.
Pressing `o` opens line 2 in Insert mode at column 1. Join cases check the
mapped selection after `J` and each space selected by `Alt-J`.

Further local captures from the same pinned release cover line-break edits
with multiple cursors, undo and redo, numeric edits, regex selections and
search direction after `?`, `*` and `Alt-*`. The `grapheme_*` and `utf8_*`
cases check combining marks, emoji sequences and wide characters. Terminal
grapheme positions were converted to one-based UTF-8 byte columns using the
saved text.

The `goto_line_*` cases record `G` with no count (`G` is a no-op), a counted
jump (`2G`) and the trailing-line clamp (`9G`). They were captured locally from
the installed pinned Helix 25.07.1 binary (`a05c151b`): the resulting block
cursor and selection were observed by inserting and deleting in disposable
documents, and the viewport follows the reference's `ensure_cursor_in_view`
scrolloff. The pinned `record-cassettes` check verified their recorded states.

The `move_up_first_line` case records `k` with the block cursor on the first
line's second column in a document whose first line is longer than the
viewport. Helix keeps the cursor in place instead of moving it to the first
column. It was captured locally from the installed pinned Helix 25.07.1
binary (`a05c151b`) by observing the unchanged block cursor after `k`. The
pinned `record-cassettes` check verified its recorded state.

Cases with `kind: "workbench"` seed named files and replay through the
terminal workbench. They check the active document and cursor, each buffer's
text including CRLF line endings, and the `layout` record with split
orientation, spatial group order, per-group tab order and active tab.
They use the same buffer-array schema and Helix recorder as the editor cases.
Run them with `zig build test` or `zig build test-window-cassettes`.

The `helix_open_*`, `helix_reopen_*` and `helix_enter_*` workbench cases
use JSON, JSONC and TypeScript files to exercise language indentation.
They cover empty files, blank and whitespace-only lines, UTF-8, CRLF,
missing final newlines, repeated edits and undo. In
`helix_open_below_empty_last_line`, `jj` reaches the empty final line and
`o` places the insertion cursor at line 3, column 1. The saved text and
cursor positions were captured locally with Helix 25.07.1
(`a05c151b`) and await verification by the pinned GitHub Actions recorder.

The five `helix_shell_*` captures use the installed Helix 25.07.1 release
(`a05c151b`) in a 60 by 12 terminal. After selecting the first three letters
with `vll`, each shell prompt ran `echo xyz`. The saved file, status line,
`:echo %{selection}` and `Alt+;` exposed the text, mode, cursor and both
ends of the selection. The [pinned GitHub Actions recorder](https://github.com/chendesheng/minecode/actions/runs/51366044446/job/158698821017)
verified all five recordings.

## Scenarios adapted from Vim

The 396 `zed_<group>_<line>.json` cases reuse the seed text and cursor
from the [Vim cassette with the same name](../../../../vim/test/data/oracle/README.md#scenarios-from-zed).
The suffix identifies the corresponding checkpoint in Zed's Vim recordings.
Each case uses Helix commands and records the resulting Helix state.
For example, `v2fb` extends to the second match, `vmiw` selects a word,
and `vx` selects a line. Numeric cases select the whole number with `%`
and trim a final newline with `_` before applying `Ctrl-a` or `Ctrl-x`.

Another 258 cases exercise Helix behavior directly. They include reversing
and crossing a selection, cycling the primary selection, counted nested
pairs, paragraph boundaries, UTF-8 motions, paste in Normal and Select
modes, and the `#` register for numeric sequences.

All 654 cases were captured locally with Helix 25.07.1 (`a05c151b`).
Flipping and rotating selections exposed the endpoints. For a single
newline, pasting the filename in Normal mode made the direction visible
in a longer range.
