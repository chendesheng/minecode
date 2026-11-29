# Editor mouse and sticky-scroll reveal audit

Specification: VS Code 1.147.0, pinned at
`e31c2e52f563620846caab877103f630ea361b9c`. Paths below are relative to
`vscode/src/vs/editor/`. This audit is of the click, selection, reveal and
layout paths involved in the reported scrollbar jumps; it is not a claim
that every feature in the corresponding upstream files is implemented.

## Findings and corrected ownership

| Upstream owner | Finding in the terminal port | Corrected path |
| --- | --- | --- |
| `browser/controller/mouseHandler.ts`, `browser/coreCommands.ts` (`BaseMoveToCommand`), `common/cursor/cursorMoveCommands.ts` (`moveTo`) | The terminal mouse handler selected using a model coordinate alone. A wrap boundary has two valid view positions, so the reconstruction could move the cursor to the following view line. | The native hit test retains the view position. `CursorMoveCommands.moveTo` validates it against the model position and moves the existing view cursor state. Simple click, shift-click and drag all use this path. |
| `common/viewModel/viewModelImpl.ts` (`revealAllCursors`), `common/cursor/cursor.ts` (`revealAll`) | The terminal pointer command called an imperative cursor-visibility helper instead of emitting the view reveal request. | A changed mouse cursor emits the single-position `ViewRevealRangeRequest` with source `mouse`, minimal reveal, Simple vertical strategy and smooth scroll type. |
| `browser/viewParts/viewLines/viewLines.ts` (`onRevealRangeRequest`, `_computeScrollTopToRevealRange`, `_computeMinimumScrolling`) | The portable padding and minimum-scroll policy was absent from the retained view part. | The view part consumes the request, computes the padded reveal box, validates its target through the layout, and sets the scroll position. The default mouse/minimal policy adds no vertical padding; an API reveal includes configured surrounding/sticky lines. |
| `browser/config/editorConfiguration.ts` (`observeContainer`, `_recomputeOptions`), `common/viewModel/viewModelImpl.ts` (`_onConfigurationChanged`, `StableViewport`) | The code editor's layout and gutter/wrapping setters always revealed the primary caret, even when it was intentionally off-screen or dimensions were unchanged. | An unchanged viewport is a no-op. Geometry-changing configuration captures the model position at the top of the viewport, applies the layout and recovers that position via the ported `StableViewport` contract. |
| `contrib/stickyScroll/browser/stickyScrollController.ts` (`_registerMouseListeners`, `_reveaInEditor`), `stickyScrollWidget.ts` (`getLineIndexFromChildDomNode`) | Navigation happened on mouse-down, the target index was recomputed from a mutable row coordinate, and setting the cursor was used as a substitute for the explicit padded reveal. | The rendered widget row carries its sticky index; the controller owns the completed-click navigation branches. The host emits the API reveal before setting the selection and restoring editor focus; shift-click uses the centered-if-outside strategy. |

## Reproduction

- With an active nested sticky header, navigate to the inner scope while its
  original line is covered by the outer pinned scope. Before the fix the
  target cursor row was still within the overlay. A terminal PTY comparison
  reproduced this with model line 14: before the fix the caret was hidden;
  afterwards it was visible on terminal row 7. Clicking body line 16 then
  left the visible text rows and scrollbar unchanged.
- With the caret on model line 1 and the viewport on line 9, repeat layout
  using the same dimensions. Before the fix the scroll offset changed from
  8 to 0 before a subsequent click could resolve its target.
- In a wrapped document, click the trailing blank area of the last visible
  wrapped row. Before the fix the clicked view line was 4 but the cursor
  moved to view line 5, outside the visible range, triggering a vertical
  reveal. The model position alone does not distinguish the two rows. In a
  100-column PTY both binaries selected model line 1, column 1021. Before
  the fix the first text row changed from word00000 to word00006 and the
  caret jumped to the next view row start; after the fix the first text row
  and viewport stayed unchanged, with the caret at the clicked cell.
- With horizontal scroll offset 10, click the visible left text cell. The
  old reveal helper added a one-cell margin and scrolled left to 9. The
  minimal mouse reveal now omits the margin.

The regressions are in
`src/vs/editor/contrib/stickyScroll/test/browser/stickyScroll.test.zig`
and `src/tui/editorView.zig`. They exercise the normal terminal pointer
dispatch, including mouse release, mounted surfaces, repeated layout and
scroll offset preservation.

## Follow-up: the actual Helix pointer-reset regression

The user's trace from `host/build.js`, word wrap enabled, showed the viewport
moving from scrollTop 112 to 0 **before** the mouse target was classified.
The legacy `ensureCursorVisible` call revealed the old caret on line 1, so
what had been a sticky header on line 81 became ordinary line-one text.
The same pre-hit-test jump occurred for an ordinary body click.

The application resets the active modal key handler on mouse-down.
Helix's `syncStoreFromEditorIfNeeded` reprojected an already-applied external
selection through `ITextEditor.setSelections`. The terminal
`Editor.setSelections` incorrectly called `ensureCursorVisible`, unlike
upstream `CodeEditorWidget.setSelections` and
`MainThreadTextEditor.setSelections`. The setter now only updates selection
state; explicit keyboard actions and show-document/outline navigation own
their reveal. Helix adopts the existing displayed selection in its local
selection store without writing it back on pointer reset.

A focused Helix test failed before the fix (scrollTop 8 became 3);
the application integration test opens wrapped `host/build.js`, resets the
actual Helix key handler and verifies sticky line 81 navigation plus a body
click with unchanged scroll. A terminal PTY reproduction using a
92-column, 53-row screen confirmed the old binary selected line 1 and then
line 5 after scrolling again; the fixed binary selected line 81 and then
the clicked visible line 88, retaining scrollTop 109 for the body click.
The user's subsequent live retest at viewport 60x49 confirmed repeated
sticky clicks reached line 81 (scrollTop 112 -> 105) and body clicks left
scrollTop unchanged. The temporary diagnostic trace was removed after
that confirmation.

## Expanded port

The following portable paths have now been expanded beyond the original bug
fix, against the same pinned upstream source:

- The native pointer and extension-facing mouse event paths share
  `MouseTargetFactory` classification. The target includes exact view and
  model coordinates, injected-text information and end-of-document positions.
  `MouseDownState` and `ViewController.dispatchMouse` choose move, extend,
  word, line, document and multicursor navigation; the typed
  `coreCommands.zig` adapter invokes cursor operations and emits their
  state/reveal events. Folded-line cursor motion skips hidden model ranges.
- `ViewLines` owns the deferred horizontal range/selection reveal, its
  cancellation on external scrolling, the minimum scroll computation and
  maximum rendered line width. Multiline range reveal resets horizontal scroll.
- Sticky Scroll owns retained rendered rows, updates only the changed suffix
  or invalidated rows, and reuses its overlay root. The controller invalidates
  rendered rows on model, token, line mapping, theme and configuration events.
  Text clicks use the rendered span's position when available; the line-start
  fallback is explicit. The overlay registration is disposed with its owner.

## Terminal adaptations and remaining portable gaps

The terminal uses one-cell rows, cell-column hit testing, UTF-8 model offsets,
and immediate scroll targets rather than browser pixels, UTF-16 offsets and
smooth animation. Horizontal padding converts CSS pixel values to nominal
8-pixel cells (30px left = 4 cells, default 15px right = 2 cells).
Mouse reports lack browser click detail, a distinct Meta/Command modifier,
and standalone modifier key-up; click
counts are derived from time and position, and shift-preview cleanup uses
pointer events. These adaptations must not change model/view coordinate
identity, configuration recovery, event order or reveal policy.

Despite the expanded paths, this is **not a complete port of every method in
the upstream files**. Remaining portable work includes:

- `mouseHandler.ts`: pointer capture across editor boundaries, scheduled
  drag autoscroll, drag-and-drop, and full view-zone selection policy.
- `mouseTarget.ts`: remaining target metadata and outside-editor hit testing.
- `coreCommands.ts`: non-pointer core commands and upstream registration
  of navigation commands; the pointer adapter currently uses a typed sink.
- `viewLines.ts`, `viewModelImpl.ts`, `codeEditorWidget.ts`: all editor
  reveal callers must use the same view-event pipeline; legacy keyboard and
  direct range-reveal helpers still exist. Remaining methods beyond this
  audit are not certified as literal ports.
- `stickyScrollController.ts`, `stickyScrollWidget.ts`: definition-link
  gesture, cancellable provider lookup and underline, context menu, and
  remaining focus/listener behavior.

The original regression tests and the expanded pointer, horizontal reveal,
folded-movement and retained-row tests cover the paths described above; they
do not establish complete file-level parity.
