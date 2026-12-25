# DOM + CSS Rendering Migration Plan (Desktop Renderer Readiness)

## Goal

Ensure every UI view in `src/` (Markdown preview, editor chrome, workbench parts,
popups, and extensions) lays out and renders exclusively through the `ui`
library's DOM + CSS APIs. When a future desktop renderer is added (native pixel
layout, proportional fonts, GPU/2D canvas painting), changes should stay
confined to `ui/` (plus the thin host startup boundary in
`src/vs/workbench/electron-browser/`), with unit differences absorbed by `ui`
styles/sheets rather than rewritten in every feature.

---

## Audit Summary

The audit identified four categories of coupling that currently prevent a
drop-in desktop backend inside `ui/`:

### A. True Direct `CellGrid` Painting (Bypasses DOM Completely)

| Feature | Files | Current Mechanism |
|---|---|---|
| **Modal Dialogs** | `ui/src/widgets/dialog.zig`, `src/vs/workbench/browser/parts/dialogs/dialog.web.contribution.zig`, `dialogHandler.zig` | `window.addOverlay` (`z_index = 200`, `modal = true`) -> `target.paintDialog(dialog)` writes directly to `CellGrid` (`fillRect`, `putCodepoint`, `paintRoundedFrame`, `dimBackdrop`). |
| **Context Menus & Action Widget** | `ui/src/widgets/contextmenu.zig`, `src/vs/platform/contextview/browser/contextMenuService.zig`, `contextMenuHandler.zig`, `actionWidget.zig`, `defaultStyles.zig` | `window.addOverlay` (`z_index = 100`, `modal = true`) -> `target.paintContextMenu(popup)` writes directly to `CellGrid`. |
| **Panel Tab Drag Image** | `src/vs/workbench/browser/parts/panel/panelPart.zig`, `ui/src/widgets/drag_drop.zig`, `ui/src/window.zig` | `window.captureElement` snapshots a `CellGrid` and `window.addOverlay` (`z_index = 300`) -> `target.paintDragImage` blits it onto the frame. |
| **Legacy Scrollbar Helper** | `ui/src/widgets/scroll_view.zig` (`paintBar`) | Direct `CellGrid` `fillRect` helper, only called by `ui/tests/scrollbar.zig`. |

### B. Markdown Preview & Shared Markdown Pipeline (Fake DOM over Cell Rows)

`ui/` already supports semantic Markdown DOM layout (see
`ui/examples/markdown.zig`: `<h1>`..`<h6>`, `<p>`, `<ul>`/`<ol>`/`<li>`,
`<blockquote>`, `<hr>`, `<table>`/`<thead>`/`<tbody>`/`<tr>`/`<th>`/`<td>`,
`<details>`/`<summary>`, `<pre>`/`<code>`, `<img>` via `Node.setSrc`,
`ui.CopyButton`, and native DOM `text_selection`).

In contrast, the production Markdown stack:
- `src/vs/editor/common/markdown/markdownTerminalRenderer.zig`
- `src/extensions/markdown-language-features/src/preview/documentRenderer.zig`
- `src/extensions/markdown-language-features/src/preview/previewTerminal.zig`
- `src/extensions/markdown-language-features/preview-src/index.zig`
- `src/vs/workbench/contrib/extensions/browser/extensionEditor.zig`
- `src/vs/editor/contrib/hover/browser/markdownHoverParticipant.zig`
- `src/vs/editor/contrib/hover/browser/markerHoverParticipant.zig`
- `src/vs/editor/contrib/suggest/browser/suggestWidgetDetails.zig`
- `src/vs/editor/contrib/message/browser/messageController.zig`
- `src/vs/workbench/contrib/preferences/browser/settingsTree.zig`

pre-wraps text via `ui.text_layout.layoutRun` / `wrapLineWithJoinsScratch`,
flattens tables via offscreen `ui.table.project`, pre-computes image cell
placements from `runtime.cellSize()`, wraps semantic tags in
`display: .contents`, mounts every visual row as a `position: .absolute`,
`height: 1` cell box, and routes link clicks, `<details>` toggles, find
highlights, and text selection through manual `(row, col)` projection math.

### C. Terminal Protocol & Representation Leakage into `src/`

1. **`cell_borders` / `ui.cell_border.Capabilities` / `Node.setDecoration`**:
   - `ui/src/render/decoration.zig` paints `.outline`, `.rule`, `.tint`, `.focus`,
     `.highlight_background`, `.stroke`, `.underline`, `.dim`, `.text_effects`
     directly into `CellGrid`.
   - Over 20 files in `src/` branch on `window.cellBorders()` /
     `border_capabilities` or call `node.setDecoration(...)` (`part.zig`,
     `layout.zig`, `panelPart.zig`, `sidebarPart.zig`, `paneCompositePart.zig`,
     `viewPane.zig`, `viewPaneContainer.zig`, `editorPart.zig`,
     `modalEditorPart.zig`, `multiEditorTabsControl.zig`,
     `breadcrumbsPicker.zig`, `editorDropTarget.zig`, `quickInputList.zig`,
     `quickAccess.zig`, `searchViewTerminal.zig`, `searchWidget.zig`,
     `scmHistoryViewPane.zig`, `scmViewPane.zig`, `explorerView.zig`,
     `outlinePane.zig`, `multiDiffEditorWithFileListWidget.zig`,
     `terminalRenderer.zig`, `terminalEditorView.zig`, `zoneWidget.zig`).
2. **`ui.cell.PaintStyle` / `packColor` / `unpackColor` / `Attr` / `snap`**:
   - Used in `themeColors.zig`, `breadcrumbsWidget.zig`,
     `breadcrumbsControl.zig`, `multiEditorTabsControl.zig`, `explorerView.zig`,
     `imagePreviewPane.zig`, `terminalRenderer.zig`, `listView.zig`,
     `abstractTree.zig`, `quickInputList.zig`, `diffEditorWidget.zig`,
     `layout.zig`.
3. **`ui.image.Runtime` / `CellSize` / kitty 297-cell caps**:
   - Threaded through `terminalWorkbench.zig`, `editorService.zig`,
     `editorGroupView.zig`, `editorPane.zig`, `editorRestoration.zig` and
     consumed directly in `previewTerminal.zig`, `documentRenderer.zig`,
     `imagePreviewPane.zig`, `terminalImage.zig`, `imageViewer.zig`,
     `extensionEditor.zig`, `extensionsWidgets.zig`, `diagramZoom.zig`,
     `mermaid-markdown-features/preview-src/markdown/index.zig`.
4. **Hardware caret & `ui.screen.CursorShape`**:
   - Direct `doc.text_cursor` writes and `ui.screen.CursorShape` in
     `terminalEditorView.zig`, `listSearch.zig`, `terminalRenderer.zig`.
5. **Manual `BoxTree` invalidation bypass**:
   - `RetainedViewPartHost` (`editorBrowser.zig`, `terminalEditorView.zig`,
     `margin.zig`, `editorScrollbar.zig`, `contentWidgets.zig`,
     `overlayWidgets.zig`, `viewZones.zig`) disables automatic DOM invalidation
     (`tree.setAutoInvalidate(false)`).

### D. Manual Cell-Arithmetic Layout ("Fake DOM")

Views that construct `ui.Node`s but still perform their own layout with
`position: .absolute`, `ui.text.width`/`doc.measureText`, manual string
slicing/wrapping, and glyph frames (`╭─╮│╰─╯`, `█▀▄`):

- `src/vs/base/browser/ui/domText.zig` and its 7 callers (`listSearch.zig`,
  `repl.zig`, `statusbarPart.zig` tooltip, `terminalTabsList.zig`,
  `terminalTabbedView.zig`, `panelPart.zig`, `viewFilter.zig`).
- Workbench chrome/popups: `activitybarPart.zig`, `multiEditorTabsControl.zig`,
  `breadcrumbsWidget.zig`, `breadcrumbsControl.zig`, `breadcrumbsPicker.zig`,
  `quickInputList.zig`, `modalEditorPart.zig`, `editorGroupWatermark.zig`,
  `notificationsList.zig`, `notificationsViewer.zig`, `treeView.zig`
  (`setCellRun`), `viewPaneContainer.zig`.
- Workbench views: `extensionEditor.zig`, `extensionsViews.zig`,
  `settingsEditor2.zig`, `settingsTree.zig`, `searchViewTerminal.zig`,
  `searchWidget.zig`, `scmViewPane.zig`, `scmHistoryViewPane.zig` (hover/badge),
  `explorerView.zig` (rename validation), `outlinePane.zig`, `markersView.zig`,
  `bulkEditPane.zig`, `bulkEditTree.zig`, `multiDiffEditorFileList.zig`,
  `accessibleView.zig`, `imagePreviewPane.zig`.
- Editor widgets & diff/multi-diff: `diffEditorChromeSurface.zig` (`Canvas`
  cell-by-cell emitter for diff gutter, overview ruler, toolbar, moved-block
  lines), `referencesWidget.zig`, `contentHoverRendered.zig`,
  `contentHoverStatusBar.zig`, `gotoErrorWidget.zig`, `peekView.zig`,
  `suggestWidgetDetails.zig`, `findWidget.zig`, `colorPickerWidget.zig`,
  `stickyScrollWidget.zig`, `ghostText.zig`, `messageController.zig`,
  `accessibleDiffViewer.zig`, `renderLines.zig`, `diffEditorItemTemplate.zig`,
  `multiDiffEditorWidgetImpl.zig`, `terminalEditorView.zig` (`status_right_box`),
  `viewLine.zig`, `margin.zig`, `editorScrollbar.zig`.

---

## Phased Migration Plan

### Phase 0: Backend-Agnostic `ui/` Primitives (Prerequisite / Incremental)

Add or refine minimal CSS/DOM capabilities in `ui/` as needed by later phases:
- **Stacking & backdrops**: Use `z_index` DOM layers (`position: .fixed` /
  `position: .absolute` at viewport root) and a backend-agnostic dimmed backdrop
  style (or translucent `background` / `opacity`) rather than `CellGrid`
  overlays.
- **Borders & outlines**: Express borders/rounded corners/outlines through
  `ui.Style` (`border`, `border_style = .rounded`, `border_color`, `outline`);
  let `ui/src/render/paint.zig` internally choose cell-border protocol vs
  box-drawing glyphs so `src/` never queries `border_capabilities`.
- **Images**: Keep `ui.image.Runtime` and `CellSize` inside `ui.Window` /
  `ui.Document`. Use `Node.setSrc` / `Node.setImageBytes` + CSS sizing
  (`width`, `height`, `max_width`) and clamp kitty placements inside
  `ui/src/terminal/image.zig`.
- **Scroll & caret**: Let `ScrollView` measure `contentNode().boundingRect()`
  when content height is layout-driven, and expose `ui.CursorShape` +
  `Node.setTextCaret` instead of `ui.screen.CursorShape` / raw `doc.text_cursor`.
- **Units**: Keep `*_css.zig` sheets as pure data so a future desktop backend
  can supply pixel/em sheets or scale `ui.Dimension` without changing widget
  logic.

---

### Phase 1: Eliminate All Direct `CellGrid` / `Window.addOverlay` Painting

**Target**: Zero `CellGrid` painting outside `ui/src/render/`. Remove
`Window.addOverlay`, `OverlayTarget`, `Window.renderWithOverlay`,
`DragSession.paintImage`, and `ScrollView.paintBar`.

Small, atomic commits:
1. **`refactor(panel): render dragged tab ghost as DOM node`**
   - Update `PanelPart` (`src/vs/workbench/browser/parts/panel/panelPart.zig`) to
     mount a retained `position: .absolute` (`z_index = 300`,
     `pointer_events = .none`) DOM ghost node on the document root (matching
     `editorDropTarget.zig`) instead of `window.captureElement` +
     `window.addOverlay` + `target.paintDragImage`.
   - Remove `DragImage`, `setDragImage`, `setDragImageFromGrid`, `dragImage`,
     and `paintImage` from `ui/src/widgets/drag_drop.zig` (keeping
     `dragImageOrigin` for DOM ghost placement).
2. **`refactor(ui): render Dialog widget through DOM and CSS`**
   - Convert `ui/src/widgets/dialog.zig` to mount/update a DOM subtree inside
     the `ui.Document` root (`z_index = 200`): full-viewport dimmed modal
     backdrop (`display: .flex`, `justify_content: .center`,
     `align_items: .center`), centered bordered dialog card (`display: .flex`,
     `flex_direction: .column`, `border_style = .rounded`), severity icon +
     wrapping message/detail `<p>` elements, and focusable `<button>` nodes
     (vertical stack or compact horizontal flex row when viewport height is
     tight).
   - Keep `Dialog.handleKey`, `Dialog.handleMouse`, `Dialog.pointerAt`,
     `Dialog.buttonRect`, and `Dialog.layout` working from real DOM node
     `boundingRect()` (plus an internal `Window` shim only if legacy standalone
     `Dialog.render(grid)` tests still exercise it, or migrate those tests to
     `Window.paintFrame()`).
   - Update `DialogHandlerContribution`
     (`src/vs/workbench/browser/parts/dialogs/dialog.web.contribution.zig`) to
     mount/unmount `dialog` onto `window.document()` instead of calling
     `window.addOverlay`.
3. **`refactor(ui): render ContextMenu widget through DOM and CSS`**
   - Convert `ui/src/widgets/contextmenu.zig` to mount/update each open menu
     level as a DOM `div` (`position: .absolute`, `z_index = 100`,
     `border_style = .rounded`, flex column) with flex-row menu item nodes
     (check/radio indicator, label with `flex_grow: 1` + `text_overflow: .ellipsis`,
     accelerator / submenu arrow) and `<hr>` separators, scrolled/clamped via
     DOM nodes.
   - Update `ContextMenuService`
     (`src/vs/platform/contextview/browser/contextMenuService.zig`) to
     mount/unmount the DOM menu onto `window.document()` instead of calling
     `window.addOverlay`. (Automatically migrates `ActionWidgetService`.)
4. **`refactor(ui): remove Window.addOverlay and ScrollView.paintBar`**
   - Delete `Window.addOverlay`, `Window.removeOverlay`, `OverlayLayer`,
     `OverlayTarget`, `OverlayRegistration`, `Window.renderWithOverlay`,
     `Window.captureElement`, and `ScrollView.paintBar`.
   - Replace `Window.hasModalOverlay()` with a DOM modal-layer attribute or
     `Document.activeModalRoot()` so `dispatchMouseAt` still blocks backdrop
     interaction during modal dialogs/menus without any `CellGrid` overlay hook.

---

### Phase 2: Migrate Markdown Preview & Shared Markdown Rendering to Real DOM+CSS

**Target**: Markdown preview, Extension Editor README/changelog, and Markdown
hovers build a real semantic DOM tree and let `ui`'s layout engine handle block
flow, inline wrapping, lists, tables, `<details>`, `<img>`, and selection.

Small, atomic commits:
1. **`feat(markdown): add semantic DOM builder and stylesheet`**
   - Add a `markdown_css.zig` stylesheet (registered in `editorCss.zig` /
     `workbenchCss.zig` with a disjoint class-ID range documented in
     `docs/css.md`) defining heading, paragraph, blockquote, code block, inline
     code, link, table, list, rule, and disclosure styles.
   - Add a semantic DOM builder (`buildDom` in
     `src/vs/editor/common/markdown/markdownDomRenderer.zig` or beside
     `markdownTerminalRenderer.zig`) that walks the parsed `markdown-zig` +
     `html.zig` AST and directly appends real `ui.Node` elements (`h1`..`h6`,
     `p`, `ul`/`ol`/`li`, `input[type=checkbox]`, `blockquote`, `hr`,
     `table`/`thead`/`tbody`/`tr`/`th`/`td`, `details`/`summary`,
     `pre`/`code` with TextMate-tokenized `<span>` children + `ui.CopyButton`,
     `a`, `strong`, `em`, `del`, `kbd`, `q`, `sup`, `br`, `img` via `setSrc`).
   - Stamp `data-line`, `data-source-end-line`, `data-block-id`, and `id`
     (heading anchor) on rendered block elements so scroll-sync and active-block
     highlighting work from `node.boundingRect()`.
2. **`refactor(markdown): migrate scroll-sync to DOM bounding rects`**
   - Adapt `src/extensions/markdown-language-features/preview-src/scroll-sync.zig`
     to accept a DOM-backed block geometry list collected from
     `node.boundingRect()` after `window.ensureLayout()`, matching upstream
     `scroll-sync.ts`.
3. **`refactor(markdown): migrate MarkdownPreview to semantic DOM+CSS`**
   - Update `previewTerminal.zig` to mount the semantic DOM tree inside
     `ui.ScrollView` (sized via `content_root.boundingRect().h`), removing
     row-by-row `position: .absolute` mounting, `display: .contents` wrappers,
     manual `document.linkAt(row, col)`, manual `toggleDisclosure(row, col)`,
     and manual `appendImageNodes` placement.
   - Use DOM `<a>` click listeners, native `<details>` `.toggle` listeners,
     native `ui.CopyButton`, native DOM `user_select = .text` selection/copy,
     and CSS-laid-out Mermaid diagram wrappers (`overflow: .hidden`, flex
     centering, flex zoom toolbar, `<img>` sized by CSS dimensions).
   - Move kitty's `297`-cell cap out of `diagramZoom.zig` into
     `ui/src/terminal/image.zig`.
4. **`refactor(extensions): migrate ExtensionEditor Markdown to semantic DOM`**
   - Update `src/vs/workbench/contrib/extensions/browser/extensionEditor.zig` to
     mount README, changelog, and additional-details Markdown through the new
     semantic DOM builder inside its retained `ui.ScrollView`s.
5. **`refactor(editor): migrate Markdown hovers and details to semantic DOM`**
   - Migrate `markdownHoverParticipant.zig`, `markerHoverParticipant.zig`,
     `suggestWidgetDetails.zig`, `messageController.zig`, and `settingsTree.zig`
     off `markdown.wrapLine` + `position: .absolute` rows onto the semantic DOM
     builder, and retire `documentRenderer.zig` and `markdownTerminalRenderer.zig`'s
     pre-wrapped `Dom.mountRow` path.

---

### Phase 3: Remove Terminal Capability & Protocol Leakage from `src/`

Small, atomic commits:
1. **Absorb `Node.setDecoration` into `ui.Style` + `ui/src/render/paint.zig`**:
   - Add `outline`, `opacity`/`Color.a` (rgba), and `border_style` handling to
     `ui.Style` and teach `paint.zig` to automatically emit `cell_border`
     strokes/rounded corners when supported, falling back to box-drawing glyphs
     or borders internally.
   - Remove `cell_borders` / `border_capabilities` / `native_outline` /
     `setDecoration` calls across workbench parts, `quickInputList`,
     `searchViewTerminal`, `scmHistoryViewPane`, `scmViewPane`, `explorerView`,
     `modalEditorPart`, `multiEditorTabsControl`, `breadcrumbsPicker`,
     `editorDropTarget`, `zoneWidget`, and `terminalEditorView`.
2. **Eliminate `ui.cell.*` (`PaintStyle`, `packColor`, `unpackColor`, `Attr`) from `src/`**:
   - Convert `themeColors.zig`, `breadcrumbsWidget.zig`,
     `breadcrumbsControl.zig`, `multiEditorTabsControl.zig`, `explorerView.zig`,
     and `imagePreviewPane.zig` to `ui.Color` / `ui.Style`.
3. **Hide `ui.image.Runtime` and `CellSize` inside `ui.Window`**:
   - Remove `*ui.image.Runtime` parameters from `editorService`,
     `editorGroupView`, `editorPane`, `editorRestoration`, `imagePreviewPane`,
     `extensionEditor`, and `extensionsWidgets`.
   - Convert `imagePreviewPane.zig` + `imageViewer.zig` to `<img>` + CSS zoom
     inside `ScrollView` (removing `terminalImage.zig` and `297`-cell caps).
4. **Abstract text caret API**:
   - Export `ui.CursorShape` and `Node.setTextCaret(...)`; remove
     `ui.screen.CursorShape` and direct `doc.text_cursor` writes from
     `terminalEditorView.zig`, `listSearch.zig`, and `terminalRenderer.zig`.

---

### Phase 4: Retire `domText.zig`, `setCellRun`, and Manual Cell Layout

Migrate remaining `position: .absolute` + `ui.text.width` views to CSS flex /
block / inline layout + `text_overflow: .ellipsis` + `*_css.zig` sheets:

1. **Retire `domText.zig`** (migrate `listSearch`, `repl`, `statusbarPart`
   tooltip, `terminalTabsList`, `terminalTabbedView`, `panelPart`, `viewFilter`).
2. **List & tree row templates -> flex rows**: `treeView.zig` (delete
   `setCellRun`), `extensionsViews.zig`, `scmViewPane.zig`,
   `searchViewTerminal.zig`, `outlinePane.zig`, `markersView.zig`,
   `bulkEditTree.zig`, `multiDiffEditorFileList.zig`, `referencesWidget.zig`.
3. **Workbench chrome & popups -> flex/block**: `activitybarPart.zig`,
   `editorGroupWatermark.zig`, `modalEditorPart.zig`,
   `multiEditorTabsControl.zig`, `breadcrumbsWidget.zig` / `breadcrumbsControl.zig`
   / `breadcrumbsPicker.zig` (delete `buildGlyphFrame`), `quickInputList.zig`
   (flex chrome + DOM listeners), `notificationsList.zig` /
   `notificationsViewer.zig` (delete offscreen measurement `Document`).
4. **Complex panes & editor overlays -> flex/block**: `settingsEditor2.zig` /
   `settingsTree.zig`, `extensionEditor.zig` header/navbar/subtitle,
   `searchWidget.zig` / `findWidget.zig` (flex `InputBox`),
   `contentHoverRendered.zig` / `contentHoverStatusBar.zig`,
   `gotoErrorWidget.zig` (`ScrollView`), `peekView.zig`, `accessibleView.zig`,
   `bulkEditPane.zig`, `explorerView.zig` validation message,
   `diffEditorItemTemplate.zig` / `multiDiffEditorWidgetImpl.zig`,
   `diffEditorChromeSurface.zig`.

---

### Phase 5: Editor Core Virtualization & Automated Boundary Enforcement

1. **Editor view parts**:
   - Move `terminalEditorView.zig`'s `status_right_box` to flex.
   - Preserve half-cell thumb precision in `editorScrollbar.zig` (using `█`/`▀`/`▄`
     half-height blocks on the terminal backend so the thumb stays accurate to
     half-row resolution; if abstracted into `ui/`, keep the terminal backend's
     half-block renderer while letting a desktop backend draw sub-pixel rects).
   - Encapsulate partial-subtree virtualization behind a `ui` virtual-viewport
     contract instead of `BoxTree.setAutoInvalidate(false)` in `src/`.
2. **CI Guardrail (`zig build check-workbench`)**:
   - Extend `scripts/check-workbench.zig` to fail if non-host `src/` files
     import or call `ui.cell`, `ui.cell_border`, `ui.ansi`, `ui.screen`,
     `ui.image.Runtime`, `Window.addOverlay`, `Node.setDecoration`, or
     `domText`.

---

## Implementation Status

All five phases have been implemented on `main` in small atomic commits:

- **Phase 1 (Complete)**: Removed all direct `CellGrid` painting outside
  `ui/src/render/`. `PanelPart` tab drag ghosts, `ui.Dialog`, and
  `ui.ContextMenu` render through DOM + CSS; `Window.addOverlay`,
  `OverlayTarget`, `DragSession.paintImage`, and `ScrollView.paintBar` are
  deleted.
- **Phase 2 (Complete)**: Added `markdown_css.zig` + `markdownDomRenderer.zig`,
  migrated `scroll-sync.zig`, Markdown preview (`previewTerminal.zig`),
  `extensionEditor.zig`, `markdownHoverParticipant.zig`,
  `markerHoverParticipant.zig`, `suggestWidgetDetails.zig`, and
  `messageController.zig` to semantic DOM + CSS, and centralized the kitty
  `max_grid_cells` cap in `ui/src/terminal/image.zig`.
- **Phase 3 (Complete for non-host `src/`)**: Removed `ui.cell.PaintStyle` /
  `packColor` / `unpackColor` (except `terminalRenderer.zig`'s VT ABI color
  unpacking), exposed `ui.CursorShape` + `Node.setTextCaret`, moved protocol
  border capability branching (`cell_border.Capabilities`, `Segment`, `Joint`)
  into `ui/src/render/decoration.zig` (`hairline`, `indent_guide`,
  `graph_connector`, `rounded_frame`, `rounded_focus_ring`, `focus_ring`,
  `progress_underline`), deleted `buildGlyphFrame` in pickers, and exposed
  `imageRuntime` via `ui.Window`/`ui.Document`.
- **Phase 4 (Complete for targeted chrome/lists/overlays)**: Retired
  `domText.zig` and `treeView.zig`'s `setCellRun`; converted `treeView`,
  `outlinePane`, `markersView`, `bulkEditTree`, `bulkEditPane`,
  `multiDiffEditorFileList`, `referencesWidget`, `modalEditorPart`,
  `gotoErrorWidget`, `contentHoverStatusBar`, `accessibleView`, and
  `extensionsViews` to flex/block DOM layout.
- **Phase 5 (Complete)**: Converted `terminalEditorView.zig`'s fallback status
  row to flex (`justify_content: .space_between`), preserved half-height block
  thumbs (`█`/`▀`/`▄`) in `editorScrollbar.zig`, encapsulated all `BoxTree`
  virtualization/hit-testing/inline-fragment queries behind `ui.Window`
  methods (`editorBrowser.zig`, `terminalEditorView.zig`, `contentWidgets.zig`,
  `overlayWidgets.zig`, `panelPart.zig`, `notificationsList.zig`), and extended
  `scripts/check-workbench.zig` (`zig build check-workbench`) to enforce these
  boundaries in CI.

### Intentional Terminal Boundaries Remaining
- `src/vs/editor/browser/viewParts/editorScrollbar/editorScrollbar.zig`:
  retains `█`/`▀`/`▄` half-height block glyphs for vertical thumb accuracy on
  the terminal backend.
- `src/vs/workbench/contrib/terminal/browser/terminalRenderer.zig`: unpacks
  packed VT cell colors from `terminalVtAbi` into `ui.Style`.
- `src/vs/workbench/electron-browser/` and `src/tui/`: host startup/terminal
  capability wiring (`cell_border` reply parsing, terminal I/O loop).
- Virtualized row/view-line containers (`listView`, `viewLine`, `diffEditor`,
  `quickInputList`) continue to position virtualized viewport slices by scroll
  offset while delegating internal chrome/row layout to CSS flex/block.
