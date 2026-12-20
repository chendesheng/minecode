# Native Vim

Vim is a compiled-in built-in extension (`minecode.vim`). It does not
run in the Node extension host and does not load VSCodeVim.

Vim and the native Helix built-in (`docs/helix.md`) are mutually exclusive:
enabling one disables the other for the session and persists the other setting
off. Only one modal built-in consumes terminal keys at a time.

## Enable

Add to the user settings file:

```json
{
  "vim.enabled": true
}
```

The setting is read at startup, before the Node host starts. VSCodeVim is not
discovered or loaded regardless of whether it is installed.

Vim can also be enabled after the editor starts. The product composition root
registers two commands:

- `Vim: Enable` (`vim.enable`)
- `Vim: Disable` (`vim.disable`)

They are available from the command picker (`Ctrl-Shift-P`). Both commands
write `vim.enabled` to the user settings file (the same file opened by
`Open User Settings (JSON)`), so the choice survives a restart.

## Editor state ownership

The Vim engine keeps command state, registers, search state and Visual
endpoints. It uses the editor for edits, selections and undo history.

- `u` / `Ctrl-R` call `Editor.undo()` / `Editor.redo()`; a count repeats
  the undo or redo step. `Ctrl-O` / `Ctrl-I` likewise repeat through the
  shared navigation history.
- An insert session or an operator change is one editor undo group. The engine
  brackets it with `Editor.beginUndoGroup()` / `endUndoGroup()`.
- `j` / `k` call `Editor.moveLogicalLine`, which uses the cursor's
  `leftoverVisibleColumns`. The remembered column survives short lines, tabs and
  wide characters. At the first/last line the motion is a no-op (as in
  VSCodeVim), so a repeated `k`/`j` does not clear the remembered column.
- Visual mode keeps the inclusive anchor and active cursor, including the
  desired display column across short rows. The editor receives directed
  half-open ranges, one per row for a block.
- Insert-mode typing, editing, and navigation use the regular editor key
  dispatch. This gives Insert mode the same suggestions, snippet navigation,
  auto-closing pairs, and auto-indent as editing with Vim disabled.

## Supported surface

Normal/edit:

- Modes: normal, insert, replace, visual character/line/block, operator
  pending, command line, `/` and `?` search prompts.
- The status bar shows pending keys beside the mode. Press `:` to edit a
  command there. Position the caret with Left, Right, Home, End or a click.
  Use Backspace, Delete, `Ctrl-W` or `Ctrl-U` to edit. Enter executes the
  command and Escape cancels it.
- Counts, `h j k l`, `w W b B e E`, `0 ^ $`, `gg G`, `f F t T ; ,`,
  `{`/`}`, `+`/`-`/`_`, `H`/`M`/`L`, `gj`/`gk`.
- Operators `d c y`, `>`/`<` indentation, `f F t T` operator motions,
  doubled linewise forms (`dd`, `cc`, `yy`), `x X s S D C Y`. Counts before
  and after the operator multiply. For example, `2d3d` deletes six lines.
- `i I a A o O`, `p P`, `r`, `~`, `J`/`gJ`. A count on an insert-entry
  command repeats the entered text (`3iX` inserts `XXX`; `3oX` opens three
  lines containing `X`). `J`/`gJ` join `[count]` lines with a minimum of
  two, and `R` repeats the replacement text.
- `Ctrl-A` increments and `Ctrl-X` decrements the number under or after
  the cursor. Normal mode supports signed decimal, binary and hexadecimal
  numbers with zero padding.
- Registers: unnamed, named (`"a`–`"z`), black hole (`"_`) and the system
  clipboard registers `"+`/`"*`.
- Macro recording/replay (`q{a-z}`, `@{a-z}`, `@@`) with a recursion guard.
- Text objects: `iw aw iW aW`, `i(`/`a(`/`ib`/`ab`, `i[`/`a[`,
  `i{`/`a{`, and `i"`/`a"`, `i'`/`a'`, `` i` ``/`` a` ``. `i<`/`a<` work only
  when the language configuration declares `< >` (plaintext declares
  `()[]{}`). Bracket text objects and `%` use the editor's token-aware
  bracket-pair AST, so brackets inside comments and strings are skipped.
- `%`, `(`, `)`, `g_`, `g0`/`g^`/`g$`, `*`/`#`, `U`, `gv`, `gi`, and `.`
  dot-repeat for the last change (a count before `.` replaces the recorded
  count; insert and change repeats honor it). `%`, `g_`, `*`/`#`, and `H`/`L`
  accept counts; `M` keeps the middle screen line. Local marks use `m` and
  the mark-jump keys. Visual-block `I`/`A` prefix/suffix every selected line
  in one undo group. `Ctrl-O`/`Ctrl-I` use the workbench editor navigation
  history.
- `v`, `V` and `Ctrl-V` start or switch Visual modes. `o` swaps endpoints
  and `O` swaps horizontal corners of a block. `gv` restores the last
  selection or exchanges it with the active selection.
- Visual `ip` and `ap` select paragraphs. `gn` and `gN` select search
  matches in either direction. Visual `g Ctrl-A` and `g Ctrl-X` increase
  the step after each numeric replacement.
- `u`, `Ctrl-R`.
- Insert mode: text, Enter, Tab, Backspace, Delete, arrows, `Ctrl-W`, `Ctrl-U`,
  `Ctrl-R` register insert, `Esc`.

`"+` (system clipboard) and `"*` (primary selection) both resolve to the
terminal's single system clipboard. They are written by the register-consuming
commands (`y`, `d`, `c`, visual operators) and read by `p`, `P` and `Ctrl-r`;
a trailing line break marks the value linewise, and a failed or unsupported
clipboard read falls back to the last value written through the register.

Command surface:

- `/`, `?` incremental search through the editor model. While the prompt is
  edited, the cursor previews the first match after the prompt-start cursor and
  every match is highlighted with the Ctrl+F find-match colors (`incsearch` +
  `hlsearch`). `Enter` commits the pattern (a count before `/`/`?` commits to
  the count-th match), `Esc` restores the cursor and the previous pattern's
  highlights. `n`, `N` move through matches and move the current-match
  emphasis; `:noh`/`:nohlsearch` (any unambiguous prefix, like Vim) stops
  painting the highlights but keeps the pattern, so `n`/`N` keep searching and
  turn the paint back on; `*`/`#` highlight every occurrence of the word under
  the cursor. `:set regex`/`:set noregex` selects regex or literal matching.
- `:w`, `:q`, `:q!`, `:wq`, `:e`, `:bn`, `:bp`, `:bd`, `:sp`, `:vsp`,
  `:noh`/`:nohlsearch`, `:set ignorecase`/`:set noignorecase`, line jumps and
  `:$`. `:q`/`:q!`/`:wq` and `Ctrl-w q`/`Ctrl-w c` close the current view
  (editor group); closing the last file quits Minecode. `:bd` closes the
  active buffer/tab.
- `gd`, `gD`, `gh`, `gO`, `gf`, `Ctrl-]`.
  `gh` opens the hover at the cursor. Editor keydown listeners run before Vim,
  so the next key dismisses the hover before Vim executes its command; a motion
  key both hides the popup and moves the cursor.
- `zz`, `zt`, `zb`, fold commands through the editor command registry; each
  viewport command centers or aligns relative to the cursor, not the current
  top line.
- `Ctrl-E/Y/D/U/F/B` scrolling with counts (`Ctrl-E`/`Ctrl-Y` lines,
  `Ctrl-D`/`Ctrl-U` lines or half a page, `Ctrl-F`/`Ctrl-B` pages).
- `<C-w>` window prefix and `gt`/`gT`.
- `:` and `/` prompts render in the Vim status entry.

## List navigation

VSCodeVim contributes the `h`/`j`/`k`/`l`/`o` list bindings from its
`package.json`; VS Code core has none. The terminal ships the same defaults for
lists registered with `IListService` (Explorer/Outline, Search results, Source
Control changes/history, the multi-diff file list and the anchored breadcrumb
file/symbol pickers), always on and independent of `vim.enabled`, because an
installed VSCodeVim also applies them outside Vim mode:

| Key | Command |
| --- | --- |
| `j` / `k` | `list.focusDown` / `list.focusUp` |
| `h` | `list.collapse` |
| `l` | `list.select` |
| `o` | `list.toggleExpand` |
| `g g` / `Shift+G` | `list.focusFirst` / `list.focusLast` |
| `Ctrl+D` / `Ctrl+U` | `list.focusPageDown` / `list.focusPageUp` |
| `/` | `list.triggerTypeNavigation` |

`h` collapses the focused tree element (or selects its parent), `l` selects and
opens a file or toggles a folder, `o` toggles a folder, `g g`/`G` go to the
first/last row and `Ctrl+D`/`Ctrl+U` page. On a file, `o` only selects; it does
not open an editor. The keys are skipped while a text input owns the keyboard
(`inputFocus`) and in views without a registered list (Extensions, Timeline and
the panel lists, including Problems). The anchored breadcrumb pickers register
their visible tree with `IListService` like the Explorer tree, and unhandled
popup keys bubble to the shared resolver, so the same defaults (including the
`g g` chord and `keybindings.json` overrides) apply there. `/` is unavailable
in the pickers because their trees have no type-navigation callback.

`/` opens the terminal's type-navigation input over the side bar title row for
the focused list (currently the Explorer and Outline). Typing prefix-matches
the visible labels case-insensitively and moves the selection; Backspace edits
the query, Enter keeps the match, and Escape restores the selection from before
the search. This is the terminal's visible adaptation of upstream
`List.triggerTypeNavigation` (an invisible 800 ms type-ahead); lists without
type-navigation callbacks ignore the command.

The bindings are ordinary `list.*` defaults, so `keybindings.json` can override
or remove them.

## Explorer file operations

With the Explorer tree focused and no text input active, the terminal also
ships the common Vim Explorer file mappings as always-on defaults (independent
of `vim.enabled`, like the list navigation above):

| Key | Command |
| --- | --- |
| `a` | `explorer.newFile` |
| `r` | `renameFile` |
| `d` | `deleteFile` |

`r` requires a non-root writable item, matching the `F2` keybinding; `d`
opens the same permanent-delete confirmation as `Delete`/`Shift+Delete` and
ignores roots. Like the list navigation keys they take precedence over
automatic type navigation. These are ordinary keybindings, so they can be
overridden or removed in `keybindings.json`.

## Markdown preview

Focused Markdown previews accept `j`/`k` to scroll one rendered row,
`Ctrl-D`/`Ctrl-U` to scroll half a viewport and `/` to open the preview find
widget. Like the list bindings above, these are terminal defaults independent
of `vim.enabled`: previews are read-only, and the keys edit the find query
while its input has focus.

## Editor navigation history

`Ctrl-O` and `Ctrl-I` use the ported VS Code editor navigation history, not a
Vim-owned jump stack:

- `IHistoryService`-shaped `goBack`/`goForward` exposed through the built-in
  extension API.
- `EditorNavigationStack` stores group, path, pane selection and viewport.
- Separate `NONE`, `EDITS` and `NAVIGATION` filtered stacks.
- Default, per-editor-group and per-editor scoped stacks.
- The stack lives in memory for the session, like upstream `HistoryService`;
  only the recently opened editor list (`history.entries`) is persisted, in
  workspace-scoped storage.
- Recently closed editors (up to 20) are recorded and can be reopened through
  `workbench.action.reopenClosedEditor`. Closing a group in one operation keeps
  a shared batch id.

Vim records jump points explicitly (`G`, `gg`, `%`, paragraphs, `H`/`M`/`L`,
search, marks and definition jumps) before moving. Plain horizontal/word
motions do not enter the history.

The full upstream history service also tracks selection reason events and
persisted recent-file history. This port implements the pane-selection
abstraction and event source, the filtered/scoped stacks and JSON persistence;
it does not port upstream's SQLite storage or cross-window propagation.

## Deliberate non-goals

- Vimscript evaluation, `.vimrc`, plugins and Neovim integration.
- Global marks. Local marks are supported.
- Multi-cursor operators.

These are documented gaps, not hidden behavior. Do not add VSCodeVim back as a
fallback; extend the native engine instead.

## Layout

- `src/vs/editor/contrib/vim/browser/vimEngine.zig` — state machine and edits.
- `src/extensions/vim/src/vimExtension.zig` — built-in extension
  adapter.
- `src/vs/workbench/api/common/extensionApi.zig` — extension-facing interfaces.
- `src/vs/workbench/api/common/keyInput.zig` — generic key-input registry.
- `src/vs/workbench/api/browser/builtinExtensionHost.zig` — host adapters.

Tests:

- `src/vs/editor/contrib/vim/test/browser/vimEngine.test.zig`
- `src/extensions/vim/test/vimExtension.test.zig`

## Reference cassettes

`src/vs/editor/contrib/vim/test/browser/vimCassette.test.zig` replays JSON
cassettes recorded from a real Neovim by `scripts/oracle/record_nvim.py`
(pinned release in `scripts/oracle/nvim/PIN`, currently `v0.10.4`). The data
lives in `test/data/oracle/`. Replay is hermetic, needs no Neovim, and runs
via `zig build test-oracle` (both lanes) or `zig build test-oracle-vim` (this
lane only).

The editor corpus covers UTF-8 text and one seeded cursor. The recorder
supports Normal, Insert, Replace and all three Visual modes. Visual cases
check the anchor, active cursor and direction of every selected range.
The [corpus notes](../src/vs/editor/contrib/vim/test/data/oracle/README.md)
map selected scenarios to Zed's Vim recordings. Every editor cassette also
records `height` and the viewport `scroll.top_line`/`scroll.left` (captured
from `winsaveview()` after a redraw), and the replay asserts them.

Workbench cases cover opening and splitting lines in named JSON, JSONC and
TypeScript files, vertical splits and buffer switching
(`:vsp`, `C-w` navigation, `:bn`). They use the same buffer-array schema with
`kind: "workbench"` and replay through the terminal workbench with the Vim
extension active. Besides text/cursor, they assert split orientation, spatial
group order, tab order and the active tab/group. They run in the full
`zig build test` suite and the focused `zig build test-window-cassettes` lane.
Replay checks register contents
through the text produced by pasting. To refresh or add recordings, follow
[the recorder instructions](../scripts/oracle/README.md) to install the pinned
Neovim, record the cases and regenerate the embedded index.
The same recording/check also runs in the `Record cassettes` GitHub workflow.
