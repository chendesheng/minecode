# Native Helix

Helix is a compiled-in built-in extension (`minecode.helix`). It does
not run in the Node extension host and does not load a Helix plugin. It is a
deliberate Zig addition, not a VS Code upstream port, and follows Helix's
selection-first editing model: a movement builds a selection, then `d`/`c`/`y`
acts on it.

## Enable

Add to the user settings file:

```json
{
  "helix.enabled": true
}
```

The setting is read at startup. Helix can also be enabled after the editor
starts through the command picker (`Ctrl-Shift-P`):

- `Helix: Enable` (`helix.enable`)
- `Helix: Disable` (`helix.disable`)

Both commands write the user-level `helix.enabled` setting, so the choice
survives a restart. There is no `Helix: Toggle` command.

## Vim and Helix are mutually exclusive

Only one modal built-in consumes keys at a time. Enabling Helix disables Vim for
the session and persists `vim.enabled:false`; enabling Vim does the same to
Helix. If both settings are true at startup, Helix takes precedence, Vim is
disabled and persisted off, and the editor reports the precedence.

## Editor state ownership

The Helix engine keeps Helix command state: pending prefix/count, the selected
register, search pattern, macro recording, the last inserted text and the
canonical selection set. Content, undo/redo history and the rendered cursor
projection belong to the editor:

- Cursor state is derived from the engine's selection set; the vertical
  desired column is engine state (`desired_column`). The editor stores only
  the rendered projection of that set.
- `u`/`U` call `Editor.undo()`/`Editor.redo()`. An insert session or a change
  command is one editor undo group; the engine brackets it with
  `beginUndoGroup()`/`endUndoGroup()`. After each normal-mode key the engine
  closes any open undo group, matching the reference's per-key history
  granularity (the recorder's seeded edit is committed together with the first
  edit command, and a selection-only command commits it separately).
- Selections are Helix ranges in the engine's store: `anchor`/`head` are kept
  verbatim and every command restores the block-cursor invariant
  (`ensure_invariants`: grapheme aligned, one grapheme wide, point only at the
  end of the document). Commands that Helix defines in terms of the block
  cursor (`w`/`b`/`e`, text objects, `r`, `~`, insert placement, dot repeat)
  read `Range::cursor()` rather than the editor's selection head.
- The engine owns the block-cursor projection. Its canonical selection set is
  a raw Helix range list; the editor only stores the rendered projection: the
  caret sits on `Range::cursor()` (the previous grapheme of a forward head),
  and a forward selection ends before that cell, matching the reference's
  `doc_selection_highlights`. This is implemented entirely in
  `helixEngine.zig` using the ordinary editor selection API; the editor has no
  modal cursor mode. Insert mode uses the editor's insertion points and the
  pre-insert ranges stay in the engine until Escape projects the final
  selection. The reference-cassette replay asserts the rendered caret and the
  projected selection alongside the raw ranges and cursor set.
- The primary selection is stored first. Normalization sorts and merges ranges
  like Helix's `Selection::normalize`, tracks the primary range across that
  sort/merge, and moves it back to index 0; this keeps `C` then `l` on the
  copied line, matching the reference's `primary_index`.
- Counts follow Helix's lifecycle: a command consumes its count and any
  completed keymap event clears it again, so commands that do not read a
  count (replace, insert-entry) cannot leak it into the next command.
  `p`/`P`/`R` repeat their register text `count` times. Counts also repeat
  viewport scrolling (`zj`/`zk`), line opening (`o`/`O`), undo/redo, history
  navigation, buffer switching, surround nesting (`md`/`mr`), `gt`/`gb`
  window targets and dot-repeat operations. A count survives the prefix,
  register and pending-argument keys that still need another key; the sticky
  `Z` view prefix is the exception, clearing a preceding count because
  Helix's sticky keymap node clears pending keys.
- `j`/`k` move by visual line: model lines when the document does not wrap and
  the editor's wrapped-line movement when it does. `gj`/`gk` move by logical
  line. The engine remembers the desired column across repeated vertical moves,
  so crossing a shorter line and moving on restores the original column instead
  of staying clamped. At the first and last line the motion is a no-op and keeps
  the remembered column.
- Insert mode is tracked as a Helix insert session: the engine keeps the
  insert-mode ranges, maps them through the typed edits with Helix's sticky
  associations, and on Escape produces the same selection as the reference
  (only `a` restores one grapheme left). Typing itself uses the regular editor
  key dispatch for suggestions, snippet navigation, auto-closing pairs, and
  auto-indent.
- Select mode cursor colors are hardcoded from Helix's Gruvbox theme scopes:
  the primary block uses `ui.cursor.primary.select` (`#fe8019` background,
  `#3c3836` foreground) and other cursors use `ui.cursor.select` (`#d65d0e`
  background, `#3c3836` foreground). Normal and Insert modes keep the editor's
  configured cursor style and theme colors.
- Search uses the model's regular-expression matcher. `/` and `?` preview
  matches while the prompt is edited by moving the selection to the first
  match (or, in select mode, extending the selection with it); like Helix,
  no occurrences are highlighted beyond the selection itself. `Enter`
  commits and `Esc` restores the prompt-start selections. Searches start at
  the end of the primary selection for forward matches and its start for
  backward matches. They preserve its direction and keep the other
  selections. `ITextEditor` is the only editor surface the engine sees.

There is no Helix-owned undo history. The engine owns the canonical selection
set; the editor stores only its rendered projection, and the engine reconciles
the two when an external action (pointer, undo, editor command) changes the
editor cursor. The engine stores the last selection set only for `gv`.

### Grapheme boundaries

Helix ranges are grapheme-aligned. The engine's boundary queries
(`prevGraphemeBoundary`/`nextGraphemeBoundary`/`isGraphemeBoundary`) walk only
the cluster around the requested UTF-8 byte offset, matching helix-core's
rope-based `GraphemeCursor` and VS Code's offset-started `GraphemeIterator`
(`src/vs/base/common/strings.ts`). They never restart at the start of the line
or document, so a long minified line costs O(cluster) and typical ASCII O(1).
VS Code stores UTF-16 code units; this port uses UTF-8 byte offsets and columns,
so the low-surrogate adjustment maps to a continuation-byte adjustment in
`strings.nextCharLength`/`prevCharLength`/`getCharContainingOffset`. Cursor
left/right movement uses those helpers, so it skips whole grapheme clusters,
including combining marks, ZWJ emoji and regional-indicator flags. The engine
uses native model offsets throughout: non-LF `TextReader` snapshots keep their
real line endings, and the boundary helpers treat CRLF as one grapheme cluster.

## Supported surface

The implementation follows Helix's published keymap
(<https://docs.helix-editor.com/keymap.html>) with a small number of documented
TUI/Vim-compatibility aliases.

### Normal mode

Motions (normal mode replaces the selection; select mode extends it):

- `h`/Left, `j`/Down (visual line), `k`/Up, `l`/Right.
- `w`, `b`, `e`, `W`, `B`, `E`.
- `f`/`F`/`t`/`T` across the whole document, selecting from the block
  cursor. `f`/`F` include the match; `t`/`T` exclude it and skip an
  immediately adjacent match. If there are too few matches for the count,
  the selection stays unchanged. `Alt-.` repeats the last find or diagnostic
  motion. Finds retain their count and extend behavior. Matching brackets
  with `mm` leaves the previous repeatable motion intact.
- `Ctrl-b`/PageUp, `Ctrl-f`/PageDown, `Ctrl-u`/`Ctrl-d`.
- `Home`/`End`, `Ctrl-o`/`Ctrl-i` and `Tab` (editor navigation history),
  `Ctrl-s` (save the current selection to the history jumplist).
- `<n>G` jumps to line n (for example `2G`); the count is clamped to the last
  line that has content, so a trailing line break is never the target. A bare
  `G` is a no-op: Helix has no Vim-style goto-last-line; `ge` is the last line
  with content.
- `]d`/`[d` move to the next/previous diagnostic in the current document through
  the editor's marker navigation commands.

Selection manipulation:

- `v` toggles select (extend) mode. At an empty EOF cursor in a nonempty
  document, entering Select mode selects the preceding grapheme. Extending
  vertically onto the empty line after a final newline keeps the old range.
- `x` selects the current line and repeated `x` extends down. `X` extends to
  whole-line bounds including the break. `Alt-x` drops partial lines at the
  ends of a multiline selection and leaves a single line alone. `%` selects
  the whole file.
- `;` collapses to the cursor, `Alt-;` flips anchor/head, `Alt-:` ensures a
  forward selection.
- `,` keeps the primary selection; `Alt-,` removes it.
- `C`/`Alt-C` copy the selection to the next/previous line.
- `(`/`)` rotate the primary selection in document order by the given count.
- `K`/`Alt-K` keep/remove selections matching a regex prompt; `&` aligns the
  selections by cursor column; `Alt-(`/`Alt-)` rotate selection contents in
  groups of the given count.
- `[space`/`]space` add a newline above/below each selection's line range.
- `Alt-s` splits on newlines; `Alt-minus` merges all selections; `Alt-_`
  merges consecutive selections. `_` trims whitespace from the ends of each
  selection without editing the document.
- `s` opens a regex prompt and selects matches inside the current selections;
  `S` splits selections on regex matches. `%s` is the global-replace entry
  point.

Changes:

- `d`, `Alt-d` (no yank), `c`, `Alt-c` (no yank), `y`, `p`, `P`, `R`, `r`,
  `~`, `` ` ``, `Alt-``. `r` accepts Enter and Tab, replaces every grapheme of
  a multi-line selection and is a no-op for an empty selection. Register
  commands leave select mode and return to normal.
  In Normal mode `p` and `P` select the pasted text in the original direction.
  In Select mode they keep the original selection mapped through the edit.
  Paste is linewise when any register fragment ends in a line ending.
  Pasting at EOF preserves the fragment without adding a newline.
- `i`, `a`, `I`, `A`, `o`, `O`; `.` replays the command that entered insert
  mode followed by the typed insert text (including `c`, `a`, `A` and
  `o`/`O`), and honors a count; `u`/`U` undo/redo; `Ctrl-R` is a TUI redo
  alias. `a` on the final grapheme appends a line ending before entering
  insert mode, matching the reference. A selected line break belongs to the
  line it ends. With the cursor on the break after line 1, `o` opens line 2.
- `>`/`<` indent/outdent selected lines using the active editor model's
  indentation settings, mapping the original ranges through the edits and
  returning to normal mode. `=` runs format selection through the command service.
- `J` joins lines inside the selections and strips a matching line-comment
  token from the joined lines using the active language configuration.
  `J` maps the original selections through the join. `Alt-J` selects each
  inserted space.
- `Ctrl-a`/`Ctrl-x` increment/decrement a number when the whole selection is
  that number; surrounding text makes the command a no-op like the reference.
  Decimal, `0x`/`0o`/`0b` integers, `_` separators, zero padding, signs and
  saturation are supported. Prefix either command with `"#` to increase the
  amount by one for each selection in document order. For example, applying
  `"#2<C-a>` to three selected zeros gives `2`, `3`, `4`.
- `Ctrl-c` toggles line comments.
- `g.` jumps to the end of the last change in the current undo-stack revision,
  including after undo. `gw` is editor-only word hints: two-character labels
  appear over visible words in the active editor and selecting one moves and
  reveals the selection. Labels are placed in the text area, never in the
  gutter. Typing highlights the matched label prefix and dims the other
  labels; the selected word is brought into view with Helix's scrolloff rule,
  not centered. Escape, Tab or scrolling closes the hints and restores the
  editor cursor.
- `"` selects a register; `Q` starts/stops macro recording and `q` replays.
- `/` searches forward and `?` searches backward; typing previews the first
  match with the selection and no occurrence highlights. `n` always moves
  forward and `N` always moves backward. In Select mode each step adds a
  match, including every step of a counted search.
- `*` and `Alt-*` set a literal search pattern from the selections without
  jumping to another match. `*` adds word boundaries where the selected
  text starts or ends at one. `Alt-*` also matches inside words.

Unavailable commands report a status message instead of silently diverging:
`Alt-u`/`Alt-U` (history tree), shell pipe/insert keys (`|`, `!`, `$`,
`Alt-|`, `Alt-!`), `Ctrl-z` suspend, and unimplemented window/space/bracket
subkeys.

### Window focus hints (TUI-specific)

`F4` opens a flat focus-hint overlay for the whole workbench. Every visible
focusable/interactive control is labelled at once with a two-character label:
activity entries, editor and sidebar/panel tabs, tree rows, toolbar and
status-bar entries. Typing the label focuses the element or activates it like
a pointer click. Backspace clears the typed prefix; Escape, Tab or a scroll
closes the overlay. There are no levels to descend. This is a TUI-only feature;
it is separate from Helix's editor-only `gw`.

### System clipboard registers

`"` selects `+` (the system clipboard) and `*` (the primary selection) like any
named register. A terminal exposes a single system clipboard, so both names
resolve to the host clipboard service. A yank, delete or change through either
register writes the joined selection fragments to the clipboard (OSC 52, with
the last text retained in memory); `p`, `P`, `R` and `Ctrl-r` read the
clipboard. When it still contains the last yank, the saved per-selection
fragments are reused so a multi-selection paste stays separate; otherwise the
external clipboard is one fragment. A trailing line break makes the paste
linewise, matching Helix's `paste_impl`. If the host offers no clipboard
service, the registers fall back to the internal unnamed/named storage.

### Minor modes

- `g` goto mode: `gg` first line, `<n>gg`/`<n>G` line n (skipping a trailing
  blank line), `ge` last non-blank line, `gh` line start, `gl` last grapheme
  before the line break, `gs` first non-blank, `g|` column on every selection,
  `gt`/`gc`/`gb` viewport top/center/bottom, `gj`/`gk` textual line down/up,
  `g.` last modification, `gw` editor word hints, `gd` definition, `gD`
  declaration, `gy` type definition, `gi` implementation, `gr` references,
  `gf` file under cursor, `gn`/`gp` next/previous buffer, `gv` last selection.
  `0` and `^` are TUI aliases for `gh` and `gs`; `V` is a TUI alias for `X`.
  `$` is Helix's shell-keep-pipe command, which is unavailable in the TUI.
- `[`/`]` bracket prefix: `[d`/`]d` previous/next diagnostic and
  `[space`/`]space` add-newline above/below. The other unimpaired (`[`/`]`)
  motions are not ported and report that status; Escape or an unknown key
  cancels the prefix.
- `m` match mode: `mm` matching bracket, `ms`/`md`/`mr` add/delete/replace a
  simple bracket or quote surround, and `mi`/`ma` select inside/around a
  text object. Text objects are `w`/`W` (word/WORD), `p` (paragraph), a
  specified bracket or quote (`(`, `[`, `{`, `"`, `'`, `` ` ``), or `m`
  for the closest surround pair. Pair objects preserve selection direction.
  Use `2mim` for the next enclosing pair or `2map` for two paragraphs.
  `mip` includes the paragraph's final line break. Lines containing only
  spaces or tabs remain part of the paragraph. Bracket matching and bracket
  text objects use the editor's token-aware bracket-pair AST for configured
  pairs and skip brackets inside comments and strings.
  Explicit pair objects also support plain-text delimiters such as `<`/`>`
  outside the language configuration. Tree-sitter-only objects (`f`, `t`, `a`, `c`,
  `T`, `g`, `x`) report that the grammar object is unavailable.
- `z` and `Z` view mode: `zc`/`zz` center, `zt` top, `zb` bottom, `zj`/`zk`
  scroll one line, `Ctrl-d`/`Ctrl-u`/`Ctrl-f`/`Ctrl-b`, `Backspace` and
  `Space` page. `Z` is sticky until Escape; `zm` is a no-op because the
  terminal has no horizontal scroll.
- `Ctrl-w` window mode: `w` navigate groups, `v` vertical split, `s` horizontal
  split, `h/j/k/l` navigate, `q` close the active editor group, `o` close
  others, `=` even widths.
- Space mode maps to existing workbench and editor commands: `space f`/`space b`
  quick open, `space e` explorer, `space s` document symbols, `space S`
  workspace symbols, `space /` find in files, `space d`/`space D` Problems
  (workspace diagnostics; the port has no document-only filter), `space a` code
  actions, `space r` rename, `space k` hover, `space h` references, `space c`
  line comment, `space C` block comment, `space w` window mode, `space ?`
  command palette. Unmapped picker/clipboard/DAP keys report that the command
  is unavailable.

### Insert mode

- Text/UTF-8 character input, Enter/Ctrl-j, Tab (smart tab), Shift-Tab,
  Backspace/Ctrl-h, Delete/Ctrl-d, arrows, Home/End, PageUp/PageDown.
- `Ctrl-Space` opens suggestions. Tab or Enter accepts the selected item,
  and Tab and Shift-Tab navigate snippet placeholders. Shift-Tab inserts a
  literal tab outside snippets.
- `Ctrl-w`/`Alt-Backspace` and `Alt-d`/`Alt-Delete` delete a word backward or
  forward; `Ctrl-u` deletes to line start; `Ctrl-k` deletes to line end.
- `Ctrl-r` inserts a register; `Ctrl-s` commits an undo checkpoint; `Ctrl-x`
  triggers completion; Escape or Ctrl-c returns to normal mode. Home moves to
  column 1 (the editor's smart-home position is not used).
- Escape ends the insert undo group and collapses each selection one character
  to the left, matching Helix's one-character normal cursor.
- `i` inserts before the selection, `a` after it, `I` at the first non-blank,
  `A` at the line end, and `o`/`O` open a line below/above.
- `.` repeats the last inserted text at the current selections, including
  accepted completions and automatically inserted closing characters.

### Command line and prompts

- `:w`, `:q`, `:q!`, `:wq`, `:x`, `:e <path>`, `:reload`, `:bn`, `:bp`,
  `:bd`/`:bc`/`:bclose`, `:sp`, `:vsp`, `:noh`, `:$`, a numeric line,
  `:format`, and
  `:set ignorecase|noignorecase|smartcase|regex|noregex`.
- `:q`, `:q!`, `:wq`, `:x` and `Ctrl-w q`/`Ctrl-w c` close the active view
  (the workbench editor group); closing the last file quits Minecode.
  `:bd`/`:bc`/`:bclose` close the active buffer/tab instead. The engine ends
  its interaction with the closed editor before the next key and never reads
  its state.
- Unknown commands report `Helix: unsupported command`.
- The `:`, `/`, `?`, `s`/`S` and replace prompts support text input,
  Backspace, `Ctrl-u`, `Ctrl-w`, Enter and Escape.
- The status bar shows `NOR` for Normal, `INS` for Insert and `SEL` for Select.
  A separate item shows pending keys and counts. The position item shows
  `1 sel` or the primary selection and total in document order, such as
  `3/3 sels`. Use `(` and `)` to cycle the primary selection.
- `:`, `/`, `?`, `s`, `S`, `K` and `Alt-K` share an input beside the mode.
  Left, Right, Home, End and clicks move the caret. Delete removes the
  next character. Each pattern edit previews the result against the
  selections you started with. Clearing the pattern restores them.
  Enter accepts the result or executes the edited command. Escape cancels
  and restores the original selections.

## Deliberate non-goals

These are documented gaps, not hidden behavior:

- Tree-sitter syntax nodes, the tree-sitter-only text objects (`f`, `t`, `a`,
  `c`, `T`, `g`, `x`), syntax-aware expand/shrink, and the unimpaired `[`/`]`
  motions other than `[d`/`]d`.
- Shell integration (`|`, `!`, `$`, `:sh`, `:pipe`, `:read`, `:write`).
- LSP actions without an existing editor/workbench command: the jumplist
  (`space j`), changed-file (`space g`) and last-picker (`space '`) pickers, and
  first/last diagnostic (`[D`/`]D`). Rename, code actions, document and
  workspace symbols, document/workspace diagnostics and `[d`/`]d` navigation
  map to the existing commands listed above.
- Sticky view mode `Z` (the `Z` key enters plain view mode), horizontal
  scrolling `zm`, relative line numbers, themes and `config.toml`.
- Insert-mode completion (`Ctrl-x`).
- Change-history walking (`Alt-u`, `Alt-U`).
- Unicode case mapping beyond ASCII and date/time increments.
- The window-wide Vimium-style focus hints are TUI-specific (`F4`), not a
  Helix upstream feature.
- Vim/Helix plugins and any parallel undo or selection model.

## Layout

- `src/vs/editor/contrib/helix/browser/helixEngine.zig` — state machine,
  selections, edits, registers, search and prompts.
- `src/extensions/helix/src/helixExtension.zig` — built-in
  extension adapter and per-model engines.
- `src/extensions/helix/src/helixRuntime.zig` — enable/disable
  commands and persisted `helix.enabled`.
- `src/tui/app.zig` — startup selection and the single active modal host.

Tests:

- `src/vs/editor/contrib/helix/browser/helixSelection.zig` — Helix range,
  cursor, grapheme-boundary and history-mapping primitives.
- `src/vs/editor/contrib/helix/test/browser/helixEngine.test.zig`
- `src/extensions/helix/test/helixExtension.test.zig`
- `src/extensions/helix/test/helixRuntime.test.zig`
- `src/vs/editor/contrib/helix/test/browser/helixCassette.test.zig`

Run the focused suites with:

```sh
zig build test-helix          # native integration and selection primitives
zig build test-oracle-helix   # strict reference cassettes
```

## Reference cassettes

Helix has no embeddable RPC. GitHub Actions generates canonical cassettes
from the pinned `helix/` submodule. `.github/workflows/record-cassettes.yml` applies
`scripts/oracle/helix/record.patch`, runs Helix's own integration harness, and
uploads the JSON artifact for review and commit. Local observations from a
release binary remain candidates until the pinned recorder verifies them.
See the [cassette notes](../src/vs/editor/contrib/helix/test/data/oracle/README.md)
for capture details. Do not build Helix locally.

`helixCassette.test.zig` replays the committed data against the native engine
via `zig build test-oracle-helix` (Helix lane) or `zig build test-oracle`
(both lanes). The replay reproduces the recorder protocol instead of inventing
one:

- The seed is one Helix selection per cursor (`Range::new(i, i + 1)`, or a
  point at the end of the document), not a point cursor. The harness starts
  from the reference's default blank line and replaces it with the seed inside
  a still-open undo group, so the first command's history matches Helix's.
- The recorded `cursor`/`cursors` are `Range::cursor()` values: the previous
  grapheme boundary of a forward range's head, otherwise the head. The replay
  derives them the same way instead of reading the editor's selection head.
- Every recorded field is asserted: text, mode, `selection_count`, every raw
  `selections` anchor/head range (direction included), the cursor set, and the
  viewport (`scroll.top_line`/`scroll.left`). Cassettes carry a `height` (the
  reference's inner text rows; default 12) and the replay uses the same
  viewport, including Helix's default `scrolloff` reveal of the seeded cursor.
- The reference commits pending changes to history after each non-insert key
  event; the engine does the same, which is why `d u` and `x d u` restore
  different states in the corpus.

The corpus covers the reference's bracket/quote/word text objects, surround
add/delete/replace, multiple cursors, and scrolling (`Ctrl-d`/`Ctrl-u`,
`Ctrl-f`/`Ctrl-b`, view-only `z` scrolling, alignment and seed reveals). It
also records the basic key coverage added for the native key suite: arrows,
Home/End, PageUp/PageDown, counted paste/replace, `r` Enter/Tab/multi-line
cases, `K`/`Alt-K`, `&`, `Alt-(`/`Alt-)`, bracket-space newlines, sticky `Z`,
`z` half-page keys, insert cursor movement/smart tab/registers, and trailing
blank-line `ge`/`gg`. The `tutor_copy_selection_C_l` case pins the primary
cursor after `C` then `l`: the motion must keep the copied selection on the
second line primary.

Fifteen `helix_lsp_*` cases cover the LSP action key sequences: goto
definition/declaration/type definition/references/implementation, hover, code
actions, rename, document and workspace symbols, document and workspace
diagnostics, select references, and `]d`/`[d` navigation. The pinned Helix
harness runs with `lsp.enable = false`, so these record the key sequence's
effect on editor state (unchanged). The command each key dispatches is asserted
by the engine tests, not by the cassette. The pinned `record-cassettes` check
verifies the recorded states.

Workbench cases cover opening and splitting lines in named JSON, JSONC and
TypeScript files, vertical splits and buffer switching
(`C-w v`, `g n`). They use the same buffer-array schema with
`kind: "workbench"` and replay through the terminal workbench with the Helix
extension active. Besides text/cursor, they assert split orientation, spatial
group order, tab order and the active tab/group. They run in the full
`zig build test` suite and the focused `zig build test-window-cassettes` lane.

The `Linux (tests)` CI job runs both Helix and Vim cassettes with
`zig build test-oracle`. Both suites must pass with all assertions enabled.
See [scripts/oracle/README.md](../scripts/oracle/README.md) for the
`check`/`record` workflow and artifact flow.

Tutor coverage is tracked explicitly. Covered: basic `hjkl`, word and WORD
motions with counts, character and multi-cursor deletion, insert/append/open
variants, line selection/delete/extend, change (including linewise change),
replace, case toggling, text objects, registers, surround, search selection,
join, split selections on lines, copy selection to the next line (`C`), macros,
undo/redo, dot repeat, and multi-cursor edits. Remaining gaps are the
documented non-goals below (tree-sitter objects, the remaining LSP pickers, shell
integration, broader window/split behavior); they are engine gaps or UI-only
features, not silently skipped requirements.
