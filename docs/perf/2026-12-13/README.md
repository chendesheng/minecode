# Helix 1,000-cursor performance improvements — 2026-12-13

Status: measurement report for the Position-native Helix selection pipeline and
editor/command-runner multi-cursor bottleneck fixes.

This follows [2026-12-11](../2026-12-11/README.md), which made grapheme
boundary scans cluster-local. At 1,000 cursors, multi-cursor operations still
suffered from two classes of overhead:

1. **Coordinate-space round-trips in `HelixEngine`**: selections were stored as
   `(lineNumber, column)` but converted to byte offsets (`getOffsetAt`) and
   back (`getPositionAt`) repeatedly across motion, normalization, and
   projection, plus full-file `modelValue()` flattening in `copySelection`,
   `splitSelectionsOnNewlines`, `selectLines`, `applyEditBatch`, and
   insert-mode transitions.
2. **Super-linear bottlenecks and redundant cursor validation**:
   - `AbstractLineHighlightOverlay.readFromSelections` (`currentLineHighlight.zig`)
     ran an O(N²) linear dedup loop before sorting (twice per cursor change,
     whereas upstream uses `Set` + sort).
   - `HelixEngine.applyEditBatch` rescanned the rebuilt document from byte 0
     twice per edit (`finalPosition`, O(N × file_size)).
   - `helixSelection.mapOffset`/`mapRange` scanned all M changes linearly per
     endpoint (O(N × M) = O(N²) in `recordInsertChanges`, `applyMappedEdits`,
     `repeatInsert`, `applySurround`, and `alignSelections`).
   - `commandRunner.mapPosition` scanned `edit.replacements` linearly twice per
     tracked selection endpoint (O(N²)).
   - `HelixEngine.regexSelection` (`%s`/`%S`) and `applySelectionFilter`
     (`K`/`Alt-K`) recompiled the Oniguruma regex per match/selection.
   - `CursorsController.setSelections`/`setStates` (`cursor.zig`) ran a
     redundant second `ensureValidState()` pass after `CursorCollection.setStates`,
     and `TextModel._isValidPosition` ran UTF-8 `getLineCodepointRange` walks
     even on basic-ASCII buffers.
   - `Editor.executeReplaceCommandsFor` (`codeEditorWidgetTerminal.zig`) did not
     mark the batch `_isTracked = true` (matching upstream `cursor.ts:818`), so
     typing at ≥1,000 cursors triggered `PieceTreeTextBuffer._reduceOperations`
     and collapsed all 1,000 per-cursor edits into one file-spanning edit.
   - `Editor.applyTextEdits` computed and discarded `AppliedTextEdit[]`, and
     `applyTextEditsWithPositionsWithOptions` called `getOffsetAt` twice inside
     its sort comparator instead of `Position.compare`.
   - `ProjectedViewModelLines.removeLines` called `orderedRemove` in a loop
     instead of shifting the tail once, and `applyRawChanges` recomputed the
     same line projection on consecutive duplicate `lineChanged` events.

## Headline results

- **Regex select (`%s/line`)**:
  - 300 LF lines (ReleaseFast): **27.8 ms → 0.86 ms** (**32×**); Debug: **264.4 ms → 2.39 ms** (**110×**).
  - 300 CRLF lines (ReleaseFast): **25.0 ms → 0.51 ms** (**49×**); Debug: **253.9 ms → 1.53 ms** (**166×**).
  - 1,000 LF lines (ReleaseFast): **35.9 ms → 1.47 ms** (**24×**).
- **1,000-cursor motions (ReleaseFast)**:
  - `999C`: **2.22 ms → 0.58 ms** (**3.8×**); 10× `C` at 980 cursors: **22.0 ms → 5.81 ms** (**3.8×**).
  - 20× `lh` / `jk` / `wb`: **13.3 / 15.1 / 13.0 ms → 5.56 / 5.22 / 5.89 ms** (**~0.26–0.29 ms/key**).
- **1,000-cursor edits & insert mode (ReleaseFast)**:
  - `indent(>)` on 1,000 lines: **2.18 ms** (`r`: **5.43 ms**, `d`: **2.27 ms**).
  - `i` + 5 typed chars + `Esc` on 1,000 distinct lines: **49.5 ms** (**~9.9 ms/char**, now also preserves all 1,000 cursors accurately at `N ≥ 1,000`).
  - Collapsed 1-line stress case (`r` on newlines → `d` → `i`×5): `d` **633 ms → 85 ms** (**7.5×**), `insert-5chars+Esc` **3,352 ms → 429 ms** (**7.8×**).
- **1,000-cursor viewport rendering (`EditorView`, ReleaseFast)**:
  - 10× (`l` + `refresh()` + `paint()`): **13.4 ms → 4.85 ms** (**0.48 ms/frame**).

## Matched results (ReleaseFast)

Apple Silicon macOS, Zig 0.17.1, `zig build bench-open -Doptimize=ReleaseFast -Dbench-filter="benchmark: helix"`.
1,000-line file (`line 0000 alpha beta gamma delta epsilon zeta eta theta\n`, 56 B/line).

| Scenario | Before (µs) | After (µs) | Speedup |
| --- | ---: | ---: | ---: |
| 256 `C` presses (300 lines) | 66,431 | 30,811 | 2.2× |
| `%s/line` (300 LF lines) | 27,806 | 862 | 32× |
| `%s/line` (300 CRLF lines) | 24,976 | 514 | 49× |
| `%` + `Alt+s` (300 LF lines) | 218 | 182 | 1.2× |
| `999C` → 1,000 selections | 2,216 | 576 | 3.8× |
| 10× `C` at 980 cursors | 21,999 | 5,813 | 3.8× |
| `%s/line` (1,000 LF lines) | 35,934 | 1,473 | 24× |
| `%s/line` (1,000 CRLF lines) | 26,342 | 1,415 | 19× |
| `%` + `Alt+s` (1,000 LF lines) | 692 | 468 | 1.5× |
| `;` collapse (1,000 cursors) | 616 | 262 | 2.4× |
| 20× `lh` (1,000 cursors) | 13,321 | 5,564 | 2.4× |
| 20× `jk` (1,000 cursors) | 15,118 | 5,224 | 2.9× |
| 20× `wb` (1,000 cursors) | 13,040 | 5,887 | 2.2× |
| `x` select line (1,000 cursors) | 593 | 208 | 2.9× |
| `K` keep-regex (999 cursors) | 9,213 | 3,919 | 2.4× |
| `>` indent (999 cursors, post-`x`) | 33,454 | 5,267 | 6.4× |
| `r` replace (collapsed 1-line) | 194,746 | 71,056 | 2.7× |
| `d` delete (collapsed 1-line) | 633,213 | 84,707 | 7.5× |
| `i` + 5 chars + `Esc` (collapsed 1-line) | 3,351,966 | 429,479 | 7.8× |
| View first frame (1,000 cursors) | 600 | 588 | 1.0× |
| View 10× (`l` + `refresh` + `paint`) | 13,434 | 4,847 | 2.8× |

Clean 1,000-line multi-cursor edits (cursors kept on 1,000 distinct lines via `gh`):

| Scenario (1,000 distinct lines) | ReleaseFast (µs) | Debug (µs) |
| --- | ---: | ---: |
| `>` indent | 2,178 | 14,731 |
| `r` replace | 5,431 | 18,966 |
| `d` delete | 2,267 | 15,195 |
| `i` + 5 chars + `Esc` | 49,492 | 173,335 |

## Debug comparison vs. 2026-12-11

| Case (`bench-open`, Debug) | 2026-12-11 | 2026-12-13 | Speedup |
| --- | ---: | ---: | ---: |
| 256 `C` presses → 257 selections | 372.1 ms | 147.4 ms | 2.5× |
| `%s/line`, 300 LF lines → 300 selections | 264.4 ms | 2.39 ms | 110× |
| `%s/line`, 300 CRLF lines → 300 selections | 253.9 ms | 1.53 ms | 166× |
| `%` + `Alt+s`, 300 LF lines → 300 selections | 1.66 ms | 0.87 ms | 1.9× |
| 2,000 boundary queries on 1 MB single-line | 40 µs | 39 µs | 1.0× |
