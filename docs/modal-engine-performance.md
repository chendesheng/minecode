# Native modal engine allocation profile (2026-11-29)

The native Helix and Vim engines share the editor model, cursor and undo
services. This profile measures command handling through the actual
`ITextEditor` adapter, including editor allocations, without terminal painting
or workbench startup.

## Reproduce

```sh
zig build bench-open -Doptimize=ReleaseFast -Dbench-filter='benchmark: modal engine allocations'
```

The benchmark warms the engine and then measures 100 commands each of
`lh`, `jk` and `wb` (50 repetitions per pair) on otherwise identical LF
documents of 20 and 2,000 lines. It reports allocation requests, requested
bytes, successful realloc growth, elapsed time and live allocation change.
It uses the existing application-style allocation counter; allocations made
directly by native libraries and internal arena suballocations are not counted.
Timings are diagnostic, not a CI gate.

## Allocation sources and changes

- Helix formerly flattened the model for horizontal, vertical and word
  motions, then flattened it again to normalize the result and again to
  determine the block cursor for scrolloff. Motion cost therefore grew with
  the document size even when the cursor stayed near the top.
- The shared native-modal `TextReader` borrows individual piece-tree lines for
  LF documents. It is scoped to a synchronous, read-only command; it has no
  persistent cache or event subscription. A line ending is exposed as a
  synthetic LF byte. Helix grapheme operations need only the affected line
  because LF introduces a grapheme break. Multi-selection normalization
  sorts and compacts the owned selection array in place.
- Vim word and change-word motions use the same reader. Horizontal motion
  and line-end helpers borrow the existing line rather than requesting
  an owned copy.
- Primary-only selection reads use the editor's `getSelection` contract,
  and full-selection snapshots allocate directly in the caller's allocator
  instead of allocating in the editor and copying at the extension boundary.

CRLF models use the same native offset basis as LF models: `TextReader`
materializes the native document text (real CRLF line endings) for non-LF
models, matching `TextModel.getOffsetAt`/`getPositionAt` and Helix's rope
offsets. The cluster-local boundary queries treat CRLF as one grapheme cluster,
and CRLF multi-cursor tests cover `C`, select-regex, Alt+s and edits.
Other commands that genuinely need whole-document text (including some search
and text-object operations), edit batches, and downstream cursor/view-model
allocation costs are outside this motion-focused pass.

## Grapheme boundary queries (2026-12-11)

Helix selection normalization and `C` were dominated by `prev/next_grapheme_boundary`
queries that restarted a grapheme iterator at byte 0. The boundary functions now
walk only the cluster around the requested UTF-8 byte offset (ASCII O(1)),
matching VS Code's offset-started `GraphemeIterator` and helix-core's rope
cursor, and `normalizeInPlace` sorts cached range keys instead of converting
through the model per comparison. `C` with 200 presses on a 700-line file drops
from 13.06 s to 0.837 s in the Debug build; the full profile, microbenchmarks,
and the now-native CRLF offsets are in
[perf/2026-12-11/README.md](perf/2026-12-11/README.md).

## Position-native Helix selections and 1,000-cursor bottlenecks (2026-12-13)

At 1,000 cursors, residual latency came from bouncing selections between
`(line, col)` and byte offsets repeatedly per keystroke plus five super-linear
hotspots (`currentLineHighlight.readFromSelections` O(N²), `applyEditBatch`
`finalPosition` O(N × file_size), `helixSelection.mapOffset` O(N²),
`commandRunner.mapPosition` O(N²), and per-match regex recompilation in
`%s`/`%S`/`K`/`Alt-K`), alongside duplicate cursor validation in
`CursorsController.setSelections`. Helix grapheme/invariant/normalization/
projection primitives now operate directly in `(line, col)` coordinates with
an ASCII fast path (`!model.mightContainNonBasicASCII()`), batch offset mapping
uses a binary-searched prefix-shift index (`OffsetMapper`), `applyEditBatch`
computes post-edit positions in one O(N) delta pass, regex commands compile
`SearchData` once, and `Editor.executeReplaceCommandsFor` marks its batch
`_isTracked = true` (matching upstream `cursor.ts`) so typing at ≥1,000 cursors
is not collapsed by `PieceTreeTextBuffer._reduceOperations`. In ReleaseFast at
1,000 cursors, `%s/line` drops from 35.9 ms to 1.47 ms (24×), motions (`lh`/
`jk`/`wb`) run in ~0.26–0.29 ms/key, normal edits (`>`/`r`/`d`) take 2.2–5.4 ms,
and `l + refresh + paint` runs in 0.48 ms/frame. Full measurements are in
[perf/2026-12-13/README.md](perf/2026-12-13/README.md).

## Matched results

Apple Silicon macOS, Zig 0.17.0, ReleaseFast, system Oniguruma (the vendored
submodule was not initialized in this worktree). Seven alternating direct
runs of the baseline and final benchmark binaries; time is the median in
microseconds per 100 commands. Allocation requests and bytes were identical
across repeats.

| 2,000-line workload | Allocations before → after | Requested bytes before → after | Time before → after (µs) |
| --- | ---: | ---: | ---: |
| Helix horizontal | 1,900 → 900 | 29,703,400 → 116,800 | 2,759 → 92 |
| Helix vertical | 2,100 → 1,100 | 29,712,700 → 126,100 | 3,312 → 454 |
| Helix word | 1,900 → 900 | 29,703,400 → 116,800 | 3,076 → 711 |
| Vim horizontal | 950 → 800 | 117,150 → 110,400 | 53 → 49 |
| Vim vertical | 1,900 → 1,900 | 242,800 → 242,800 | 1,319 → 1,225 |
| Vim word | 900 → 800 | 9,953,400 → 110,400 | 1,654 → 817 |

| 20-line workload | Requested bytes before → after | Time before → after (µs) |
| --- | ---: | ---: |
| Helix horizontal | 626,800 → 116,800 | 772 → 76 |
| Helix vertical | 636,100 → 126,100 | 1,265 → 429 |
| Helix word | 626,800 → 116,800 | 1,349 → 690 |
| Vim horizontal | 117,150 → 110,400 | 48 → 45 |
| Vim vertical | 242,800 → 242,800 | 1,169 → 1,284 |
| Vim word | 261,200 → 110,400 | 939 → 806 |

The measured motion workloads no longer allocate more bytes merely because
the document has 100 times as many lines. Vim vertical motion still delegates
to the editor cursor implementation, so its allocation count is unchanged.
All measured scenarios returned to their initial live allocation count;
disposing each harness also returned live allocated bytes to zero.
