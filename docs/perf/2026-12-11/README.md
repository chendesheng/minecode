# Helix multi-cursor profile and grapheme-boundary fix — 2026-12-11

Status: measurement report for the cluster-local grapheme boundary fix. The
runtime changes are in the same working tree.

This follows the end-to-end profile that showed Helix `C`
(`copy_selection_on_line`) slowing down badly as selections accumulate. The
work removes the full-document grapheme rescans and the per-comparison model
conversions in selection normalization, and ports VS Code's UTF-8 equivalents of
the cursor grapheme helpers.

## Headline results

- 200 `C` presses on a 700-line ASCII file in the default Debug build:
  **13.06 s → 0.837 s** (about 16×); selection count and text are unchanged.
- A 500-cursor burst in one batch takes **2.60 s** in Debug (one render); the
  remaining cost is the inherent per-selection normalization/projection/editor
  update, not grapheme scanning.
- A simulated 500-selection `C` press in the boundary microbenchmark:
  **235 ms → 8 µs** for the five boundary queries per selection.
- On a 1 MB single-line ASCII ("minified JS") text, a boundary query near the
  end: **6.58 ms → 4 ns** in the microbenchmark. Line-start scanning would still
  be O(line); the new walk starts at the offset and reads only the cluster.
- Post-fix samples no longer show `prev/next/isGraphemeBoundary` or
  `graphemeBreak` among the top functions. The residual model hotspots are
  `PieceTreeBase.positionInBuffer`/`getOffsetAt`/`getPositionAt` and
  `currentLineHighlight.readFromSelections` (all O(selections) per press).

## What changed

- `src/vs/base/common/graphemeBreak.zig`:
  - new `prevBoundary`/`nextBoundary`/`isBoundary` walk only the cluster around
    the requested UTF-8 byte offset (the UTF-8 analogue of VS Code's
    offset-started `GraphemeIterator`); ASCII fast paths in
    `decodeAt`/`prevCodePoint`, and `GraphemeIterator.initAt`.
  - UTF-16→UTF-8 adaptation documented in the header: offsets and lengths are
    bytes; low-surrogate handling becomes continuation-byte handling.
- `helixSelection.zig`: the Helix boundary functions delegate to the shared
  primitives instead of restarting a `GraphemeIterator` at byte 0.
- `helixEngine.zig`:
  - `normalizeInPlace` precomputes each selection's range once and sorts on the
    integer range keys (mirroring Helix's `sort_unstable_by_key(Range::from)`),
    instead of two `getOffsetAt` calls per comparison.
  - `modelValue()`/`modelLength()` use native model text/length, and
    `TextReader` materializes native text for non-LF models, so CRLF ranges
    share one offset basis with `getOffsetAt`/`getPositionAt`.
  - `copySelection` remembers the primary selection across normalization, so
    repeated `C` keeps advancing the primary copy (previously the sorted first
    line was treated as primary).
- `src/vs/base/common/strings.zig`: ports `nextCharLength`, `prevCharLength`,
  `getCharContainingOffset`, `charCount` with byte offsets.
- `cursorMoveOperations.zig`: left/right movement uses the shared grapheme
  lengths instead of code-point byte lengths, matching upstream movement by
  whole clusters.

## Method

Apple M1 Pro, macOS 26.6, Zig 0.17.1, default Debug binary (`zig build exe`).
The end-to-end numbers come from a PTY driver: a 700-line ASCII file
(`line 0000 alpha beta gamma delta epsilon zeta eta theta`, 56 B/line), Helix
enabled, terminal 140×40. `C` keys are written as one burst; a frame is the
`CSI ?2026l` end marker. The in-process numbers come from
`zig build bench-open -Dbench-filter="benchmark: helix"`. Microbenchmarks are
ReleaseFast scratch programs over 600 ASCII lines / 1 MB single-line ASCII; they
are diagnostic, not assertions.

## End-to-end `C` bursts (Debug, 700-line file)

| Run | Before | After |
| --- | ---: | ---: |
| 200 `C` presses → 201 selections | 13.06 s | 0.837 s |
| 500 `C` presses → 501 selections (one burst) | not measured (old cost is quadratic) | 2.603 s |

The remaining per-key cost grows with the selection count because each press
must normalize/project/apply O(n) selections; it is no longer proportional to
the document size.

## CPU profile

Before (`sample`, 200-press burst): 4,613 of 4,808 main-thread samples in
`HelixEngine.handleKey`, 4,375 (~95%) in `copySelection`'s grapheme scans
(1,075 `prevGraphemeBoundary`, 1,118 `putCursor`→`nextGraphemeBoundary`, 2,182
`ensureInvariants`/`isGraphemeBoundary`).

After (500-press burst, 8 s sample): no grapheme-boundary function among the
top stacks. The top active samples were:
`PieceTreeBase.positionInBuffer` 191, `getOffsetAt` 84,
`currentLineHighlight.readFromSelections` 64, `getAccumulatedValue` 48,
`getPositionAt` 41, `normalizeInPlace.lessThan` 20, `Range.from` 16,
`TextReader.lineAt` 16. The rest is allocator/extension-host background noise.

## Microbenchmarks (ReleaseFast, scratch)

600 ASCII lines, simulated `C` press with 500 selections (five boundary calls
per selection):

| Implementation | Per press |
| --- | ---: |
| Original (from byte 0) | 235,222 µs |
| Line-start scan (earlier idea) | 18 µs |
| Cluster-local walk | 8 µs |

1 MB single-line ASCII, `prevBoundary` near the end:

| Offset | Original | Line-start scan | Cluster-local |
| ---: | ---: | ---: | ---: |
| 10,000 | 66 µs | 69 µs | 4 ns |
| 500,000 | 3.30 ms | 3.44 ms | 4 ns |
| 999,999 | 6.58 ms | 6.89 ms | 4 ns |

The nanosecond figures are microbenchmark-only (LLVM may hoist some of the
constant work); the complexity difference is the result that matters and was
confirmed end-to-end.

## In-process benchmark (`bench-open`, Debug)

| Case | Time |
| --- | ---: |
| 256 `C` presses → 257 selections | 372.1 ms |
| `%s/line`, 300 LF lines → 300 selections | 264.4 ms |
| `%s/line`, 300 CRLF lines → 300 selections | 253.9 ms |
| `%` + Alt+s, 300 LF lines → 300 selections | 1.66 ms |
| 2,000 boundary queries on a 1 MB single-line text | 40 µs |

## CRLF offset basis fixed

While adding CRLF engine tests, the pre-existing offset-basis mismatch surfaced:
the engine's flat text and `TextReader.len` used LF-normalized offsets, while
`selectionRange`/`selectionFromRange`/`modelLength` used native model offsets.
On a 300-line CRLF file, `%s/line` produced 295 selections instead of 300: the
last selections mapped past the LF flat length, were clamped and merged (the
CRLF file is 300 bytes longer). The engine now uses native offsets throughout:

- `modelValue()`/`modelLength()` read the native text/length
  (`getValue(null)`/`getValueLength(null)`), preserving CRLF.
- `TextReader` materializes native text for non-LF models instead of the LF
  snapshot.
- `splitSelectionsOnNewlines` excludes the `\r` of a CRLF line ending from each
  piece, matching Helix's `split_on_newline`.
- The test harness reads native text, so offsets and text agree.

Verified: CRLF `C` reaches 257 selections on 300 lines, CRLF select-regex and
Alt+s both produce 300 selections, the differential raw-vs-reader test runs on
native text, and CRLF linewise delete/insert/join smoke tests keep `\r\n`.
Mixed/lone-`\r` line endings are not separately exercised.

## Follow-ups

- `applyEditBatch` still rescans `output` from byte 0 per edit via
  `finalPosition` (`helixEngine.zig:1040-1110`); relevant for multi-cursor
  d/c/p/indent/surround.
- `currentLineHighlight.readFromSelections` appears with many selections; it is
  an editor view O(selections) cost, separate from grapheme scanning.
- `cursorColumns.visibleColumnFromColumn` still scans from the line start to
  compute the visible-width prefix, matching upstream. On a 1 MB line this can
  be O(column); a per-line width-prefix cache would be a separate measured
  change.
- Mixed/lone-CR line endings (as opposed to uniform CRLF) are not separately
  exercised; the model reports a preferred EOL and the engine's text scans look
  for `\n`.
