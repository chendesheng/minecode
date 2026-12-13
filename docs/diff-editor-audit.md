# Diff editor port audit

The [VS Code 1.147.0 widget](../vscode/src/vs/editor/browser/widget/diffEditor)
at `e31c2e52f563620846caab877103f630ea361b9c` is the reference for the
[Zig widget](../src/vs/editor/browser/widget/diffEditor). Each of its 24
TypeScript files has a Zig counterpart. Both CSS files now have sibling
style modules. File coverage alone does not establish behavior.

## Why scrolling could unfold a file

The multi-diff item owns the comparison and tracked unchanged regions.
Scrolling a file out of view can detach its two code editors. When the
file returns, loading the comparison used to move the modified cursor to
the first change. Restoring a saved cursor could then cause a second move.
The first paint also replays view events, which the disclosure feature
used to interpret as a new cursor position.

VS Code separates these transitions. [Binding the model](../vscode/src/vs/editor/browser/widget/diffEditor/diffEditorWidget.ts#L578)
does not request navigation. [The cursor listeners](../vscode/src/vs/editor/browser/widget/diffEditor/features/hideUnchangedRegionsFeature.ts#L73)
respond to actual model position changes, skip content flushes, and reveal
both ends of each selection from the closer side. The Zig widget now
follows those transitions. An ordinary comparison without a saved view
requests the first change explicitly. Multi-diff file navigation requests
the first or last change explicitly.

For a file with lines 1–16 folded and a change on line 20, a restored
cursor at the initial position (1, 1) leaves all 16 lines folded. A move
to line 4 reveals lines 1–4. A move to line 20 leaves the fold intact.
The [multi-diff regression](../src/vs/editor/test/browser/widget/multiDiffEditorWidget.test.zig)
checks all three cases before and after painting a recycled editor.
The [installed-app case](../scripts/e2e/cases/multi-diff-folding.e2e)
uses eight tracked files, clicks the real controls and scrolls to the
last file and back.

## Folder review

| Upstream owners | Checked behavior and changes |
| --- | --- |
| `diffEditorWidget`, `diffEditorViewModel`, `diffEditorOptions` | Attach and detach, explicit navigation, pending computation, layout, and visibility transfer. A computed empty region list means that all lines were visible. Tracked ranges and mappings publish together even when the item is offscreen. |
| `features/hideUnchangedRegionsFeature`, `style.css` | A normal count label expands on double-click. Show all expands on one click. Compact disclosures keep a keyboard target. The two drag handles use the region's reveal count and lower scroll anchor. |
| `components/diffEditorEditors`, `components/diffEditorViewZones/diffEditorViewZones` | The pair reports the greater content height and combined content width plus the overview lanes. A window task coalesces foreign zone, wrapping and line-height changes. Detachment cancels it. |
| `components/accessibleDiffViewer` and its CSS | Recomputing groups keeps the row index and reselects the group from the modified cursor. Visibility forced by a setting is independent of opening the viewer explicitly. The review rows have separate line numbers, a marker and a close action. |
| `features/movedBlocksLinesFeature`, `components/diffEditorDecorations` | The effective side-by-side option controls move detection. Replaying the view leaves Compare active. Real cursor changes and deferred focus drive the active move. |
| `commands`, `diffEditor.contribution`, `registrations.contribution` | Traced action registration and lookup through to the editor. Toggle commands update the defining settings scope. Revert at the cursor requires modified text focus. |
| `features/gutterFeature`, `features/revertButtonsFeature`, `utils/editorGutter` | Checked selection and hunk mappings, menu context, glyph priority and undoable toolbar edits separately from cursor Revert. |
| `components/diffEditorViewZones/{copySelection,inlineDiffDeletedCodeMargin,renderLines}` | Checked the deleted-line view, copy selection and margin actions. Terminal pointer capture and the shared line renderer supply input and paint. |
| `components/diffEditorSash`, `features/overviewRulerFeature` | Checked split constraints, double-click reset, scroll geometry and capture. The terminal reserves one cell per overview lane. |
| `embeddedDiffEditorWidget`, `delegatingEditorImpl`, `utils`, `diffProviderFactoryService` | Checked parent overrides, delegation, position translation and the snapshot worker. The worker receives the effective move setting while the editor retains the configured option across resizes. |

## Remaining differences

The terminal uses integer cell geometry, one-row disclosures, glyph
connectors and a window of review rows. The extra `diffEditorChromeSurface`
module supplies the retained terminal nodes. [Terminal UI](terminal-ui.md)
and the [style registry](css.md) describe these substitutions.

Portable gaps remain. The delegation adapter exposes the target editor
through a narrower interface than VS Code's complete `IEditor` forwarding
surface. Some helpers in `utils.ts` are implemented directly by their
callers. The provider uses immutable text snapshots and a content-keyed
cache and lacks the custom provider change subscription. Screen-reader
mode and accessibility audio cues are not wired into the diff widget.
The port still uses the built-in advanced algorithm for the external
and WebAssembly options.
