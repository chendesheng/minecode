# View fidelity audit

Status: work in progress.

Upstream: VS Code **1.147.0**, `vscode/` at `e31c2e52f563620846caab877103f630ea361b9c`.
Local: `src/` and `ui/` of this repository.

This document is the audit ledger for the view plan. Every rendered view gets
one row. A row is closed only when it has a verdict, evidence (`file:line`), the
fix (or the documented terminal exception), and the tests that cover it.

## Verdicts

| Verdict | Meaning |
|---------|---------|
| **F** | Faithful port/adaptation: upstream structure, options, theme and behavior are preserved; only the terminal paint/input boundary differs. |
| **T** | Terminal adaptation: the view intentionally differs because a cell grid cannot express the browser behavior; the exact limitation is documented in the file header, `docs/design.md` and `docs/terminal-ui.md`. |
| **P** | Partial: the upstream model/controller exists, but parts of the view logic, controls, options, theme, or tests are missing. |
| **A** | Ad-hoc: the view is a terminal-only painter without the upstream control/view-part structure. Fix required. |
| **M** | Missing: upstream has the view, this repository has no implementation. Decide implement-or-document. |

## Audit procedure

For each row:

1. Read the local Zig file(s), the upstream `.ts` file(s) and the upstream test.
2. Compare structure (Part/ViewPart/widget lifecycle, model -> view -> controller,
   events), view logic (ordering, decoration classes, options, hit testing,
   clipping), theme ids, interaction (keyboard/mouse/focus/hover/drag/context
   menu) and tests.
3. Record the verdict and evidence here.
4. Fix if needed; keep upstream names/structure and put terminal substitutions
   only at the paint/input boundary.
5. Add or port tests.
6. Update the file header, `docs/design.md` and `docs/terminal-ui.md` for any
   remaining terminal exception.
7. Run `zig build`, the focused tests, `zig fmt` and `git diff --check`.

## Group 1 — views named in the request

| View | Local | Upstream | Verdict | Evidence / next action |
|------|-------|----------|---------|------------------------|
| Find & replace overlay | `vs/editor/contrib/find/browser/findWidget.zig`, `findController.zig`, `findModel.zig`, `findDecorations.zig` | `editor/contrib/find/browser/findWidget.ts`, `findController.ts`, `findModel.ts`, `findDecorations.ts` | **P** | Controller/model/state/decorations are ported and tested (`findController.test.zig`). The terminal bar now has the upstream control set (replace toggle, previous, next, close, match count, Aa/ab/.*/Sel, preserve-case, replace-one, replace-all), hit tests and a host-resolved `Theme` bundle (`editorWidget.*`, `input.*`, `inputOption.*`). `editor.find.findOnType`, `closeOnResult`, `loop` and
`seedSearchStringFromSelection` (never/always/selection) and
`autoFindInSelection` (never/always/multiline) and
`editor.find.history`/`replaceHistory` enablement are honored. The terminal find view zone reserves the bar's 1-2 rows above line 1 when `editor.find.addExtraSpaceOnTop` is enabled; text, cursor and hit testing shift below it. The inset is applied while line 1 is at the top and released when the editor scrolls; unlike the browser zone it does not add scrollable space above line 1. Documented terminal omissions: no focusable buttons, browser accessibility tree or macOS shared find clipboard. The browser sash is replaced by a draggable terminal sash. Find- and replace-input history is navigated with Up/Down. New control/theme/view-zone tests in `findController.test.zig`. |
| Gutter / margin | `vs/editor/browser/viewParts/margin/margin.zig`, `lineNumbers/`, `glyphMargin/`, `linesDecorations/`, `marginDecorations/`, folding decorations | `editor/browser/viewParts/margin/`, `lineNumbers/`, `glyphMargin/`, `linesDecorations/`, `marginDecorations/`, `editor/contrib/folding/browser/` | **P** | Line-number and quick-diff data are ported and painted; the terminal `Theme` bundle resolves `editorLineNumber.foreground/activeForeground`, `editorGutter.foldingControlForeground`, `editorGutter.{added,modified,deleted}Background`, and the active line number is detected. Gutter widths follow the computed `lineNumbers`, `lineNumbersMinChars`, `folding`/`showFoldingControls` and `lineDecorationsWidth` values, but those settings are not mapped by `terminalEditorConfiguration.zig`; the dimmed/relative line-number flags and gutter background also remain unpainted (R6). The glyph-margin host paints themed glyphs in up to three compacted lanes, maps the known glyph classes to `●`/`▲`, reports `.gutter_glyph_margin` hit targets, reserves lanes only while a glyph decoration exists, and renders `glyphMarginHoverMessage` as a one-line content-widget tooltip. Both current-line overlays are ported: `renderLineHighlight: gutter|all` paints the gutter row background, with a regression test. `marginClassName` decorations are wired through `MarginViewLineDecorationsOverlay`; the known diff/edit classes tint the gutter row. `linesDecorationsClassName` maps `insert-sign`, `delete-sign`, `comment-range-glyph` and `first-line` to marker-cell glyphs; the marker cell is now reserved automatically while such a decoration exists and released when it disappears. `renderLineHighlightOnlyWhenFocus` follows the workbench focus forwarded to `View.setFocused`, and glyph hover messages render as a one-line content-widget tooltip. Unknown decoration classes remain invisible like classes without CSS. |
| Status bar | `vs/workbench/browser/parts/statusbar/statusbarPart.zig`, `statusbarModel.zig`, `statusbarItem.zig`, `statusbarActions.zig` | `workbench/browser/parts/statusbar/statusbarPart.ts`, `statusbarModel.ts`, `statusbarItem.ts`, `statusbarActions.ts` | **T** | Model/part/item split, ordering, compact flags, focus and hit testing are ported. Item kinds now resolve `statusBarItem.{prominent,warning,error,remote,offline}{Background,Foreground,HoverBackground,HoverForeground}` and `statusBarItem.hoverBackground` through a terminal `Theme`. Compact-group hover lights the referenced entry through `statusBarItem.compactHoverBackground`, the extra flex gap was removed, and a right-click opens a native menu for bar and entry visibility and extension management. Escape now dismisses the hover tooltip while the status bar is focused; tooltip pinning and the browser's non-action context-menu parts remain documented terminal omissions. |
| Tab bar / title control | `vs/workbench/browser/parts/editor/multiEditorTabsControl.zig`, `editorGroupView.zig`, tab sections of `workbench/browser/workbench.zig` | `workbench/browser/parts/editor/editorTabsControl.ts`, `singleEditorTabsControl.ts`, `multiEditorTabsControl.ts`, `editorTitleControl.ts` | **T** | Right-click opens a terminal context menu (Close, Close Others, Close to the Right, Close Saved, Close All, Pin/Unpin, Split Right/Down) instead of closing or activating a tab; hover foreground/background, `tab.border`, `tab.lastPinnedBorder` and the cell-border active top stroke are themed and tested. Duplicate labels now append a dimmed directory description and `workbench.editor.labelFormat` (default/short/medium/long) is read. Clicking the leading ellipsis opens an anchored menu of the clipped tabs, `workbench.editor.tabCloseButton` supports off/left/right, `workbench.editor.tabSizing` supports fit/shrink/fixed, and `workbench.editor.showTabs` none/single hides the row and reclaims its cells for content. The terminal uses one retained strip instead of the browser `EditorTabsControl` class hierarchy; `showTabs`, `tabSizing`, `tabCloseButton`, labels, hover/borders, context actions and clickable overflow share that strip. The browser tab action toolbar and the separate pinned-tabs row (`pinnedTabsOnSeparateRow`) are omitted as terminal layout adaptations. |
| Breadcrumbs | `vs/workbench/browser/parts/editor/breadcrumbsControl.zig`, `breadcrumbsModel.zig`, `breadcrumbsPicker.zig`, `breadcrumbs.zig`, `vs/base/browser/ui/breadcrumbs/breadcrumbsWidget.zig` | `workbench/browser/parts/editor/breadcrumbsControl.ts`, `breadcrumbsModel.ts`, `breadcrumbsPicker.ts`, `breadcrumbs.ts`, `base/browser/ui/breadcrumbs/breadcrumbsWidget.ts` | **T** | Inactive groups now keep one persistent breadcrumb control (no per-frame outline rebuild); widget hits respect `enabled`, hover only applies when not focused/selected, `focused.selected` uses `breadcrumb.activeSelectionForeground`, and separators inherit `breadcrumb.foreground`. Also fixed the split path leaving a group without an active tab, the workspace-root inclusion rule, and the picker's leading `..` parent entry. The widget exposes `onDidSelectItem`/`onDidFocusItem`/`onDidChangeFocus` and the control fires them. Files under `$HOME` outside the workspace get a `~` root segment (upstream per-component labels are collapsed). The browser editor-type dropdown, breadcrumb drag-and-drop and the outline sibling pick list have no terminal cell equivalent; the terminal reveals outline elements directly and uses the quick pick for directories. |

## Group 2 — remaining editor views and widgets

The paint-boundary audit in Group 2a refines several verdicts below: a view
can be a valid terminal adaptation and still leave a portable option, theme,
cursor-state or widget-chrome behavior unported. The R-findings in Group 2a
carry the exact gaps and evidence.

| View | Local | Upstream | Verdict | Evidence / next action |
|------|-------|----------|---------|------------------------|
| View orchestrator | `vs/editor/browser/view.zig`, `view/viewPart.zig`, `viewLayer.zig`, `viewOverlays.zig`, `renderingContext.zig` | `editor/browser/view.ts`, `view/*.ts` | **P** | Ported `View`/`ViewPart`/content-overlay lifecycle, event fan-out, focus, render scheduling and the accumulated render path. Tests cover part registration, configuration/focus fan-out, line widths/offsets, render scheduling and the `ViewFocusChanged` event. The terminal frame driver substitutes for the browser animation frame only. The paint-boundary audit records the non-registered part and merged-stage gaps in R2 (Group 2a). |
| View lines / whitespace / word wrap | `vs/editor/browser/viewParts/viewLines/` | `editor/browser/viewParts/viewLines/` | **P** | `ViewLines`/line renderer keep the upstream view-line data and wrapping/whitespace decisions; the cell grid replaces DOM line nodes and subpixel geometry. Control characters are only partly handled, and the faux-indent/overflow gaps are recorded in R3. Wrapped-line/whitespace behavior is covered by the view-line tests. |
| Current line highlight | `vs/editor/browser/viewParts/currentLineHighlight/` | same | **P** | Both content and margin overlays are registered; `renderLineHighlight` (`line`/`gutter`/`all`/`none`), empty-selection, wrapped-line and focus-only rules are ported, and the theme resolves `editor.lineHighlightBackground`. Covered by overlay + View tests (`892f580`, `f04dff1`). The inactive-line and border theme ids are missing (R4, Group 2a). |
| Indent guides | `vs/editor/browser/viewParts/indentGuides/` | same | **P** | Vertical bracket-pair guides, nesting levels, active scope and theme pools are ported through `guidesTextModelPart`; horizontal bracket-guide segments are not painted because a cell row cannot carry browser HTML overlays. The omission is documented in the file header. The `editor.guides.*` settings are hardcoded (R6, Group 2a); the ruler byte/cell bug is recorded in R10. |
| Selections | `vs/editor/browser/viewParts/selections/` | same | **P** | Multi-selection range/style computation, insets and focus rules are ported; the cell grid cannot paint rounded corners, so the inner/outer corner pieces collapse to rectangle ranges. Theme resolution and range tests are present. Inactive-selection and focused-state colors are missing (R4, Group 2a). |
| View cursors | `vs/editor/browser/viewParts/viewCursors/` | same | **P** | Plurality, primary/secondary styling and focus are ported; the terminal paints block cells and keeps the hardware cursor as the terminal boundary, with no browser IME/composition or subpixel caret. Covered by cursor tests. `visible`, `style` and blink are computed but not consumed (R5, Group 2a). |
| Decoration overlays | `vs/editor/browser/viewParts/decorations/` + `src/tui/editorView.zig` | `editor/browser/viewParts/decorations/decorations.ts` | **P** | Whole-line/range class lists, merge order and visible cell ranges are ported; find/word/bracket/diagnostic classes route through the terminal style map. `wordHighlightText` uses the wrong background id, and bracket-match foreground/border handling is wrong (E). `shouldFillLineOnLineBreak` is implemented by widening the range (`decorations.zig:282-284`) and covered by a test; it is not omitted. |
| Scrollbar | `vs/editor/browser/viewParts/editorScrollbar/editorScrollbar.zig` | `editor/browser/viewParts/editorScrollbar/editorScrollbar.ts` | **P** | The accepted 3-lane cell geometry replaces the pixel scrollbar; the thumb uses the exact fractional slider position and size quantized to half cells. Wheel and hit-target behavior are tested; the track jump and thumb drag (`beginDrag`/`dragTo`) have no direct test (V10). The thumb color is a hard-coded `[108,108,108]` (`editorScrollbar.zig:29,331`); `scrollbarSlider.*`, `editor.scrollbar.*` visibility/size/arrows and auto-hide are not wired (R7). Arrow buttons/rounded slider CSS are omitted as browser-only. |
| Overview ruler | `vs/editor/browser/viewParts/overviewRuler/decorationsOverviewRuler.zig` | `editor/browser/viewParts/overviewRuler/decorationsOverviewRuler.ts` | **P** | The upstream line-to-row projection, lane choice and z-index/group paint order are kept; the canvas collapses to one terminal column with two half-cells per row, half-block/quadrant marker glyphs and a one-half-cell minimum height. Lane, multi-line, half-edge, single-line, z-order, cursor and collapse tests pass. The caller uses default `Settings`, so `overviewRulerLanes`, `hideCursorInOverviewRuler`, the cursor theme colors and view-zone offsets are not applied (R7). |
| Content widgets | `vs/editor/browser/viewParts/contentWidgets/` | same | **P** | Registry, anchor-to-cell mapping, above/below placement, clamping, hit rectangles, insertion order and focus restore are ported. Below/above anchoring, clamping, multi-widget order and focus are covered by tests. `allowEditorOverflow` and the separate overflowing-content host are absent, so widgets always clamp inside the text area (R1). |
| Overlay widgets | `vs/editor/browser/viewParts/overlayWidgets/` | same | **P** | Corner preferences, size, insertion paint order, hit rectangles and focus restoration are ported; origin, top-right, bottom-right and top-center placement plus focus are covered by tests. `stackOrdinal` and the overflowing-overlay host are absent, and content widgets paint above overlays locally (R1). |
| Block decorations | `vs/editor/browser/viewParts/blockDecorations/blockDecorations.zig` | `editor/browser/viewParts/blockDecorations/blockDecorations.ts` | **P** | Ported in `113764e`; block ranges, padding, `blockIsAfterEnd`/`blockDoesNotCollapse`; terminal maps moved classes to one-cell borders. Covered by `block decorations:` tests and `View: block decorations paint a bordered range under the text`. The terminal paints the block under the text; upstream appends it after the line layer (R1, Group 2a). |
| Suggest widget | `vs/editor/contrib/suggest/browser/*` | `editor/contrib/suggest/browser/*` | **P** | Trigger/session model, windowed list, one-cell scrollbar, selection, mouse listeners, plain-text documentation and the `editorSuggestWidget.*`/`scrollbarSlider.*` theme are ported (20 tests); browser details/status chrome and accessibility panes are replaced by the terminal list/docs panes. The fixed 8-row cap, missing status bar/icons/match highlight and side-only details are recorded in R8 (Group 2a). |
| Hover widget | `vs/editor/contrib/hover/browser/*` | `editor/contrib/hover/browser/*` | **P** | Content-hover controller, scheduling, markdown rendering, the marker participant and the `editorHoverWidget.*`/`focusBorder`/scrollbar theme are ported; browser sticky/pin chrome and code-action links are terminal omissions; the status bar exists but lacks its theme/keybinding labels and the copy button. The 66%/25% caps are recorded in R8 (Group 2a). |
| Sticky scroll | `vs/editor/contrib/stickyScroll/browser/*` | `editor/contrib/stickyScroll/browser/*` | **P** | Candidate rebuild, folding, 25% cap, overlay focus and theme are ported; it paints as a top-left overlay instead of an upstream view zone. Missing border/shadow/peek colors and `stackOrdinal` are recorded in R8 (Group 2a). |
| Diff editor | `vs/editor/browser/widget/diffEditor/**`, `vs/workbench/browser/parts/editor/textDiffEditor.zig` | `editor/browser/widget/diffEditor/**`, `workbench/.../textDiffEditor.ts` | **P** | Both real resource models, retained ViewZones, worker/cache/event lifecycle, scoped actions, themed line/character overlays, layout-based gutters, inline/true-inline deleted text, disclosure/overview/moved-block features, accessible review, independent contributions, editable and serialized inputs. Fixed cells, typed CSS, glyphs and accessible keyboard traversal replace browser geometry, compositing and accessibility surfaces. The full render pass found missing pure-deletion revert arrows, no multi-diff scrollbar, unthemed unchanged-region/inline-gutter/toolbar/overview surfaces and one-cell/inverted chrome; see D1-D11. The [diff-view audit](diff-view-audit.md) is stale where it claims all 19 requirements are verified. |
| Snippet tab stops | decorations in `src/tui/editorView.zig` | `editor/contrib/snippet/browser/*` | **P** | Parser/session, placeholder groups, transforms, `snippet-placeholder`/`finish-snippet-placeholder` backgrounds and TUI Tab/Shift-Tab/Escape placeholder navigation are ported; the tabstop/final-tabstop border ids are not painted (E). The browser controller's remaining action/context-key plumbing and full upstream session tests are terminal command-layer omissions. |
| Rulers | `vs/editor/browser/viewParts/rulers/rulers.zig` | `editor/browser/viewParts/rulers/rulers.ts` | **P** | Configured `editor.rulers` columns are mapped to visible cell columns and painted as one-cell vertical guides through the view-line guide layer; the guide is skipped where a text glyph occupies the cell because a cell cannot show both. Per-ruler CSS color overrides are not parsed; `editorRuler.foreground` is used. The byte/cell occlusion bug is recorded in R10 (Group 2a). |
| Scroll decoration | `vs/editor/browser/viewParts/scrollDecoration/scrollDecoration.zig` + `src/tui/editorView.zig` | `editor/browser/viewParts/scrollDecoration/` | **P** | The shadow appears after the first view line scrolls away and tints the first text row with `scrollbar.shadow`; the terminal has no alpha/blur, so it is a solid one-row background instead of a CSS box shadow. Covered by a View test. `scrollbar.useShadows` is ignored (R7, Group 2a). |
| View zones | `vs/editor/browser/viewParts/viewZones/viewZones.zig` | `editor/browser/viewParts/viewZones/` | **P** | The ViewZones part is ported and live: model-to-view anchoring, hidden areas, content/margin delegates, node retention and `onDomNodeTop` (`viewZones.zig:1-5,321-395`; attached at `terminalViewHost.zig:283-284`; rendered at `view.zig:198`). It has no tests in its own file (indirect coverage exists through find/diff/workbench tests), and its content root is inserted after the line layer, unlike upstream, which appends zones at `view.ts:279` before `viewLines` at `:280` (R9). The old “absent” entry was stale. |
| Word wrap indicator | `vs/editor/browser/viewParts/wordWrapIndicator/wordWrapIndicator.zig` | `editor/browser/viewParts/wordWrapIndicator/wordWrapIndicator.ts` | **P** | The overlay data is ported and unit-tested, but no host instantiates it and `editor.wordWrapIndicator` is unmapped; the reserved wrapping column never paints the `↩` indicator (`wordWrapIndicator.zig:59-215`; `codeEditorWidgetTerminal.zig:3972`). |
| Inlay hints | `vs/editor/contrib/inlayHints/browser/*` | `editor/contrib/inlayHints/browser/*` | **P** | Injected-text decorations and hit testing are ported; the controller never applies `inlay-hint-link`, so command/location hints are not underlined, and cursor-line fixed lengths / the upstream decoration cap are absent (`inlayHintsController.zig:238-289`; `inlayHintsContribution.zig:31`; upstream `inlayHintsController.ts:627-700`). |
| Minimap | absent | `editor/browser/viewParts/minimap/` | **T** | Confirmed absent and documented as a terminal limitation (`docs/design.md`: no minimap/pixel lanes); a cell-grid thumbnail is not the upstream minimap and is intentionally omitted. |

## Group 2a — Editor render-boundary audit

Review-only pass over the editor paint surfaces: `src/tui/editorView.zig`,
`src/vs/editor/browser/widget/codeEditor/terminalViewHost.zig`,
`src/vs/editor/browser/viewParts/**` and the editor widget contributions.
Compared against the pinned upstream; no source changes and no build/test run
were made for this pass. The `ui/` library's own paint primitives are out of
scope; the audit checks how the editor drives them and where the resulting
paint differs from upstream. “Mechanism” separates `ui` DOM nodes, per-cell DOM
nodes, structured overlay data mapped to cell flags, and absent surfaces. A
surface is **T** only when the cell/DOM substitution is the limitation; a
missing option, theme id, event or portable structure is **P** even when the
rest of the surface is a valid terminal adaptation.

| Surface | Local mechanism | Upstream mechanism | Verdict | Differences / evidence |
|---------|----------------|--------------------|---------|------------------------|
| View / part lifecycle | `View` owns lines, four registered parts and eight content overlays; the host paints margin, scrollbar and widget parts through `renderDocumentParts` (`view.zig:196-246,362-404`; `terminalViewHost.zig:282-311`) | Every view part is registered and gets `onBeforeRender`/`prepareRender`/`render`/`onDidRender` (`view.ts:172-283,597-658`) | **P** | Margin, scrollbar, content widgets and overlay widgets are host structs rather than registered parts; `ViewCursors` is prepared manually (`terminalViewHost.zig:575-579`); `View.prepareRender` has no production caller and the three render stages are merged (`view.zig:362-404`); `viewOverlays.zig` is unused. |
| View lines | One retained `.view-line` `ui` node per line with styled text nodes (`viewLine.zig:410-681`; `viewLines.zig:627-653`) | One absolutely positioned `<span>` per rendered part plus innerHTML (`viewLineRenderer.ts:1064-1080`; `viewLines.css:76-81`) | **T** | Fixed cells replace spans and DOM measurement; there is no `dir` attribute, per-part width or `mtkfullwidth` span. The token/decoration/whitespace/wrapping decisions stay upstream-shaped; the line-renderer gaps are P (R3). |
| Line renderer | Flat `RenderedLine` parts with tab expansion, inline-decoration normalization and whitespace splitting (`viewLineRenderer.zig:305-412,418-461`) | HTML builder, `CharacterMapping` and a six-stage normalization pipeline (`viewLineRenderer.ts:382-548`) | **P** | `fauxIndentLength` is ignored, control characters are partial, `stopRenderingLineAfter` is forced off and RTL flags are inert; see R3. |
| View overlays | Each overlay registers directly on `View`; there is no content/margin overlay container (`terminalViewHost.zig:301-310`) | `ContentViewOverlays` and `MarginViewOverlays` own overlay DOM and the `.focused` class (`view.ts:218,227`; `viewOverlays.ts:111-268`) | **P** | `viewOverlays.zig` is not on the production path, so the container/focus lifecycle and overlay-line grouping are absent. |
| Gutter / margin | One retained absolute `ui` row per screen row; one merged gutter row paints highlight, glyphs, number, filler, fold and marker (`margin.zig:201-322,430-531`) | `.margin`/`.glyph-margin`/margin-overlay DOM with `editorGutter.background` and per-overlay positioning (`margin.ts:30-118`; `margin.css`) | **P** | Cell row geometry is T, but line-number state, gutter background and several gutter settings are dropped; see R6. |
| Glyph margin | One glyph per compacted lane; a single class winner per lane (`glyphMargin.zig:335-390`; `margin.zig:348-354`) | `.cgmr codicon` DOM per lane, with same-z class names joined and widget DOM (`glyphMargin.ts:378,438`) | **P** | One cell per lane is the terminal projection (T); joining same-z class names/widgets is portable and missing (V9). |
| Line and margin decorations | Per-line class/z-index/tooltip data; known classes become marker cells or row tints (`linesDecorations.zig:109-160`; `marginDecorations.zig:94-130`; `margin.zig:49-54,388-412`) | `.cldr`/`.cmdr` divs with arbitrary classes, z-index and tooltips (`linesDecorations.ts:85-145`; `marginDecorations.ts:83-117`) | **P** | Unknown classes cannot be styled without CSS, which is a terminal boundary; mapped built-in classes remain limited, and `gutter-insert`/`gutter-delete` use the wrong theme source (R6). |
| Current line highlight | Per-line `{highlight,in_content,in_margin,exact}` data; the compositor sets a line background (`currentLineHighlight.zig:34-43,243-256`; `editorView.zig:1575-1590`) | `.current-line`/`.current-line-margin` divs plus `editorLineHighlightBorder` CSS (`currentLineHighlight.ts:200-261`; CSS 9-59) | **P** | Content/margin/focus rules are ported; `editor.inactiveLineHighlightBackground` and `editor.lineHighlightBorder` are never painted, and the computed `exact` flag is unused. |
| Selections | Per-line styled ranges plus corner enums; selected cells are flags blended over the glyph (`selections.zig:33-59,213-263`; `editorView.zig:2677-2695`) | `.cslr .selected-text` divs with rounded-corner pieces and focused/inactive CSS (`selections.ts:271-390`; `selections.css:12-18`) | **P** | Rounded corners are a documented cell omission; `editor.inactiveSelectionBackground` and the root `focused` class are missing, and the flat-corner epsilon is permanently zero (`selections.zig:228`). |
| View cursors | State/blink/plurality plus `ViewCursorRenderData`; hardware cursor for the primary and cell flags for secondary cursors (`viewCursors.zig:242-270`; `viewCursor.zig:105-115`; `editorView.zig:2236-2245`) | DOM cursor nodes with width/height/text and blink timers (`viewCursors.ts:242-281,360-381`; `viewCursor.ts:163-315`) | **P** | The `visible` flag and `style` are computed but ignored; blink has no consumer (R5). |
| Indent guides and rulers | Guide `{column,color}` data painted as `│` nodes in the line layer (`indentGuides.zig:135-265`; `viewLine.zig:667-681`; `editorView.zig:2149-2217`) | Absolutely positioned indent-guide and ruler divs (`indentGuides.ts:109-242`; `rulers.ts:78-91`) | **P** | Horizontal guides and per-ruler colors are documented T omissions; `editor.guides.*` is hardcoded (`terminalViewHost.zig:249-259`) and ruler occlusion compares cell columns with UTF-8 byte indexes at paint time (R10). |
| Scroll decoration | One-row solid tint when the top view line is past line 1 (`scrollDecoration.zig:18-26`; `editorView.zig:2260`) | Six-pixel box-shadow gated by `scrollbar.useShadows` (`scrollDecoration.ts:39-63`) | **P** | No alpha/blur is documented; `scrollbar.useShadows` is ignored, so disabling shadows has no effect (R7). |
| Block decorations | ViewPart computes ranges/padding; `ui` boxes are appended before the line layer (`blockDecorations.zig:119-160`; `editorView.zig:1654-1733`) | Positioned block DOM appended after the line layer (`blockDecorations.ts:68-107`; `view.ts:291`) | **P** | Range/padding/after-end decisions are ported; z-order is reversed. The moved/current-move classes are the only `blockClassName` values upstream emits, so the class mapping itself is not a gap (R1). |
| Scrollbar | Two reserved cells; one `ui` node per screen row, half-cell thumb and lane glyphs (`editorScrollbar.zig:172-374`; `codeEditorWidgetTerminal.zig:1125-1128`) | `SmoothScrollableElement` DOM slider/track/shadows plus separate canvas overview ruler (`editorScrollbar.ts:23-71`; `scrollbars.css`) | **P** | Cell geometry and drag/wheel math are ported; `editor.scrollbar.*` visibility/size/arrows, slider theme and auto-hide are not (R7). |
| Overview ruler | Per-row half-cell marker data, composited under the thumb (`decorationsOverviewRuler.zig:212-304`; `editorScrollbar.zig:318-338`) | Canvas projection with pixel lanes, alpha, cursor ticks, border/background (`decorationsOverviewRuler.ts:359-521`) | **P** | Projection/lane/z-order are kept; view-zone offsets are ignored, and cursor/marker colors, lanes, border and hide-cursor options are not wired (R7). |
| View zones | Real `ui` zones anchored to whitespace rows, with retained content/margin nodes (`viewZones.zig:1-5,321-395`; `terminalViewHost.zig:283-284`) | DOM view zones with content and margin containers (`viewZones.ts:61-70,402-411`) | **P** | The port is live, unlike the old ledger row; it has no tests in its own file and its document order is above the line layer, unlike upstream (R9). |
| Word wrap indicator | Ported `WordWrapIndicatorOverlay` data (`wordWrapIndicator.zig:59-215`), but no host imports or registers it | Content overlay appending `.wwi` at the wrapping column (`wordWrapIndicator.ts:100-140`; `view.ts:236-238`) | **P** | The port is dead; `editor.wordWrapIndicator` is unmapped and the reserved column (`codeEditorWidgetTerminal.zig:3972`) never paints `↩` (R9). |
| Minimap | Absent; no `viewParts/minimap` implementation | `Minimap` view part and scrollbar/minimap width interplay (`view.ts:265,288`; `editorScrollbar.ts:113-122`) | **T** | Pixel thumbnail is not a cell-grid feature; documented terminal omission. |
| Find overlay | Custom flex bar of `ui` nodes and `ui.InputBox`; own view-zone spacer (`findWidget.zig:252-264,511-572,634-757`) | `FindWidget` overlay with `.find-widget`/`.find-part`, `FindInput`, sash and separate `FindOptionsWidget` (`findWidget.ts:90-160,984-1310`; `findOptionsWidget.ts`) | **P** | Controls, options, history and the view zone are functional; missing options widget, no-results styling, count formatting, disabled controls and the current-match border (R8). |
| Suggest widget | Custom content widget with inline-styled rows, one-cell scrollbar and a side docs pane (`suggestWidget.zig:74-188,200-441`) | `.suggest-widget` list, status bar, codicon renderer, matched-label highlight and details overlay (`suggestWidget.ts:103,163-220,992-1002`; `suggestWidgetDetails.ts`) | **P** | Placement/scroll/hit testing are preserved; status bar, icons, match highlight, details-below and resize/available-height sizing are missing (R8). |
| Hover widget | Ported base hover + `ui.ScrollView`, hard 66%/25% caps (`contentHoverWidget.zig:98-104,261-314`) | `ResizableContentWidget` with available-space max dimensions and status-bar/copy chrome (`contentHoverWidget.ts:142-167`; `contentHoverRendered.ts:352-358`) | **P** | Markdown/scroll/focus/verbosity are ported; caps, copy button and status-bar structure/theme are not (R8). |
| Sticky scroll | Retained rows in a top-left overlay widget (`stickyScrollWidget.zig:207-228,350-460,604-650`) | `TOP_CENTER` overlay with `stackOrdinal` and `.sticky-widget` border/shadow/peek CSS (`stickyScrollWidget.ts:343-348`; `stickyScroll.css`) | **P** | Row data/folding/hover are ported; border, shadow, peek colors and stack ordinal are missing (R8). |
| Inlay hints | Injected-text model decorations through the normal line renderer; three color classes (`inlayHintsController.zig:238-289`; `inlayHintsContribution.zig:6-31`) | Injected text with per-hint CSS, active-link underline, fixed cursor-line lengths (`inlayHintsController.ts:535-700`) | **P** | Injected text and hit testing work; the controller never applies `inlay-hint-link`, and fixed-length/cap behavior is absent (R8). |
| Diff editor | Two real editor views in one surface; diff chrome paints glyphs into a private surface and blits (`diffEditorWidget.zig:1340-1427`; `diffEditorChromeSurface.zig:1-18`) | Two code editor widgets with DOM gutter/overview and SVG connectors (`gutterFeature.ts:86-87`; `overviewRulerFeature.ts:53-60`; `movedBlocksLinesFeature.ts:116-160`) | **P** | Fixed-cell gutter/overview/connectors are the documented terminal boundary; missing deletion-revert, multi-diff scrollbar, unchanged-region/inline-gutter/toolbar themes and stale diff-audit claims are D1-D11. |
| Content and overlay widgets | Widgets become `ui` nodes, clamped to the editor rect (`contentWidgets.zig:85-144`; `overlayWidgets.zig:89-172`) | Widgets can use `allowEditorOverflow` and separate overflowing hosts; overlays sort by `stackOrdinal` (`contentWidgets.ts:114-120,205,235`; `overlayWidgets.ts:39-67,105,122,232-237`) | **P** | Overflow hosts and stack ordinals are absent; content widgets also paint above overlay widgets locally (R1). |
| Fallback editor status row | Reverse-video `ui` row painted by `updateStatus` (`editorView.zig:416,2447-2535`) | No editor-view status row; the workbench status bar is a separate part | **A** | TUI-only fallback used by the standalone preview; workbench panes disable it (`editorPane.zig:175`). Its right-aligned text uses a `right` style that `ui` layout ignores (R9). |

Editor-pane content outside the code editor is deliberately cell-based and is
tracked by its own rows: the integrated terminal (`terminalRenderer.zig`),
image preview (kitty image cells), Markdown preview (terminal Markdown
renderer), extension editors/custom editors, and the search-editor query
header (a `CellGrid` blitted above the results editor at `workbench.zig:522-546`).
They were not re-audited here because their substitution is the feature's
implementation, not a code-editor view part.

### Render findings

**R1 — Paint order and overflow hosts are not upstream-shaped.**
- Content widgets paint above overlay widgets: the roots are appended
  overlay-first (`editorView.zig:2101-2104`), while painting is document order
  (`ui/src/render/paint.zig:209`). The comment at `editorView.zig:388-395`
  claims the opposite, and upstream puts content widgets inside the line layer
  and overlay widgets after it (`view.ts:281,289`). Content widgets are also
  after the gutter and scrollbar roots (`editorView.zig:2100-2104`), whereas
  upstream places them before margin/scrollbar (`view.ts:281-284`); this is
  currently unobservable only because they clamp to the text area.
- Block decorations are inserted before the line layer (`editorView.zig:2050,2061`),
  so their borders paint below text; upstream appends the block outline after
  the view lines (`view.ts:291`).
- `allowEditorOverflow` has no port: content widgets always clamp to
  `text_right` (`contentWidgets.zig:85-144`) and overlay widgets clamp to the
  editor (`overlayWidgets.zig:89-172`). Upstream has separate
  `overflowingContentWidgets`/`overflowingOverlayWidgets` hosts
  (`contentWidgets.ts:114-120,205,235`; `overlayWidgets.ts:39-67,105,122`).
- Overlay widgets paint in registration order; there is no `stackOrdinal`
  (`overlayWidgets.zig:111-172`; upstream `overlayWidgets.ts:232-237`).

**R2 — The ViewPart lifecycle is only partly registered.**
`terminalViewHost.zig:282-311` registers view zones, the overview ruler, glyph
margin, block decorations and eight content overlays. `TerminalMargin`,
`TerminalScrollbar`, `ViewContentWidgets` and `ViewOverlayWidgets` are plain
host structs painted by `View.renderDocumentParts` (`view.zig:196-246`), and
`ViewCursors` is prepared/rendered by hand (`terminalViewHost.zig:574-578`).
Upstream registers all of them as view parts (`view.ts:172-283`). Consequently
`shouldRender`/`onDidRender` do not govern those surfaces, `View.prepareRender`
(`view.zig:362-373`) has no production caller, and the four upstream render
stages are merged inside `View.renderText` (`view.zig:377-404`). Content
overlays never receive a `render` stage at all: `View.renderText` calls only
`prepareRender` and `onDidRender` for them (`view.zig:392-395`). The line text
is still copied into `scratch_text` every frame (`terminalViewHost.zig:565-568`)
and never read; `paintViewport` is the real paint path. `viewOverlays.zig` is
not used on the production path; overlays are flattened instead of being owned
by `ContentViewOverlays`/`MarginViewOverlays` (`view.ts:218,227`), and the
existing `ViewOverlays` reimplementation cannot be wired as-is (no `.focused`
handling, no `true` return on scroll, no line wrapper).

**R3 — The shared line renderer has portable gaps.**
- `fauxIndentLength` is stored and compared but never used
  (`viewLineRenderer.zig:74,91`); expansion starts at byte 0
  (`viewLineRenderer.zig:217-260`). A wrapped continuation therefore renders
  the synthetic indent as content and can apply visible-whitespace markers to
  it, while upstream emits an empty indent part and starts whitespace scanning
  after it (`viewLineRenderer.ts:585-593,821`). The local content already
  contains the synthetic indent, so a fix must render the first
  `fauxIndentLength` bytes unmarked (no `·`, no visible-column advance) rather
  than starting at that offset; the terminal also advances tab stops through
  the indent where upstream does not.
- Control characters are handled only for `cp < 0x20`
  (`viewLineRenderer.zig:248-257`). DEL, C1 and bidi formatting characters
  never become U+2421/`[U+XXXX]` cells, and control runs never get the
  `mtkcontrol` white-on-dark-red style (`viewLineRenderer.ts:1199-1207`;
  `viewLines.css:12-18`). `viewLines_css.zig:5-7` incorrectly calls this
  browser-only.
- `editor.stopRenderingLineAfter` is forced to `-1`
  (`terminalViewHost.zig:260,354`) and the renderer only compares the field
  (`viewLineRenderer.zig:75,92`). Upstream truncates and appends the
  `mtkoverflow` “Show more” span (`viewLineRenderer.ts:487-500,1244-1248`),
  so the terminal renders long lines in full and the option has no effect; the
  field is still read by the range-clamping path (`viewLine.zig:337-350`).
- `containsRTL`/`textDirection` are accepted and compared but never populated
  by the host (`terminalViewHost.zig:1160-1172`), and there is no bidi
  reordering. The terminal limitation is documented; the inert fields are not.

**R4 — Focus-dependent and decoration theme ids are missing.**
- Selections always use `editor.selectionBackground`
  (`editorView.zig:2680`); `editor.inactiveSelectionBackground` and the
  `.monaco-editor.focused` root class are absent (upstream
  `selections.css:12-18`; `view.ts:462`).
- The current-line background always uses
  `editor.lineHighlightBackground` (`editorView.zig:1584,2630`); neither
  `editor.inactiveLineHighlightBackground` nor `editor.lineHighlightBorder` is
  painted (upstream `currentLineHighlight.ts:236-261`). The `exact` flag is
  computed (`currentLineHighlight.zig:34-42`) but unused.
- The current find match paints only a background/foreground
  (`editorView.zig:2720-2722`); upstream adds a 2 px border and padding
  (`findWidget.css:245-249`).
- Overview cursor ticks are `[200,200,200]`/`[86,70,26]`
  (`decorationsOverviewRuler.zig:27-28,123`) instead of
  `editorCursor.foreground`/`editorMultiCursor.*` at 0.7 alpha
  (`decorationsOverviewRuler.ts:59-65`). The thumb is `[108,108,108]`
  (`editorScrollbar.zig:29,331`) instead of
  `scrollbarSlider.{background,hoverBackground,activeBackground}`
  (`scrollbars.css:67-80`). Find/bracket/word and quick-diff overview colors
  are compile-time constants (`terminalModelDecorations.zig:10-14`;
  `quickDiff.zig:186-188`) rather than `editorOverviewRuler.*` theme lookups
  (`findDecorations.ts:293-331`; `highlightDecorations.ts:20-77`).
- `editorGutter.background` is never resolved; the gutter has no background
  rule (`margin.css:5-7`). `ViewThemeChangedEvent` is never emitted and
  `TerminalColorTheme.scheme` is fixed to `.DARK`
  (`terminalViewHost.zig:88`), so the `ViewLine` high-contrast path never
  runs; `terminalViewHost.viewLineOptions()` also returns the DARK snapshot
  unconditionally (`terminalViewHost.zig:1012-1014`).
- Additional unported ids confirmed by the full pass:
  `editor.wordHighlightTextBackground` (local uses
  `editor.wordHighlightBackground`, `editorView.zig:2702-2703`),
  `editorBracketMatch.foreground` (local paints
  `editorBracketMatch.border` as an underline, `editorView.zig:2712-2716`),
  `editor.snippetTabstopHighlightBorder` and
  `editor.snippetFinalTabstopHighlightBorder` (only backgrounds,
  `editorView.zig:2730-2733`), `editor.foldBackground` and
  `editor.foldPlaceholderForeground` (no consumer), and the four
  `editorMultiCursor.*` ids (secondary cursors use
  `editorCursor.foreground`, `editorView.zig:2774`).
- `fontInfo.typicalHalfwidthCharacterWidth` is never set in production
  (`editorConfiguration.zig:340-359`); the zero value makes
  `selections.zig:228`'s epsilon zero, `viewCursor.zig:66-69`'s line-cursor
  width zero and `wordWrapIndicator.zig:42`'s indicator left zero.

**R5 — Cursor visibility, style and blink are computed then dropped.**
`ViewCursorRenderData.visible` is set (`viewCursor.zig:108`) and the cursor
part hides on blur/`cursorBlinking: hidden` (`viewCursors.zig:244-259`), but
both consumers ignore it: the hardware-cursor selection uses only
position/plurality/left (`editorView.zig:2236-2245`) and secondary cursors are
painted as flags (`terminalViewHost.zig:928-937`). `editor.cursorStyle` is
parsed (`terminalEditorConfiguration.zig:351-356`) and the style is carried in
`ViewCursorRenderData` (`viewCursor.zig:22-30`) but no DECSCUSR or block/bar
glyph is emitted. `shouldBlink` has no timer consumer; `ViewCursors.className()`
(`viewCursors.zig:262-270`) and the width/grapheme/token-class fields have no
consumer either. The claim that the host drives blink (`viewCursors.zig:4-6`;
`porting-inventory.md:307`) is false.

**R6 — Gutter paint drops upstream data and settings.**
- `TerminalMargin` consumes only `rendered.text` (`margin.zig:362-363`),
  although `LineNumbersOverlay` computes `dimmed`, `relative_current` and
  `extra_class_names` (`lineNumbers.zig:271-298`). `renderFinalNewline:
  dimmed` and `lineNumberClassName` styling are lost, and relative-current
  numbers keep the absolute-number right alignment (upstream
  `lineNumbers.ts:185-224`; CSS 12-38).
- The gutter settings are not mapped by `applyViewSettings`
  (`terminalEditorConfiguration.zig` has no `editor.lineNumbersMinChars`,
  `editor.lineDecorationsWidth`, `editor.showFoldingControls` or
  `editor.folding` key), so the computed defaults at
  `editorConfiguration.zig:286,295,322` always win. `syncGutterOptions` does
  forward those computed defaults (`terminalViewHost.zig:445-455`), so only
  user overrides are lost.
- `gutter-insert`/`gutter-delete` use `editorGutter.*`
  (`margin.zig:49-54`); upstream uses `diffEditorGutter.*` line backgrounds
  (`diffEditor/style.css:402-421`).
- Same-z glyph decorations keep one winner (`glyphMargin.zig:335-356`);
  upstream joins their class names (`glyphMargin.ts:378`).
- Past-EOF `~` filler rows and the wrapped-continuation `↪`
  (`margin.zig:341,392-396,488-494`) are terminal inventions; upstream renders
  an empty line-number string for continuation rows
  (`lineNumbers.ts:111-145,181-184`). Gutter decorations are also computed
  only for `output_index == 0` (`margin.zig:345-397`), so ranges spanning
  wrapped rows lose their continuation paint, and the marker cell is anchored
  at `gutter - 1` (`margin.zig:516`) rather than the quick-diff column, which
  misaligns when `lineDecorationsWidth > 1`.

**R7 — The right edge ignores scrollbar/overview settings and themes.**
`editor.scrollbar.*`, `editor.overviewRulerLanes` and
`editor.hideCursorInOverviewRuler` are not mapped by the terminal
configuration; the overview is called with default settings
(`decorationsOverviewRuler.zig:127-130,186-192`) and `overviewRulerWidthFor`
reserves two cells only when `screen_width - gutter >= 3`
(`codeEditorWidgetTerminal.zig:1125-1128`) and clamps the actual width in
`editorView.zig:2123-2128`; the preview forces zero. Upstream
reads those options in `EditorScrollbar`/`Settings`
(`editorScrollbar.ts:35-62`; `decorationsOverviewRuler.ts:53-77`) and sizes
the overview from `layoutInfo.overviewRuler`. Projection uses
`(line - 1) * lineHeight` (`decorationsOverviewRuler.zig:236-237,292-294`)
instead of `ViewLayout.getVerticalOffsetForLineNumber`
(`decorationsOverviewRuler.ts:432-433,481`), so markers below a view zone are
shifted. `scrollbar.useShadows` is ignored by `scrollDecoration.isVisible`
(`scrollDecoration.zig:18-20`; upstream `scrollDecoration.ts:39-42`).

**R8 — Widget chrome is reduced beyond the documented cell substitution.**
- Find: no separate `FindOptionsWidget`; options live in the bar. There is no
  no-results style (the text is plain `No results`,
  `findWidget.zig:996-1001`), controls are never disabled, and the count is
  `1/5` / `No results` / `0/0` rather than upstream's `1 of 5` / `? of 5` /
  hidden counter, with no `+` at the match limit. The current-match border is
  missing (R4). Reopening find after a replace session keeps the replace row
  visible (`findWidget.zig:266-278,332-340`), and seeding is capped at 200
  bytes and does not regex-escape (`findController.zig:229-248` vs
  `findController.ts:40,55,332-338`).
- Suggest: `max_visible_rows` is fixed at 8 (`suggestWidget.zig:24`); upstream
  uses a default size of 12 items plus status bar and then clamps to available
  space (`suggestWidget.ts:871-904,992-1002`). The status bar, codicon/symbol
  icons, matched-character highlight and details-below placement are absent
  (`suggestWidgetDetails.ts`; `suggestWidgetStatus.ts`); the details pane is
  static/truncated and unthemed (`suggestWidget.zig:420-437`). No
  `editor.suggest.*` key is mapped, so `insertMode` and `showStatusBar` have
  no effect, and `suggestSelection`/`SuggestMemoryService` are absent.
- Hover: the hard 66%-width/25%-height caps
  (`contentHoverWidget.zig:274-275`) replace upstream available-space sizing
  (`contentHoverWidget.ts:142-167`); the copy button is missing and the
  existing status bar has no `editorHoverWidget.statusBarBackground`/link
  theming and no keybinding labels (`contentHoverStatusBar.zig:17-19`).
- Sticky scroll: no `editorStickyScroll.border`/`.shadow`, no peek variant and
  no `stackOrdinal: 10` (the `Colors` struct at `stickyScrollWidget.zig:85-90`
  has only background/gutter/hover/line-number; upstream `stickyScroll.css`;
  `stickyScrollWidget.ts:343-348`). Ctrl/Cmd-click go-to-definition and the
  sticky context menu are also absent.
- Inlay hints: the controller never assigns `inlay-hint-link`
  (`inlayHintsController.zig:238-289`), although the paint adapter handles it
  (`inlayHintsContribution.zig:31`). Upstream underlines only the active
  hovered label part and shows link color/pointer only while the trigger
  modifier is held (`inlayHintsController.ts:340-341,627-634`), so the local
  gap is missing active-part tracking, not only a class assignment. Fixed
  cursor-line lengths, the 1500-decoration cap, the context menu and the
  richer hover text are also absent. `offUnlessPressed` can never show hints
  because no modifier emitter exists (`inlayHintsController.zig:177-179`).
- Diff: the fixed-cell gutter/overview/connectors are accepted T, but the
  chrome surface and its blit rectangle model are not documented in
  `docs/diff-view-audit.md`, whose line anchors have drifted.

**R9 — Dead or stale render entries.**
- The `WordWrapIndicatorOverlay` port is tested in isolation
  (`wordWrapIndicator.zig:388-583`, 16 of 19 upstream cases; missing the
  mid-token and true `scrollLeft` cases) but never instantiated; the setting is not
  mapped and the reserved column never paints.
- View zones are live (`terminalViewHost.zig:283-284`), contradicting the
  Group 2 “absent” row; the file has no `test` declarations. Zone content is
  inserted in `chrome_root` after `content_root`, so zones paint above lines,
  unlike upstream (zones are appended at `view.ts:279`, immediately before
  `viewLines` at `:280`). Zone iteration uses a `StringHashMap`
  (`viewZones.zig:25,249-261`), so overlapping-zone paint/`onDomNodeTop`
  order is not insertion order.
- The fallback status row sets `.right = 0` (`editorView.zig:2523`), but
  `ui` absolute layout ignores `right` (`ui/src/layout/layout.zig:1770-1795`),
  so non-empty right text would paint at the left edge. It is latent today:
  workbench panes disable the row (`editorPane.zig:175`) and the standalone
  preview passes an empty right string (`app.zig:1476`).

**R10 — Ruler occlusion compares cells with bytes.**
`rulers_mod.columns` returns 0-based cell columns (`rulers.zig:18-43`), but
`editorView.zig:2207` indexes the UTF-8 line content with that value. On a
line containing non-ASCII text before the ruler column, the skip test can
inspect the wrong byte and either hide the ruler over text or paint it over a
glyph. There is no test for this: the only ruler test is ASCII-only
(`editorView.zig:6707-6729`). Upstream positions rulers by column without
inspecting text (`rulers.ts:78-91`).

### Render verdict update

The render findings above supersede the corresponding Group 1/2 verdicts where
a portable behavior is missing: find overlay and gutter **P**; view
orchestrator, view lines, current line, indent guides, selections, cursors,
scrollbar, overview ruler, content widgets, overlay widgets, block
decorations, suggest, hover, sticky scroll, rulers, scroll decoration and view
zones **P**; word-wrap indicator and inlay hints **P**. The cell-grid
substitutions themselves remain **T** and are listed below.

### Documented terminal substitutions (still T)

Text runs as cells instead of absolutely positioned spans; rounded selection
corners; horizontal indent-guide segments; per-ruler colors; one-row scroll
shadow; no bidi visual reordering, grapheme segmentation, ligatures or
subpixel caret; one-cell block borders; no minimap/pixel lanes; fixed-cell
diff gutter/overview/connectors; widget chrome reduced to cells. These are
recorded in the file headers, `docs/design.md` and `docs/terminal-ui.md`.

### Documentation drift found by this audit

- `editorView.zig:6-9` says the browser view parts “are collapsed into this
  file until the view model is ported”; the view model and parts are ported.
- `terminalViewHost.zig:3-5` still calls itself the seam for replacing the
  collapsed renderer; the replacement is live.
- `viewLineRenderer.zig:9-11` says decorated parts, whitespace and control
  characters are not implemented; all three are implemented (control
  characters only partially).
- `viewLine.zig:8-10` and `viewLineOptions.zig:6-7` say inline
  decorations/whitespace/options are not consumed; they are.
- `viewCursors.zig:4-6` claims the host drives the blink animation; no timer
  consumer exists.
- `stickyScrollWidget.zig:4-8` says rows are rebuilt every frame; rows are
  retained and incrementally updated.
- `findWidget.zig:18-19` calls find/replace history “host-side”; the buffers
  are actually owned by the widget (`findWidget.zig:105-108`).
- `docs/terminal-ui.md:2564-2569` says there is no view model/view-part
  architecture and the editor is still collapsed; both claims are stale.
  `docs/terminal-ui.md:2657` says there is no glyph margin or view zones;
  both exist.
- `docs/design.md:1764-1765` says the editor view no longer renders a fallback
  status string; it still does, and workbench panes opt out.
- `docs/design.md:1743-1744` says the gutter follows `lineNumbersMinChars`;
  that setting and `lineDecorationsWidth` are unmapped.
- `docs/design.md:2402` lists hover verbosity controls as a gap; they
  are implemented.
- `docs/view-audit.md` previously said `shouldFillLineOnLineBreak` is
  omitted; it is implemented (`decorations.zig:282-284`) and tested
  (`decorations.zig:632-649`).
- `docs/dom-widget-migration-plan.md:39-53` lists `terminalViewHost.zig` and
  `terminalEditorView.zig` among the cell-based editor exceptions; neither
  contains cell painting now (the line, margin and scrollbar paint are `ui`
  DOM).
- `docs/diff-view-audit.md` points at stale render anchors and does not
  describe `diffEditorChromeSurface.zig`.

### Tests for this audit

No build or test run was made, per the review-only request. Existing focused
tests cover the overlay data, scrollbar thumb geometry, overview projection,
glyph lanes, find controls/view zone, suggest/hover theming and diff features.
Findings above are static source comparisons; no frame was rendered, so
cell-level appearance and z-order were inferred from the render order. Not
covered by tests: faux-indent whitespace, DEL/C1 control cells, `mtkcontrol`,
`stopRenderingLineAfter`/`mtkoverflow`, inactive selection/line-highlight
colors, `editorLineHighlightBorder`, cursor `visible`/`style`/blink, gutter
`dimmed`/`relative_current`/`lineNumberClassName`, gutter settings mapping,
overview view-zone projection, scrollbar/overview options and themes,
`allowEditorOverflow`/`stackOrdinal`, the word-wrap indicator wiring, view-zone
unit tests, and the non-ASCII ruler-occlusion case.

## Group 2b — Full-file render audit completion

Second, completion pass after the Group 2a summary. Every render-relevant file
in the inventory below was read end-to-end against the pinned upstream, except
the host files explicitly marked as render subsets, where every
render/layout/hit-test function was read; pure model, command, provider and
service files were excluded (they do not produce paint output). No source changes and no build/test run were made. Findings are
prefixed C (core pipeline/data), V (view parts), T (TUI host), W (widgets),
E (other contributions), D (diff) and O (options/theme mapping). Corrections
to Group 2a are collected at the end.

### Coverage

| Area | Local files | Lines | Read coverage |
|------|-------------|-------|---------------|
| Core `View`/view-part/line pipeline | 19 | 8,557 | Every line of all 19 files |
| All `viewParts/**` (`_css` included) | 26 | 11,493 | Every line |
| `viewLayout`/`viewModel`/config data | 16 | 9,192 | Every line |
| TUI host (`editorView`, editor pane, search header, preview, mouse) | 11 | ~40,000 | `editorView.zig` all 7,014; `codeEditorWidgetTerminal` render/layout functions; workbench/app/editorPane/workbenchWindow render subsets; mouse handler/target all |
| Find/suggest/hover/sticky/inlay widgets | 29 | 11,382 | Every line after the completion follow-up |
| Other editor contribution widgets | 37 | 8,934 | Every line or every render/decoration path (snippet session) |
| Diff/multi-diff render | 26 | 10,854 | Every local file; upstream render paths and tests |
| Upstream CSS under the editor | ~30 files | — | All CSS files named by the tables below |

That is 164 local render-relevant files and roughly 100k lines in scope. Pure
model, command, provider, service and test files were excluded; they do not
produce paint output. The TUI host files marked “render subset” were read for
every render/layout/hit-test function they contain, not for unrelated model or
command code.

**Coverage exceptions:** `workbench.zig` was read for the editor-pane subset
(mount/paint/search header/cursor), not the whole workbench; `app.zig` for the
preview loop only; `editorPane.zig` for `Tab` mount/paint/cursor/inset;
`codeEditorWidgetTerminal.zig` for render/layout/scroll/geometry, not its
model/command/model-service code; `snippetSession.zig` for the decoration and
placeholder paint paths. Upstream `codeEditorWidget.ts` was surveyed rather
than line-read because the local `codeEditorWidget.zig` is a 215-line test-only
subset. No runtime verification was possible without building/running; visual
claims are inferred from paint order and cell/color mapping.

**Absent upstream surfaces (inventory closed):** `minimap/**` (cell-grid
thumbnail omitted, T; documented); `gpuMark`, `viewLinesGpu`, `rulersGpu` (no
GPU renderer, T); `whitespace/whitespace.ts` (the shared line renderer paints
middots/arrows instead, T); `viewLines/domReadingContext.ts` and
`viewLines/rangeUtil.ts` (browser DOM measurement helpers, not needed);
`overviewRuler/overviewRuler.ts` plus the ported but orphaned
`overviewZoneManager.zig` (unused, V7); `wordWrapIndicator.css` (the overlay is
dead, R9); and the per-part CSS files for margin, line numbers, selections,
decorations, current line, indent guides, rulers, scroll decoration, cursors
and scrollbar (their rules are re-encoded as cell/style data; only the
structural `viewLines`/`blockDecorations`/`overlayWidgets` sheets exist).

### C — Core pipeline and render data

- **C1 (high) — computed layout/wrapping info is never produced.**
  `ComputedEditorOptions.compute()` (`editorConfiguration.zig:399-430`) has no
  production caller; only tests call it (`editorLayoutProvider.test.zig:910`,
  `viewLineOptions.zig:96`). `layout_info`/`wrapping_info` therefore stay
  zero-initialized: `CurrentLineHighlightOverlay` believes wrapping is off
  (`currentLineHighlight.zig:107-110`) so a wrapped cursor line is highlighted
  only on the caret's first row (`:299-315`), and `ViewLines`' horizontal
  reveal treats wrapping as off (`viewLines.zig:587`). `fontInfo` is likewise
  never computed (see V3).
- **C2 (high) — scroll geometry ignores `scrollBeyondLastLine`, `padding` and
  `scrollBeyondLastColumn`.** `ViewLayout.applyDimensions` sets content height
  to the lines total (`viewLayout.zig:83-96`); upstream adds the viewport
  remainder when `scrollBeyondLastLine` is true (the default) and the bottom
  padding (`viewLayout.ts:263-274`), and adds `scrollBeyondLastColumn` to
  content width (`:330-332`). `ViewLayout.init` passes padding `(0,0)`
  (`viewLayout.zig:41`). The last line can never scroll to the top, the thumb
  reaches its end early, `revealLine`/`scrollToBottom` differ, and the last five
  columns cannot be revealed. None of the three keys is mapped by
  `terminalEditorConfiguration.zig`.
- **C3 (medium) — the custom line-height bridge is unreachable.**
  `LineHeightsManager` is faithfully ported and tested (`lineHeights.zig`), but
  `CustomLineHeightData.fromDecorations` and the view-model
  `onDidChangeLineHeight`/`changeSpecialLineHeights` bridge are missing;
  `LinesLayout.changeLineHeights` has no production caller and
  `ViewLayout.onFlushed` rebuilds with no custom heights
  (`viewLayout.zig:248`). `allowVariableLineHeights` is unreadable. Variable
  row heights are a legitimate terminal **T** limitation, but the option and
  manager currently do nothing rather than being documented/dead.
- **C4 (medium) — `renderValidationDecorations` is ignored.**
  `ViewModelDecorations.create` receives explicit filters
  (`viewModelDecorations.zig:81-89`); callers pass `is_simple_widget`
  (`viewModelImpl.zig:311`) and `false` (`terminalViewHost.zig:275`) instead of
  deriving from `renderValidationDecorations`/read-only state as upstream does
  (`editorOptions.ts:4080-4086`). Validation decorations therefore paint in
  read-only editors where the default `editable` should hide them, and
  `editor.renderValidationDecorations: off` cannot disable them.
- **C5 (medium) — content widgets do not implement upstream placement.**
  The interface collapses `preference[]`, `secondaryPosition` and
  `positionAffinity` to one preference (`editorBrowser.zig:294-297`); placement
  only clamps inside the text area (`contentWidgets.zig:117-124`), with no
  two-pass fits-above/below negotiation or secondary-anchor fallback
  (`contentWidgets.ts:439-455,496-540`). A focused widget that scrolls
  off-screen is skipped and its node destroyed (`contentWidgets.zig:85`;
  `view.zig:231-233`), losing focus; upstream keeps it mounted at `top:-1000`
  (`contentWidgets.ts:462-467,565-585`). `show_at_secondary_position` computed
  by hover (`contentHoverRendered.zig:53,139`) is dead because the widget
  passes only `show_at_position` (`contentHoverWidget.zig:341`).
- **C6 (medium) — content widgets are rebuilt every frame and have no dispose
  path.** `View.renderDocumentParts` clears the content-widget root and
  re-adds every container (`view.zig:231-246`); `ViewContentWidgets.render`
  calls `build` for each widget per frame (`contentWidgets.zig:126-157`).
  Upstream allocates a node at `addWidget` and disposes it with the widget
  (`contentWidgets.ts:82-93,144-153`). Node-local listeners/state and focus
  rings are recreated (focus is restored by re-calling `doc.focus`), which is
  unverified only because the current suggest/hover widgets keep little local
  DOM state.
- **C7 (medium) — `ViewOverlays` cannot be wired as-is.** The file exists but
  is unused (`viewOverlays.zig`, imported only by `src/tests.zig`). Its
  `onScrollChanged` does not force a repaint on every scroll
  (`viewOverlays.zig:133-135`; upstream returns `… || true`), `render` does not
  toggle the `.focused` class or set content width/height
  (`viewOverlays.zig:153-155`; `viewOverlays.ts:121-130,226-230`), and
  `ViewOverlayLine.layoutLine`/`renderLine` drop the top/height wrapper
  (`viewOverlays.zig:29-58`; `viewOverlays.ts:163-196`).
- **C8 (low) — retained `renderText` output is dead.** `View.renderText`
  appends every visible line's bytes (`view.zig:378-404`) and
  `terminalViewHost.renderPartial` resets/fills `scratch_text`
  (`terminalViewHost.zig:565-568`), but nothing reads it; `paintViewport` is
  the real paint path. Every frame copies the window text into a discarded
  buffer, and the comments describe a pipeline that no longer exists.
- **C9 (low) — width/offset helpers return 0/null instead of upstream -1.**
  `ViewLines.getLineWidth` returns 0 outside the window (`viewLines.zig:754-762`;
  upstream `viewLines.ts:400-406` returns -1), and `View.getOffsetForColumn`
  returns null instead of -1 and skips `validatePosition` (`view.zig:299-311`;
  `view.ts:683-695`). No production caller was found.
- **C10 (low) — duplicated/test-only host plumbing.** `codeEditorWidget.zig` is
  a test-only duplicate (`:159,203`) without contributions/model/layout; the
  real editor is `codeEditorWidgetTerminal.zig`. The contribution view-state
  memento is a closed three-ID set (`codeEditorContributions.zig:17-21,41-54`)
  rather than upstream's string-keyed map, and `.eager` is never finished
  (`:26,136-153`). `View`'s eleven hand-written event fan-out methods
  (`view.zig:408-490`) are test-only duplicates of the handler path;
  `setFocused` does not call `view_model.setFocus` (`:328-339`).
- **C11 (low) — glyph-lane push is unguarded.** `GlyphMarginLanesModel.push`
  indexes without a bounds check (`glyphLanesModel.zig:54`), unlike its guarded
  readers (`:72,87`); the production host happens to reset to the max decorated
  model line (`terminalViewHost.zig:701-719`), but the test-only `ViewModel`
  path pushes view ranges against a model-line buffer (`viewModelImpl.zig:389,405`).
- **C12 (unverified) — hidden areas are raw ranges.** `viewModelLines.zig:193-222,300-313`
  stores/edits raw hidden ranges rather than tracked decorations
  (`viewModelLines.ts:178-216`); the provider re-applies folds after edits, so
  transient drift was not proven.

### V — View parts (additions and corrections)

- **V1 (high) — `editor.rulers` is inert.** No `"editor.rulers"` key exists in
  `terminalEditorConfiguration.zig`; `ComputedEditorOptions.rulers` defaults to
  empty (`editorConfiguration.zig:335`), and only a test writes it
  (`editorView.zig:6718`). The paint path reads it (`editorView.zig:2192-2194`),
  so the feature works only programmatically. The Group 2 “columns are mapped”
  wording is true of the paint helper, not of the setting.
- **V2 (medium) — the gutter is first-view-line-only and invents glyphs.**
  Margin paints number/glyph/fold/marker only when `output_index == 0`
  (`margin.zig:345-397`); upstream overlays paint decorations per view line,
  so ranges spanning wrapped continuations lose their continuation paint.
  `↪` (`:392-396`) and `~` (`:341,488-494`) have no upstream counterpart;
  `lineNumbers.ts:111-145,181-184` renders an empty number. The marker cell is
  anchored at `gutter - 1` (`margin.zig:516`) rather than the quick-diff column,
  so it misaligns when `lineDecorationsWidth > 1`.
- **V3 (medium) — `fontInfo` is never populated.** Default
  `typicalHalfwidthCharacterWidth` is 0 (`editorConfiguration.zig:340-359`), so
  `selections.zig:228`'s flat-corner epsilon is 0, `viewCursor.zig:66-69`'s
  line-cursor width is 0, and `wordWrapIndicator.zig:42`'s indicator left is 0.
  The corners are currently only data (not painted), but the zero also blocks a
  correct selection-corner port and any cursor-width rendering.
- **V4 (medium) — secondary-cursor theme uses the wrong id.**
  `editorView.zig:2774` resolves `editorCursor.foreground` for secondary
  cursors; upstream uses `editorMultiCursor.secondaryForeground/Background`
  (`viewCursors.ts:200-202`). All four `editorMultiCursor.*` ids are unused.
- **V5 (medium) — view-zone order/API drift.** Zones are stored in a
  `StringHashMap` (`viewZones.zig:25,249-261`), not upstream insertion order;
  overlapping-zone paint and `onDomNodeTop` ordering differ. `changeViewZones`
  returns `void` and does not invalidate the accessor (`:115-134`;
  `viewZones.ts:199-232`). Indirect tests exist (find/diff/workbench), but the
  file has none of its own.
- **V6 (medium) — diagnostics overview colors bypass theme ids.**
  `markerDecorationsService.zig:69-76` hardcodes the info/warning/error/hint
  overview colors; upstream resolves
  `editorOverviewRuler.{info,warning,error}Foreground`
  (`markerDecorationsService.ts:285-304`). R4 listed find/bracket/word/quick
  diff but not diagnostics.
- **V7 (low) — the generic overview ruler is missing but unused.**
  `overviewRuler.ts` (`IOverviewRuler`, zone-based ruler) has no local
  counterpart, and the ported `overviewZoneManager.zig` has no production
  caller (only `src/tests.zig`). The diff editor uses its own
  `decorationsOverviewRuler` adaptation (`overviewRulerFeature.zig:22,128-165`).
  This is dead code/deliberate omission, not a functional gap.
- **V8 (low) — overlay/widget host contracts are incomplete.**
  Overlay widgets lack `stackOrdinal`, `getMinContentWidthInPx`, and
  `allowOverflow`; explicit coordinates are clamped
  (`overlayWidgets.zig:111-172`; upstream `overlayWidgets.ts:161-176,283-293`).
  Content widgets lack secondary anchors/affinity and the two-pass fit (C5).
- **V9 (low) — glyph-margin same-z classes collapse to one winner.**
  `glyphMargin.zig:335-356` keeps one class/glyph per lane; upstream joins all
  winning same-z class names (`glyphMargin.ts:378`). The one-cell lane itself is
  **T**; the class/icon composition is **P**. The Group 2a row is corrected to
  **P**.
- **V10 (low) — scrollbar drag/click is untested.** `beginDrag`/`dragTo`
  (`editorScrollbar.zig:93-156`) have no direct test; the tests cover glyphs,
  geometry, wheel and retention (`:452-545`), and the View test only checks the
  hit target. `docs/terminal-ui.md:2536-2541` claims click/drag coverage.
- **V11 (low) — indent-guide cull and defaults drift.**
  `indentGuides.ts:141-143`'s `left > scrollWidth || left > maxIndentLeft` break
  has no port; the consumer clips at `text_width` (`editorView.zig:2172`).
  `editor.guides.*` is hardcoded (`terminalViewHost.zig:249-259`) with
  `bracket_pairs = on`, while upstream default is off; indentation guides
  default on in both.
- **V12 (low) — gutter settings only lose user overrides.**
  `syncGutterOptions` forwards the computed defaults
  (`terminalViewHost.zig:445-455`); `lineNumbersMinChars`,
  `lineDecorationsWidth`, `showFoldingControls` and the `editor.folding`
  boolean are not mapped, so defaults match upstream but overrides are ignored.

### T — TUI host

- **T1 (high) — the `--preview` editor never shows a caret.** `syncCursor`
  (`app.zig:1365-1371`) has no call site; `runPreview` hides the cursor
  (`:1382`) and `renderAnsi` does not place it. The status bar still reports
  Ln/Col. The workbench path does consume `View.cursorCell`
  (`workbench.zig:324-331`), so this is preview-only.
- **T2 (high) — overlay widgets ignore the editor top inset, and the search
  header paints over them.** `applyTopInset` shifts block/content/gutter/
  scrollbar/content-widget roots but not `overlay_widgets_root`
  (`editorView.zig:707-713,2102-2105`); overlay corners are placed at row 0 /
  `text_height - height` (`overlayWidgets.zig:111-117`). The search-editor
  query header is blitted after the whole editor surface
  (`workbench.zig:437-447,508-546`), covering the top rows. A find bar
  (`.top_right_corner`) and sticky scroll (`.top_center`) in a search editor
  are therefore painted under the header, and a bottom-right floating widget
  floats one inset too high. Content widgets are correct only because their
  root is inset.
- **T3 (medium) — block-decoration DOM is destroyed and recreated every
  frame.** `paintBlocks` removes/destroys every retained block
  (`editorView.zig:1663-1667`) and recreates each one with `createElement`/
  `appendChild`/`addSubtree` (`:1717-1732`); upstream keeps block nodes and
  updates style/class (`blockDecorations.ts:77-100`).
- **T4 (medium) — the search query header rebuilds its document every frame.**
  `workbench.zig:508-546` calls `query.form.render(width)` per frame;
  `SearchWidget.render` resizes, `doc.clear()`s, recreates the form tree and
  resets focus/hover bookkeeping (`searchWidget.zig:239-296`). This contradicts
  the retained-DOM contract and makes focus/hover state frame-dependent.
- **T5 (low) — the vertical inset has two independent owners.**
  `Editor.setTopInset` (`codeEditorWidgetTerminal.zig:2758-2765`) and
  `View.setTopInset` (`editorView.zig:691-699`) are separate; production sets
  both (`editorPane.zig:1159-1160`), but setting only the view desynchronizes
  line paint, guides/backgrounds and cursor rows. The only test sets the view
  alone and has no guides/backgrounds.
- **T6 (low) — the fallback status row paints last and cannot right-align.**
  `status_root` is the final chrome root (`editorView.zig:2105,2319`); the
  reverse-video row covers the bottom row of content/overlay/scrollbar.
  `.right = 0` (`:2523`) is ignored by absolute layout, so non-empty right text
  would paint at the left. Latent: workbench panes disable the row
  (`editorPane.zig:175`) and preview passes an empty right string
  (`app.zig:1476`).
- **T7 (low) — search-editor header is an ad-hoc cell grid.** The query form
  is a private `CellGrid` blitted after the editor (`workbench.zig:508-546`)
  instead of upstream sibling DOM containers (`searchEditor.ts:126-140`). The
  editor reports `screen_height` including header rows and every mouse/cursor
  path subtracts the inset manually (`editorView.zig:921,934,1147,1206`). This
  is unported/ad-hoc, not a cell limitation; T2 is its visible consequence.

### W — Find, suggest, hover, sticky scroll, inlay hints

- **W1 (medium) — find behavior gaps beyond the widget chrome.**
  Seeding is capped at 200 bytes and does not regex-escape
  (`findController.zig:229-248`; upstream 524288 and escapes at
  `findController.ts:40,55,332-338`). Reopening find after a replace session
  keeps the replace row visible (`findWidget.zig:266-278,332-340`); upstream
  resets it (`findController.ts:367-372`). History is recorded only on
  Enter/close, not debounced on every state change
  (`findWidget.zig:211-230,332-334`). `findModel` no longer reveals the find
  scope when nothing matches (`findModel.zig:372-376`). Count/no-results/
  border details are in R8.
- **W2 (high) — suggest configuration and memory are largely absent.**
  No `editor.suggest.*` key is mapped; `insertMode` is unimplemented
  (accept always replaces the current word, `suggestController.zig:403-440`),
  `suggestSelection`/`SuggestMemoryService` are absent
  (`completionModel.zig:85-100` uses preselect/score), and the details pane is
  static/truncated/unthemed (`suggestWidget.zig:420-437`). The fixed eight-row
  cap, missing status bar/icons/match highlight and side-only details are
  R8. The 12-item upstream figure is a default size, not a hard cap
  (`suggestWidget.ts:871-904,992-1002`).
- **W3 (medium) — hover status bar is structurally present but unthemed.**
  R8's “status-bar structure missing” was too broad: actions, transient
  message, wrapping, enable/disable and focus exist
  (`contentHoverStatusBar.zig:36-263`). Missing are
  `editorHoverWidget.statusBarBackground`, link colors
  (`textLink.foreground`), keybinding labels and the copy button; the bar
  hardcodes `{48,48,56}`/`{225,225,225}`/`{120,180,255}`
  (`:17-19,182-184,218`). Group 2's “hover theme ported” claim is likewise
  too broad: only background/foreground/border/`focusBorder`/scrollbar are
  resolved (`themeColors.zig:57-66`).
- **W4 (medium) — sticky-scroll interaction chrome is incomplete.**
  Ctrl/Cmd-click go-to-definition is absent (`stickyScrollController.zig:311-312`);
  upstream queries definitions, underlines candidates and navigates
  (`stickyScrollController.ts:314-317,335-405`). The sticky context menu is
  absent (`stickyScrollController.ts:120-122,411-419`). Border/shadow/peek
  colors and `stackOrdinal` are R8; clicking the blank area right of a row
  navigates locally where upstream requires `isInStickyLine`
  (`stickyScrollWidget.zig:758-770`; `stickyScrollController.ts:307-310`).
- **W5 (high/medium) — inlay-hint mode and active-link behavior are broken.**
  `offUnlessPressed` can never show hints because no modifier emitter exists
  (`inlayHintsController.zig:177-179`; upstream `inlayHintsController.ts:197-214`),
  and `onUnlessPressed` never hides. The link class is applied only to the
  active hovered part upstream (`inlayHintsController.ts:340-341,627-634`),
  but local has no active-part tracking, so `inlay-hint-link` is unreachable
  by construction. Fixed cursor-line lengths, the 1500-decoration cap, the
  context menu and the richer hover text are absent. Details are R8.
- **W6 (test, low) — widget test coverage is narrower than the ledger.**
  Find has 3 upstream suites (`findController`, `findModel`, `replacePattern`)
  but no local `find.test`/widget tests; suggest has 2 of 9 upstream files and
  no `suggestModel`/`suggestController`/widget/memory test; hover has 3 files
  but no copy-button test; sticky has its suite; inlay has no test dir
  (matching upstream).
- **W7 (theme, low) — suggest details/markdown and hover status colors are
  unthemed.** `editorSuggestWidget.border/focusOutline/focusHighlightForeground/
  selectedIconForeground` and `editorSuggestWidgetStatus.foreground` are
  unresolved; details are plain text even though the repo has a terminal
  Markdown renderer used by hover.
- **W8 (high) — suggest session/model policy is mostly unported.**
  `editor.quickSuggestions` is ignored: a popup is scheduled 10 ms after any
  word character regardless of the per-token on/off policy or
  `quickSuggestionsDelay` (`suggestModel.zig:259-275`; upstream
  `suggestModel.ts:387-456`). Trigger characters are scanned unconditionally
  (`editor.suggestOnTriggerCharacters` has no effect) and every provider call
  passes `trigger_character = null` (`suggestModel.zig:586-593,725-741`).
  Completion item commands never execute and undo stops are not inserted
  (`suggestModel.zig:409-507`; upstream `suggestController.ts:338-340,455-476`).
  `show*` kind filters, `showDeprecated` and `snippetSuggestions` are not
  applied (`suggestModel.zig:585-624`; `completionModel.zig:85-100`); Enter
  accepts regardless of `acceptSuggestionOnEnter` and commit characters
  regardless of `acceptSuggestionOnCommitCharacter`
  (`suggestController.zig:351-363`). `selectionMode` (`never`/`always`/
  trigger/quick) is absent and index 0 is always selected
  (`suggestController.zig:458-464`); filtering uses one ASCII word prefix
  instead of the line context/`WordDistance`/`filterGraceful` ranking
  (`completionModel.zig:52-61,123-233`). New-word retrigger, manual freeze,
  incomplete-provider retrigger, `insertMode`, `suggestSelection` and the
  memory service are absent (W2). Tab completion and
  `acceptAlternativeSelectedSuggestion` have no equivalent; Ctrl+Space while
  open closes the widget instead of focusing/toggling details
  (`suggestController.zig:284-322`).
- **W9 (medium) — marker hover severity/accessibility is incomplete.**
  Severity glyphs use hardcoded RGB (`markerHoverParticipant.zig:528-535`)
  instead of `problems{Error,Warning,Info}Icon.foreground`
  (`markerHoverParticipant.ts:137-141`); the accessible hover content omits
  the status-bar actions and keybindings (`contentHoverRendered.zig:149-155`;
  upstream `contentHoverRendered.ts:387-405`). `contentHoverRendered` ordering
  itself is faithful (no reordering gap).
- **W10 (medium) — sticky candidate walk can duplicate rows.**
  `stickyScrollProvider.zig:210-240` never updates its last-start-line state,
  so siblings sharing a start line can both be appended; upstream sets
  `lastLine` after each accepted child (`stickyScrollProvider.ts:191,216`).
  The previous outline provider id is also dropped
  (`stickyScrollModelProvider.zig:92`), so a multi-provider outline can switch
  groups between updates.
- **W11 (test, low) — suggest/hover model tests are missing.**
  No local tests cover `suggestModel`, `suggestController`, `completionModel`,
  suggest memory, the hover copy button or the accessible status-bar content;
  `glyphHoverComputer` is **F** (lane/line selection, emptiness rule and
  message order match).

### E — Other editor contribution widgets

| Widget | Verdict | Render gaps |
|--------|---------|-------------|
| Inline-completion ghost text | **A** | Ad-hoc one-line content widget with `↵`/strikethrough (`ghostText.zig:89-111`), no upstream injected-decoration/ghost-text pipeline, no `editorGhostText.background/border`, `inlineEdit.modifiedChangedTextBackground` or multi-line/replacement model (`ghostTextView.ts:241-340`; `ghostTextView.css:30-71`). |
| Anchor select | **M** | No decoration, CSS, hover message or tracked range; anchor is a plain `Position` and actions are metadata-only (`anchorSelect.zig:11-58` vs upstream `anchorSelect.ts:43-63`, CSS 8-10). |
| Folding | **P** | `folded_background` is set but never painted (`foldingDecorations.zig:30,62,80,96`); `editor.foldBackground`/`editor.foldPlaceholderForeground` unused; folded ellipsis uses hardcoded continuation gray (`editorView.zig:116,2292`); fold `linesDecorationsTooltip` dropped (`margin.zig:829`). `folding_css.zig:11` claims the folded background is painted. |
| Code lens | **P** | Codicon markup is painted literally, command tooltip dropped, extra hover underline and ASCII separator (`codelensWidget.zig:100-129` vs `codelensWidget.ts:98-107`). |
| Lightbulb / code actions | **P** | No title/keybinding labels, static aria-label, no model-content/mouse-enter hide (`lightBulbWidget.zig:18-23,159`); code-action rows have no keybinding hints or group/AI icons (`codeActionMenu.zig:22,62-64`). |
| Parameter hints | **P** | Widget id `editor.widget.parameterHints` instead of `...parameterHintsWidget` (`parameterHintsWidget.zig:33`), counter `1/2` instead of zero-padded, no docs separator, ad-hoc sizing vs max-width 440 / max-height `max(height/4,250)` (`parameterHintsWidget.ts:38,240-241,354-366`). |
| Rename | **P** | Hardcoded English key label, always-below placement, width `len+4` instead of replaced-range width, no aria-label, opaque terminal box vs upstream inherit (`renameWidget.zig:67,71,95`; `renameWidget.css:9-17`). |
| Message | **P** | Plain text instead of markdown, no `role=alert`/aria-live, no anchors/fade/overflow host (`messageController.zig:62-65,115,148,163-175`; upstream `messageController.ts:71-82`). |
| Peek view | **P** | Second title argument painted into `.meta` instead of `.dirname`; no `.meta` separator; heading tooltip and default close action absent (`peekView.zig:151-152,203-204,228` vs `peekView.ts:190-246`). |
| Zone widget | **P** | `show_arrow`/`show_frame`/`frame_color` are dead (`zoneWidget.zig:31-33`); `handleResize` can exceed the viewport limit (`:159-183`). |
| Goto error | **P** | Fixed fallback colors instead of the `editorError/Warning/Info` chain (`gotoErrorWidget.zig:84-93` vs `gotoErrorWidget.ts:400-411`); `.message`/`.details` classes unused and related tooltip missing. |
| Bracket matching | **P** | Paints `editorBracketMatch.border` as the glyph color plus underline; `editorBracketMatch.foreground` and the 1 px border are missing (`editorView.zig:2712-2716`; `bracketMatching.ts:421-428`). |
| Word highlighter | **P** | `wordHighlightText` uses `editor.wordHighlightBackground` instead of `editor.wordHighlightTextBackground` (`editorView.zig:2702-2703`; `highlightDecorations.ts:27`); border ids are never painted. |
| Snippet placeholders | **P** | Only backgrounds; `editor.snippetTabstopHighlightBorder` and `editor.snippetFinalTabstopHighlightBorder` are absent (`editorView.zig:2730-2733`; `snippetSession.css:8-18`). |
| In-place replace | **T** | Border replaced by an underline in the bracket-match color, documented. |
| Anchor/ghost tests | — | No tests for anchor select or ghost text; no `messageController`/`codeActionKeybindingResolver` tests. |

### D — Diff and multi-diff render

- **D1 (high) — pure-deletion hunks lose the revert arrow.** Upstream paints
  `arrow-revert-change` in deleted filler margins when the modified side is
  empty (`diffEditorViewZones.ts:319-334`); local skips
  `change.modified.isEmpty()` (`revertButtonsFeature.zig:92-94`) and builds the
  shrink filler without a margin delegate
  (`diffEditorViewZones.zig:519-527,604-630`). The option is wired but only
  enables glyph buttons, so deletion-only changes have no revert control.
- **D2 (high) — multi-diff has no scrollbar.** Upstream owns a
  `SmoothScrollableElement` (`compressedVirtualizedScrollView.ts:110-116`);
  local `compressedVirtualizedScrollView.zig` is state-only and the pane paints
  directly (`multiDiffEditorWidgetImpl.zig:895-912`). No thumb/track/drag,
  horizontal bar or reserved cells; only wheel/programmatic scroll works.
- **D3 (medium) — unchanged-code/region themes are missing.**
  `diff-unchanged-lines` is emitted (`hideUnchangedRegionsFeature.zig:83-88`)
  but `lineBackground` has no case (`editorView.zig:2814-2834`); the disclosure
  sets no background/foreground. `diffEditor.unchangedCodeBackground`,
  `diffEditor.unchangedRegion*` and `unchangedRegionShadow` are absent.
- **D4 (medium) — inline deleted-code margin has no removed-gutter tint.**
  The margin node is transparent (`renderLines.zig:249-267`;
  `inlineDiffDeletedCodeMargin.zig:16-35`) and the `-` glyph uses
  `editorGutter.deletedBackground` (`diffEditorWidget.zig:1316`); upstream uses
  `diffEditorGutter.removedLineBackground` (`style.css:418-420`).
- **D5 (medium) — multi-diff separators/header state chrome missing.**
  No `multiDiffEditor.border` separators, no compact panel-border rules, no
  active `focusBorder`, no header hover/active backgrounds; only a bold row
  (`style_css.zig:8-24`; `diffEditorItemTemplate.zig:179-182,834`).
- **D6 (medium) — gutter toolbar theme and modified-edge separator missing.**
  Toolbar glyphs use `disabledForeground`/`foreground` with no
  `editorGutter.itemBackground` pill, `itemGlyphForeground`, `toolbar.hoverBackground`
  or separator (`diffEditorWidget.zig:1387-1391`; `gutterFeature.zig:320-331`).
  Only the original-edge `│` is drawn (`diffEditorWidget.zig:1517-1518`);
  upstream borders both editor edges (`style.css:423-426`).
- **D7 (medium) — moved-block padding is 1 line, not 4.**
  `createMovedBlock` uses `. {1,0,1,1}` (`diffEditorDecorations.zig:262-267`);
  upstream `[4,0,4,4]` (`diffEditorDecorations.ts:113-122`), so blocks enclose
  one context line instead of four and adjacent blocks merge visually.
- **D8 (low) — overview slider is painted under markers.**
  Thumb is painted first, markers over it
  (`overviewRulerFeature.zig:169-186`); upstream `.diffOverview` z-index 9,
  `.diffViewport` 10 (`style.css:301-307`). Thumb hover/active and overview
  background tint are absent.
- **D9 (low) — invented diff chrome glyphs/colors.** Diff gutter `+/-/~`/`│`
  markers and current-hunk tint (`diffEditorWidget.zig:1518,1526-1534`;
  `gutterFeature.zig:461-488`) have no upstream counterpart; multi-diff status
  `A/D/R` uses header foreground instead of
  `gitDecoration.*ResourceForeground` (`diffEditorItemTemplate.zig:832,834`).
- **D10 (low) — diff chrome surface is rebuilt per paint.**
  `diffEditorChromeSurface` clears/rebuilds its document each paint
  (`:183-211`); “retained” means retained allocation only. The private surface
  is blitted under the editors (`diffEditorWidget.zig:1377-1406`), so future
  chrome that must overlap the modified gutter would be hidden.
- **D11 (docs) — `docs/diff-view-audit.md` is stale.** Its §2.3/§3.1/§3.5-
  §3.9/§5/§6/§7 still describe the old implementation: “moved blocks absent”,
  “revert buttons absent”, “accessible viewer absent”, generic folds,
  `paintGutter`, `split_ratio`, `AlignedMapping`, 20 tests, and “all 19
  requirements verified”. Current code has real view zones, regions,
  connectors, revert buttons, sash reset, accessible viewer and 62+ diff
  widget tests. The ledger header should be marked historical and updated to
  the D1-D10 gaps.

### O — Render-option and theme mapping

**Mapped:** `editor.lineNumbers`, `renderWhitespace`, `wordWrap`,
`wordWrapColumn`, `wrappingIndent`, `renderControlCharacters`,
`renderFinalNewline`, `renderLineHighlight`, `renderLineHighlightOnlyWhenFocus`,
`roundedSelection`, `cursorBlinking`, `cursorStyle` (to `cursorStyle` and
`effectiveCursorStyle`), `selectOnLineNumbers`, `doubleClickSelectsBlock`,
`multiCursorModifier`, `matchBrackets`, `glyphMargin`, `codeLens`,
`foldingStrategy`, `foldingHighlight`, `foldingImportsByDefault`,
`foldingMaximumRegions`, `inlayHints.{enabled,padding,maximumLength}`,
`stickyScroll.*`, `hover.*`, `find.*`, `lightbulb.enabled`,
`occurrencesHighlight*`, `parameterHints.*`, `formatOnType`,
`bracketPairColorization.*` (model).

**Forced:** `lineHeight = 1`; `experimentalWhitespaceRendering = off`;
`guides = {bracketPairs on, horizontal off, activeBracketPair,
indentation on, activeIndentation on}` (upstream bracket-pair default is off);
`wordWrap = on` as the pre-settings default (upstream default off);
`stopRenderingLineAfter = -1`; embedded diff sub-editors force readOnly,
folding off, fixedOverflowWidgets, scrollBeyondLastLine off,
allowVariableFonts off, minimap off. Theme scheme is fixed `.DARK`;
`accessibilitySupport` stays Unknown and `effectiveEditContext` false.

**Unmapped (user setting has no effect):** `editor.rulers`; every
`editor.scrollbar.*`; `editor.overviewRulerLanes`,
`editor.hideCursorInOverviewRuler`, `editor.overviewRulerBorder`; every
`editor.guides.*`; `editor.lineNumbersMinChars`,
`editor.lineDecorationsWidth`, `editor.showFoldingControls`, `editor.folding`;
`editor.wordWrapIndicator`; `editor.stopRenderingLineAfter`;
`editor.padding`, `editor.scrollBeyondLastLine`,
`editor.scrollBeyondLastColumn`; `editor.renderValidationDecorations`;
`editor.mouseWheelScrollSensitivity`, `editor.fastScrollSensitivity`; every
`editor.suggest.*`; `editor.cursorWidth`, `cursorHeight`,
`cursorSurroundingLines`, `cursorSmoothCaretAnimation`, `overtypeCursorStyle`;
`editor.selectionHighlight*`; `editor.minimap.*` (no renderer);
`editor.lineHeight`/font options (cell grid); `editor.allowVariableLineHeights`;
`editor.scrollbar.vertical` visibility/size/arrows; `editorOverviewRuler.*`
themes; `scrollbarSlider.*` for the editor; `editorGutter.background`;
`editorWordWrapIndicator.foreground`; `editorCursor.*`/`editorMultiCursor.*`
(overview/secondary cursor); `editor.foldBackground`/`foldPlaceholderForeground`;
`editor.snippet*Border`; `editorBracketMatch.foreground`;
`editor.wordHighlightTextBackground`/borders;
`diffEditor.unchangedRegion*`/`unchangedCodeBackground`;
`editorHoverWidget.statusBarBackground`/`textLink.foreground`.

### Corrections to Group 2a

- R1: content widgets are also after gutter/scrollbar roots; block
  `movedOriginal`/`movedModified` are the only upstream block classes, so the
  class-mapping sentence is not a gap. Z-order/overflow/stack stand.
- R2: four upstream stages, not three; content overlays never receive a
  `render` stage; the dead `scratch_text` copy is a concrete cost.
- R3: the local content already contains the synthetic indent; the fix must
  render `fauxIndentLength` bytes unmarked, not start at that offset; local
  advances tab stops through the indent.
- R4: add the ids listed under V4/E; the find-match citation is `:2720-2722`;
  the zero `fontInfo` causes the selection epsilon/cursor width/indicator left.
- R5: `className()` and width/grapheme/token fields also have no consumer.
- R6: the settings are computed defaults, so only user overrides are lost; add
  `↪`, first-row-only gutter decorations and marker-column alignment.
- R7: the overview caller does pass `canvas_height`/`outer_height`; only lanes,
  hide-cursor and minimum height stay default; two reserved cells only when
  `screen_width - gutter >= 3`.
- R8: hover status bar exists (only theme/keybinding/copy missing); count
  formatting is `1 of 5`/`?`/`+`/hidden; suggest 12 is a default not a cap;
  inlay underline is active-part-only; sticky border/shadow evidence is the
  missing fields, not the `Colors` struct.
- R9: view zones are appended at `view.ts:279-280`, not `:281-288`; the
  word-wrap indicator has 16/19 rendered cases; indirect zone tests exist.
- R10: the paint-time skip is `editorView.zig:2207`; there is no ruler
  occlusion test (the only ruler test is ASCII-only).
- Group 2 glyph margin changes **T → P** (same-z composition is portable);
  scrollbar drag is not tested; the old Work log “content/overlay widgets now
  F” entries are superseded by the Group 2a/2b P verdicts.

### Documentation drift found by the completion pass

- `docs/terminal-ui.md:2659-2661` says “overlay widget hosting and the
  find bar are in, other contributions are not”; suggest, hover, parameter
  hints, rename, lightbulb, message and ghost text all register widgets.
  The same paragraph calls the editor scrollbar/overview a “shared one-column
  panel” and says there is no generic scrollable viewport; the editor uses two
  cells and `ui.ScrollView` is used by hover/suggest.
- `porting-inventory.md:514-521` says the other parts are collapsed into
  `editorView.zig`; the content/overlay widget hosts and scrollbar are ports.
- `editorBrowser.zig:8-10` says “the document is rebuilt on every frame”;
  overlay widgets and the margin/scrollbar retain nodes, although content
  widgets are rebuilt (C6). It also lacks the `IOverviewRuler` contract.
- `viewModelLines.zig:4-6` says the TUI has none of the browser zones/heights/
  decorations/events; all four exist. `viewModelImpl.zig:4-9` says glyph lanes
  and the dispatcher are not ported; both are in the same file.
- `viewLine.zig:4-7` says change detection hashes the rendered text instead of
  retaining a copy; `RenderedViewLine` retains content/tokens/decorations and
  compares them. `viewLines.zig:7-9` says the TUI creates one empty line node;
  `ViewLine.paint` creates the node and its text children.
- `viewLines_css.zig:5-7` lists `mtkw` as omitted; `mtkw` is implemented via
  `RenderedPart.is_whitespace` + `editorWhitespace.foreground`. Only
  `mtkfullwidth`/`mtkoverflow` are genuinely absent.
- `folding_css.zig:11` says the folded background is painted from
  `FoldingDecorationOption`; no consumer exists.
- `zoneWidget.zig` claims the frame is retained while `show_arrow`/
  `show_frame`/`frame_color` are dead; `viewOverlays.zig` understates the
  divergent implementation that exists (C7).
- `docs/terminal-ui.md:2536-2541` claims click/drag scrollbar coverage; the
  direct drag path is untested (V10).
- `docs/diff-view-audit.md` §2.3/§3.x/§5/§6/§7 is obsolete; see D11.
- The Work log entries that promoted content/overlay widgets to **F** are
  superseded by the Group 2a/2b **P** verdicts.

### Tests / limitations of this completion pass

No build or test run was made. Static tests were inventoried only. The
following are unverified by execution: paint order/z-order, cell colors,
inset/overlay overlap in a live search editor, preview caret behavior, content
widget focus retention, diff chrome overlap and runtime option effects. The
largest test gaps are `viewLineRenderer` (97 upstream cases, 8 inline), the
editor preview loop/caret, layout-info compute and scroll geometry
(`scrollBeyondLastLine`/padding), `editor.rulers` mapping, widget z-order/inset,
block-node retention, content-widget rebuild/focus, scrollbar drag, suggest
session/memory/selection policy, inlay `offUnlessPressed`/active parts, ghost
text and anchor select, multi-diff scrollbar/separators, pure-deletion revert,
and the theme ids listed under O.

## Group 3 — workbench chrome

| View | Local | Upstream | Verdict | Evidence / next action |
|------|-------|----------|---------|------------------------|
| Activity bar | `vs/workbench/browser/parts/activitybar/activitybarPart.zig` | `workbench/browser/parts/activitybar/activitybarPart.ts` | **T** | Glyphs, order/visibility, bottom entries, hit testing and layout are ported (3 tests); the overflow ellipsis opens a native menu of hidden activities and marks the active one. |
| Composite bar | `vs/workbench/browser/parts/compositeBar.zig` | `workbench/browser/parts/compositeBar.ts` | **T** | Portable model, pinned/unpinned behavior, badges and order are ported (2 tests); the browser composite-bar view/menu/drag is replaced by the activity/panel terminal painters and quick-pick overflow. |
| Side bar | `vs/workbench/browser/parts/sidebar/sidebarPart.zig` | `workbench/browser/parts/sidebar/sidebarPart.ts` | **T** | Size/position, one-cell title, actions, focus and persistence are ported (6 tests); the browser sash/menu/animation surface is replaced by the terminal divider/title row. |
| Panel | `vs/workbench/browser/parts/panel/panelPart.zig` | `workbench/browser/parts/panel/panelPart.ts` | **T** | Composite tabs, `showLabels`, position and active border are ported (2 tests); browser overflow/preferred-size chrome is replaced by cell sizing. |
| View panes/container | `vs/workbench/browser/parts/views/viewPane.zig`, `viewPaneContainer.zig` | `workbench/browser/parts/views/viewPane.ts`, `viewPaneContainer.ts` | **T** | Terminal header/content painters, actions, progress and event wiring exist; header title/action/outdated/hit testing is covered. Browser split/sash/view-cap chrome is replaced by the terminal pane layout. |
| Editor part/group/panes | `vs/workbench/browser/parts/editor/editorPart.zig`, `editorGroupView.zig`, `editorDropTarget.zig` | same | **T** | Group lifecycle, split/grid math, maximize, serialization and drop-target decisions are ported (4+3+3+1 tests); the browser watermark/empty-state artwork is omitted as a terminal-only placeholder. `EditorGroupView.focus()`/`onDidFocus` and the `EditorPart` listener that calls `doSetGroupActive` are ported, so a pane-body press focuses the clicked group even when `workbench.editor.showTabs` hides the title row. |
| Editor status | `vs/workbench/browser/parts/editor/editorStatus.zig` | `workbench/browser/parts/editor/editorStatus.ts` | **T** | Selection/indent/encoding/EOL/language/problem entries and their pickers are ported; browser accessibility/overtype modes have no terminal equivalent and are omitted. |
| Quick input/access | `vs/platform/quickinput/browser/*`, `vs/workbench/browser/quickaccess.zig`, `vs/workbench/contrib/quickaccess/browser/*` | `platform/quickinput/browser/*`, `workbench/browser/quickaccess.ts`, `workbench/contrib/quickaccess/*` | **T** | List rows, filtering, history, keybinding labels and theme are ported; browser buttons/accessibility and some providers are replaced by terminal pick rows. |
| Dialog | `ui/src/widgets/dialog.zig` + save/quit path in `workbench.zig` | `base/browser/ui/dialog/dialog.ts` | **F** | Terminal dialog structure, focus, save/quit flows, warning/message/detail layout, keyboard/mouse activation and host-resolved `dialog.*`/`button.*` theme colors are ported. Covered by four UI tests plus a custom-theme test. |

## Group 4 — workbench content views

| View | Local | Upstream | Verdict | Evidence / next action |
|------|-------|----------|---------|------------------------|
| Explorer | `vs/workbench/contrib/files/browser/views/explorerView.zig`, `explorerViewer.zig` | `workbench/contrib/files/browser/views/explorerView.ts`, `explorerViewer.ts` | **T** | Tree/filter/selection and themed rows are ported; the browser async-data-tree chrome, drag/drop, sticky rows and context menus are replaced by terminal tree/quick-pick behavior. |
| Search | `vs/workbench/contrib/search/browser/searchView*.zig`, `searchWidget.zig`, `searchResultsView.zig` | `workbench/contrib/search/browser/*` | **T** | Controller/data-source/view split, result tree, widget and replace preview are ported (2 widget tests); browser result actions/details are replaced by terminal quick picks. |
| SCM / Graph | `vs/workbench/contrib/scm/browser/scmViewPane.zig`, `scmHistoryViewPane.zig`, `quickDiffDecorator.zig` | `workbench/contrib/scm/browser/*` | **T** | Documented read-only scope, themed rows, hit testing and quick-diff decorations are ported (2+3 tests); Git write actions and browser graph gestures are intentionally out of scope. |
| Problems | `vs/workbench/contrib/markers/browser/markersView.zig` | `workbench/contrib/markers/browser/markersView.ts` | **T** | Resource rows, severity, selection, scrolling, keyboard navigation and pointer targeting share the marker model. Filters, the table switcher, related-information children and quick fixes remain unported. |
| Terminal panel | `vs/workbench/contrib/terminal/browser/terminalTabbedView.zig`, `terminalRenderer.zig` | `workbench/contrib/terminal/browser/terminalTabbedView.ts` | **T** | Side list, title actions, tab visibility, split groups and sash, cell rendering, and terminal editor hosting. The TUI uses glyphs and quick picks for browser affordances. |
| Markdown preview | `vs/workbench/contrib/markdown/browser/*` | markdown preview webview | **T** | Scroll sync, themed cell rendering and chrome are ported; the webview HTML/CSS/script and in-preview link/action surface are terminal-rendered. |
| Image preview | `vs/workbench/contrib/mediaPreview/browser/*` | media preview | **T** | Cell image rendering, status, theme, zoom and scroll are ported; browser pinch gestures and clipboard image copy remain unported. |
| Notifications | absent | `workbench/browser/parts/notifications/*` | **T** | Confirmed absent; the terminal routes errors/messages through the status bar and save/quit dialogs instead of a notification center. This is documented as a terminal omission. |

## Work log

- `113764e` port: add block decorations view part. Ported the ViewPart,
  wired it through `TerminalViewHost`, painted blocks under the text, added
  six focused tests and the `test-view` build step.
- `86348cc` docs: add the view audit ledger.
- `54d88ee` find: theme the terminal find bar. Resolved `editorWidget.*`,
  `input.*` and `inputOption.*` through the host palette; added a theme test.
- `210ce82` find: expose the upstream bar controls. Added the visible replace
  toggle, previous, next, close, preserve-case, replace-one and replace-all
  controls; added click tests; updated the README and ledger.
- `5a796b8` gutter: theme the line numbers and quick-diff markers. Added a
  terminal gutter `Theme`, active-line detection, themed quick-diff markers and
  a margin theme test.
- `75d45cc` gutter: honor line-number and folding options. Gutter widths now
  follow `lineNumbers`, `lineNumbersMinChars`, `folding`/`showFoldingControls`
  and the quick-diff marker width. Added an option-matrix test. The glyph-margin
  host/lanes, margin/glyph decorations and all line-decoration classes remain
  pending.
- `2c73bb7` statusbar: theme item kinds and hover states. Added the
  `statusBarItem.*` kind/foreground/hover palette and applied it through the
  model/item; added a theme test. Context-menu actions, compact-group hover and
  tooltip pinning remain pending.
- `17885a5` tabs: guard right-click and theme hover/borders. Right-click no
  longer closes or activates a tab; hover, `tab.border`, `tab.lastPinnedBorder`
  and the active top stroke are themed. Added tab-strip and Workbench
  regression tests. The control-layer variants, tab options, labels/actions,
  context menu and clickable overflow remain pending.
- `fe65946` gutter: paint the glyph-margin host. Added the ported
  `GlyphMarginOverlay`, a dynamic one-cell glyph gutter, known-class glyph
  mapping and the `.gutter_glyph_margin` hit target; added overlay and View
  tests.
- `22999be` gutter: compact glyph-margin lanes. Build the
  `GlyphMarginLanesModel` from `glyphMargin` options, resize the gutter to the
  compacted lane count (1-3), and paint one glyph per active lane. Added a
  multi-lane compaction test. Glyph tooltips, margin decorations and all
  line-decoration classes remain pending.
- `5cbb73a` breadcrumbs: persist inactive controls and fix widget states.
  One control per inactive group, disabled-click gating, focused.selected and
  hover precedence, separator color, and the split-path active-tab fix. Added
  widget and persistent-control tests.
- `f40c6ff` breadcrumbs: add the picker parent and root rule. Added the
  `..` parent entry, the upstream multi-root/single-folder root condition and
  pure model/picker tests. Widget emitters, home labels, outline picker and
  editor-type/drop remain pending.
- `9cd5b9f` statusbar: add compact-group hover and drop the flex gap. The
  referenced half of a compact pair now uses `statusBarItem.compactHoverBackground`,
  and entries are separated by padding alone.
- `95c3c9b` statusbar: wire the context menu actions. Right-click opens the
  Hide/Manage Extension actions through the quick pick; left-click keeps the
  command/focus path. Added a context-menu hide test. Tooltip pin/Escape
  remains pending.
- `dcde701` tabs: open the context menu on right-click. The quick-pick menu
  offers Close, Close Others, Close All and Pin/Unpin; added a menu-close test.
- `dbabf31` tabs: show duplicate-label directory descriptions. Duplicate names
  append a dimmed parent directory; `workbench.editor.labelFormat` selects the
  short/medium/long form. Added a duplicate-label test. Tab actions/overflow
  and the control-layer variants remain pending.
- `f04dff1` gutter: paint the current-line margin highlight. Registered the
  margin current-line overlay and painted the gutter row for
  `renderLineHighlight: gutter|all`; added a View regression test. Focus-only
  tracking, glyph tooltips, margin decorations and line-decoration classes
  remain pending.
- `2243776` breadcrumbs: emit widget item/focus events. Added the upstream
  `onDidSelectItem`/`onDidFocusItem`/`onDidChangeFocus` emitters and fired them
  from selection, focus-next/previous and focus changes. Home labels,
  editor-type/drop and the outline picker remain pending.
- `a471dda` gutter: paint marginClassName decorations. Registered the
  `MarginViewLineDecorationsOverlay` and mapped the known diff/edit classes to
  gutter row tints, with a View test.
- `7e064be` gutter: map remaining line-decoration classes. `insert-sign`,
  `delete-sign`, `comment-range-glyph` and `first-line` paint the marker cell
  after quick-diff, with a regression test.
- `96bfa0a` gutter: reserve the marker cell automatically. `prepareFrame`
  reserves/releases the marker cell for mapped `linesDecorationsClassName`
  decorations; quick-diff configuration still owns its width. Extended the
  marker-cell test.
- `892f580` editor: forward focus to the view overlays. `View.setFocused` is the
  terminal focus boundary and the active tab is synchronized before each
  workbench frame; focus-only line highlighting now works in content and
  gutter. Added a regression test. Glyph tooltips remain pending.
- `802e6c1` breadcrumbs: add home-relative roots. Files under `$HOME` outside
  the workspace get a `~` root; the workbench caches HOME through
  `Environ.Map`. Added a model test. Editor-type/drop and the outline picker
  remain pending.
- Audited the core editor views: view orchestrator (**F**), view lines (**T**),
  current-line highlight (**F**), selections (**T**), view cursors (**T**),
  scrollbar (**T**) and overview ruler (**T**), with the evidence recorded in
  their ledger rows.
- Audited the next editor-view batch: indent guides (**T**), decoration
  overlays (**T**), content widgets (**P**), overlay widgets (**P**); decided
  the missing views: rulers/scroll decoration/view zones (**M**, next action)
  and minimap (**T**, documented terminal omission).
- `statusbar` escape now clears the hover tooltip; added a regression test.
  Tooltip pinning remains a browser hover behavior.
- Implemented the missing rulers view: mapped `editor.rulers` to one-cell
  vertical guides, skipping text-occupied cells; added a View test.
- Implemented the scroll decoration: a one-row `scrollbar.shadow` tint after
  scrolling, with a View test.
- Audited the remaining editor contributions: suggest (**P**), hover (**P**),
  sticky scroll (**T**), diff (**P**), snippet (**P**) and view zones (**T**,
  overlay/inline substitution). No `M` rows remain in the editor-view section.
- Audited the workbench and content rows: parts/editor/quick-input/dialog and
  explorer/search/SCM/Problems/terminal/preview are **P** with their remaining
  gaps recorded; the absent notification center is **T** (status/dialog
  substitution). No `M` rows remain in the ledger.
- Added a content-widget placement test (below/above anchor, clamping and
  width/height), tightening the **P** evidence for that row.
- Added overlay-widget corner/focus tests; that row is now **F**.
- Implemented glyph-margin hover messages as a one-line content-widget tooltip,
  with a View test.
- Made the clipped-tab ellipsis clickable: it lists the hidden tabs in a quick
  pick and activates the chosen tab, with a narrow-strip test.
- Added multi-widget/focus coverage for content widgets; that row is now **F**.
- Honored `workbench.editor.tabCloseButton` off/left/right for the tab close
  cell, with helper and left-cell tests.
- Added a view-pane header test for title/action/outdated painting and hit
  testing, tightening the **P** evidence.
- Promoted the named-view verdicts after the recent fixes: gutter **F**,
  status bar **T** (tooltip pin/aux context menu are browser-only) and
  breadcrumbs **T** (editor-type dropdown and drag/drop are browser-only).
- Added `workbench.editor.tabSizing` fit/shrink/fixed support with a tab-width
  test.
- Added the Close to the Right tab action with a context-menu test.
- Added Split Right/Down tab actions that activate the captured tab before
  splitting, with a context-menu test.
- Added the Close Saved tab action with a context-menu test, including keeping
  dirty tabs open.
- Added an activity-bar overflow ellipsis and menu for hidden entries,
  with a render/hit test.
- Threaded the workbench theme into the terminal dialog (`dialog.*` and
  `button.*` colors), added a custom-theme UI test, and promoted the dialog row
  to **F**.
- Added `workbench.editor.showTabs` none/single support with a dynamic title
  row, plus a test that the reclaimed row shows editor content.
- Wired Tab/Shift-Tab/Escape snippet placeholder navigation from the TUI into
  `SuggestController`, with a helper test.
- Added find/replace input history (Up/Down recall, deduped, capped) with
  find-controller tests.
- Added `editor.find.findOnType`, `closeOnResult`, `loop`,
  `seedSearchStringFromSelection`, `autoFindInSelection` and
  history-enablement settings with find-controller tests; the browser
  sash/accessibility remain documented omissions.
- Released the find top inset when the editor scrolls past line 1, with a
  workbench scroll test.
- Added a draggable find-bar sash (width clamped to the terminal), with a
  mouse-drag test.
- Ported moved-block detection into the diff editor's block decorations
  (`movedOriginal`/`movedModified`), with a decorated-model test.
- Ported hide-unchanged regions as collapsed folding ranges with context and
  a minimum hidden-line count, with a fold-state test.
- Ported inline diff mode as an interleaved modified-editor view with inline
  line numbers, whole-line, inner-character and moved-block decorations, and
  inline hide-unchanged folding, with inline-mode tests; wired
  `hideUnchangedRegions.*` settings through the workbench. The terminal find widget now covers the upstream control
  set, options, history, view zone and sash; browser accessibility/global
  clipboard remain documented terminal omissions.
- Ported the find widget view zone as a terminal top inset: `find.viewZoneRows`,
  `editor.find.addExtraSpaceOnTop`, dynamic editor/tab relayout, shifted
  content/gutter/scrollbar/content widgets, cursor and mouse mapping, plus
  find/View/workbench tests.
- Promoted the tab bar to **T** once the single-strip adaptations (showTabs,
  sizing, close placement, labels, context actions, overflow) were complete;
  the browser tab action toolbar and separate pinned row are documented
  omissions.
- Classified the remaining workbench chrome as **T** where the gap is browser
  chrome/menu/accessibility (activity bar, composite bar, side bar, panel, view
  panes, editor part, editor status, quick input).
- Classified the content views and suggest/hover as **T** where the remaining
  gaps are browser chrome/accessibility. Snippet tab stops are **T** after the
  TUI placeholder navigation. The initial diff verdict was subsequently
  reopened: inline layout, hide-unchanged and moved-block behavior were
  missing portable implementations, not terminal constraints. The November
  27 diff-view remediation ports those features and records the remaining
  actual cell-grid adaptations in the diff ledger.
- Resolved the suggest widget's `editorSuggestWidget.*`/`scrollbarSlider.*`
  theme through `SuggestController.setTheme` in the editor pane.
- Resolved the content-hover widget's `editorHoverWidget.*`, `focusBorder` and
  scrollbar colors through `ContentHoverController.setTheme`.
- Editor render-boundary audit (review only; no code changes and no build or
  test run): added Group 2a with per-surface mechanisms against the pinned
  upstream. Found and recorded: content widgets painting above overlay
  widgets, block borders under text, missing `allowEditorOverflow`/overflow
  hosts and `stackOrdinal` (R1); non-registered margin/scrollbar/widget parts,
  merged render stages and unused `viewOverlays.zig` (R2); faux-indent,
  partial control characters, disabled `stopRenderingLineAfter`/`mtkoverflow`
  and inert RTL fields in the line renderer (R3); missing inactive
  selection/line-highlight colors, `editorLineHighlightBorder`, find-match
  border, gutter/overview/thumb/cursor theme ids and `editorGutter.background`
  (R4); ignored cursor `visible`/`style`/blink state (R5); dropped gutter
  line-number flags, unmapped gutter settings, wrong diff gutter colors and
  same-z glyph composition (R6); ignored scrollbar/overview settings, view
  zones in ruler projection and `scrollbar.useShadows` (R7); find/suggest/
  hover/sticky/inlay chrome gaps (R8); the dead word-wrap indicator, the now
  live but untested view zones and the no-op status-row right alignment (R9);
  and the byte/cell ruler occlusion bug (R10). Corrected the old view-zone
  “absent” row, the scrollbar theme claim and the
  `shouldFillLineOnLineBreak` omission claim; updated the affected Group 1/2
  verdicts to P.
- Full-file render-audit completion (review only; no code changes and no
  build/test run): read 164 render-relevant local files (~100k lines) against
  the pinned upstream and added Group 2b (C/V/T/W/E/D/O findings). The pass found the
  layout/wrapping compute never called in production, ignored
  scrollBeyondLastLine/padding/scrollBeyondLastColumn, unreachable custom
  line heights, ignored renderValidationDecorations, content-widget rebuild/
  fallback/off-screen-focus gaps, the preview caret never shown, overlay
  widgets ignoring the top inset and the search header covering them, block
  and search-form DOM rebuilt per frame, inert `editor.rulers`, first-row-only
  gutter decorations and invented `↪`/`~` glyphs, secondary-cursor/theme and
  font-info mistakes, suggest/inlay/sticky interaction gaps, missing codelens/
  lightbulb/parameter-hints/rename/message/peek/zone/goto/folding/bracket/
  word/snippet decorations, ghost-text/anchor-select render debt, diff
  deletion-revert/multi-diff scrollbar/unchanged-region/inline-gutter/toolbar
  gaps, and a large option/theme mapping gap. Corrected R1-R10 citations and
  overly broad claims; glyph margin is P; the old Work log F promotions are
  superseded.

## Next slice

The diff-view verdict is backed by the dedicated November 27 audit and
verification index. Other terminal adaptations are tracked in their **T** rows,
such as the separate pinned-tab row and browser menu/accessibility surfaces.
Reopen a verdict when an implementation or regression exposes a missing
portable behavior; fixed-cell geometry alone is not a reason to leave such a
gap unported.

The editor render-boundary review is recorded in Group 2a (R1-R10) and the
full-file completion in Group 2b (C/V/T/W/E/D/O). No fixes were made in either
pass. The highest-value next slices are: C1/C2 (layout-info compute and scroll
geometry), V1 (rulers mapping), T1/T2 (preview caret and overlay inset/header),
W2/W5/W8 (suggest/inlay session policy), E (the unported contribution
widgets), D1/D2 (deletion revert and multi-diff scrollbar), then the remaining
V/T/W/D chrome gaps. Add the focused tests listed in each finding and re-run
`zig build test` plus the editor view tests; this review did not run them.
