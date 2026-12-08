# DOM widget migration plan

The window and focus implementation now supersedes this plan's surface
lifetimes. Workbench widgets mount elements in one window document. See
[DOM view bodies](terminal-ui.md#83-dom-view-bodies) for the current API.


**Status:** implemented through phase 6 cleanup of widget text painting;
remaining cell-native exceptions are listed below.
The conversion notes and deviations are recorded in the implementation status
at the end of this document.

**Proposed outcome.** Replace hand-painted terminal cells in UI widgets with
the in-repo DOM-like tree (`ui.Document`, `ui.Node`, `Style`, class sheets,
layout and paint), while keeping the cell backend for actual terminal content.
The work is a multi-phase program: each phase is independently reviewable and
shippable, and the terminal emulator, image protocol and final cell renderer
remain cell-based.

This document is the inventory and implementation plan for that migration. It
complements the architecture in [terminal-ui.md](terminal-ui.md),
[css.md](css.md) and [design.md](design.md).

## 1. Success criteria

- Every in-scope widget builds and updates a retained `ui` node subtree; its
  file no longer calls `grid.put*`/`drawText` for normal rendering.
- Rendered output is unchanged: existing frame/`Surface.grid()` assertions and
  new golden-frame comparisons pass.
- Focus, hover, pointer shapes, hit testing, scrolling, drag/drop and keyboard
  behavior are preserved. `editorFocus`, `editorTextFocus`, `listFocus`,
  `inputFocus`, `sideBarFocus`, `statusBarFocus`, `inQuickOpen` and viewlet
  keys are driven by real DOM focus/blur and the overlay focus scope, not by
  workbench-state approximations.
- Lists/trees keep virtualization with a fixed node budget (visible rows plus
  sticky rows only).
- `zig build`, `zig build test --summary all`, `zig build check-workbench`,
  formatting and CI pass on Linux, macOS and Windows.

## 2. Scope and exceptions

**In scope:** UI painted with `CellGrid` in workbench chrome, side bar and
panel views, list/tree rows and editor chrome.

**Exceptions that must stay cell-based** (documented in the converted files'
headers and in [terminal-ui.md](terminal-ui.md)):

- `ui/src/render/*`, `ui/src/surface.zig`, the double-buffered `CellGrid`,
  frame diff and ANSI encoder.
- The integrated terminal emulator and pty grid:
  `src/vs/workbench/contrib/terminal/browser/terminalRenderer.zig`,
  `terminalEditor.zig`, `terminalViewHost.zig`,
  `src/vs/editor/browser/widget/codeEditor/terminalEditorView.zig` content.
- Kitty/sixel image placement (`ui/src/image/*`, the image cells of
  `imagePreviewPane.zig`).
- The cell-border protocol and rounded pane frames (`ui/src/render/cell.zig`,
  workbench frame painting). Sashes may gain DOM hit nodes only if the cell
  border protocol is unaffected.
- Editor text lines, view zones, find/suggest/hover/rename/message/peek,
  Markdown preview, image-preview chrome, quick-input list, status bar items,
  side bar/panel titles and view-pane headers. These are already DOM; phase 0
  verifies this list rather than converting it.

## 3. Current state

The workbench already has a DOM document for parts and editor groups: the
surface passed to `TerminalWorkbench.init` owns the workbench main DOM
(`renderWorkbench`) and editor group DOM, and `paintEditorGroups` paints that
surface into the frame. Cell painters currently draw over it at fixed slots in
`renderFrame`/`paintOverlaysAndStatus`. The migration moves their content into
the same DOM and shrinks the manual cell pass to terminal/image/border content
and a dedicated overlay layer.

Already DOM (no conversion): editor view lines and view zones, find, suggest,
hover, rename, message, peek, editor group layout and watermark, Markdown
preview, image-preview chrome, status bar items, side bar/panel title rows,
view-pane headers, quick-input list, accessible diff viewer and the content
hover status bar.

## 4. Inventory

### 4.1 Workbench chrome and overlays

| Widget | Files | Notes |
| --- | --- | --- |
| Activity bar | `src/vs/workbench/browser/parts/activitybar/activitybarPart.zig` | icons, badges, hover, drag destinations |
| Editor tab strip | `src/vs/workbench/browser/parts/editor/multiEditorTabsControl.zig`, `editorTabsControl.zig`, `editorGroupView.zig` (`dom.title` node) | overflow ellipsis, close/dirty cells, drag/drop, context menu, double-click |
| Breadcrumb bar | `src/vs/base/browser/ui/breadcrumbs/breadcrumbsWidget.zig` | items, icons, separators, overflow |
| Breadcrumb picker | `src/vs/workbench/browser/parts/editor/breadcrumbsPicker.zig` | anchored tree popup; depends on the DOM tree host |
| Panel and terminal tabs | `src/vs/workbench/contrib/terminal/browser/terminalTabsList.zig`, `terminalTabbedView.zig`, `panelPart.zig` remaining row paint | tabs, actions, drag/drop |
| Notifications | `src/vs/workbench/browser/parts/notifications/notificationsList.zig`, `notificationsCommands.zig` | toasts/list, severity icons, buttons, wrapped text |
| Context menu | `ui/src/widgets/contextmenu.zig` | currently deliberately outside DOM; submenus, keyboard, focus restore |
| Dialog | `ui/src/widgets/dialog.zig` | modal, wrapped text, button rows, focus trap |
| Drag/drop ghost | `ui/src/widgets/drag_drop.zig`, `src/vs/workbench/browser/parts/editor/editorDropTarget.zig` | overlay rectangles and drop zones |
| Status bar row completion | `statusbarPart.zig`, `statusbarItem.zig` | items are DOM; remove the remaining row painter |
| Sashes and frames | workbench layout/sash code | keep cell-border frames; optional DOM sash hit nodes |

### 4.2 Views and list/tree rows

| View | Files | Notes |
| --- | --- | --- |
| List/tree core | `src/vs/base/browser/ui/list/{list,listView,listWidget,listScrollbarTerminal}.zig`, `src/vs/base/browser/ui/tree/{abstractTree,asyncDataTree,compressibleObjectTree,dataTree,indexTree,objectTree}.zig` | virtualized rows, scrollbar, sticky; prerequisite for every view |
| Explorer | `src/vs/workbench/contrib/files/browser/views/explorerView.zig`, `explorerViewer.zig` | compressed tree, filter/reveal, sticky, file icons |
| Outline | `src/vs/workbench/contrib/outline/browser/outlinePane.zig` | tree |
| Search results | `src/vs/workbench/contrib/search/browser/searchViewTerminal.zig`, `searchResultsView.zig` | tree rows/highlights; search input `searchWidget.zig` is already DOM |
| Source Control | `src/vs/workbench/contrib/scm/browser/scmViewPane.zig`, `scmHistoryViewPane.zig` | groups/rows/buttons; the commit input is already DOM |
| Problems | `src/vs/workbench/contrib/markers/browser/markersView.zig` | grouped tree |
| Output | `src/vs/workbench/contrib/output/browser/outputView.zig` | text rows and scroll |
| Testing | `src/vs/workbench/contrib/testing/browser/testingExplorerView.zig`, `testResultsView/testResultsViewContent.zig`, `testResultsView/testResultsOutput.zig`, `testingOutputPeek.zig` | trees, output, peek |
| Extensions | `src/vs/workbench/contrib/extensions/browser/extensionsList.zig`, `extensionsViews.zig`, `extensionsViewlet.zig`, `extensionEditor.zig` | mixed DOM search box with cell list/editor |
| Bulk edit preview | `src/vs/workbench/contrib/bulkEdit/browser/preview/bulkEditTree.zig`, `bulkEditPane.zig` | tree |
| Multi-diff file list | `src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorFileList.zig` | list |
| Extension tree views | `src/vs/workbench/browser/parts/views/treeView.zig` | generic `AsyncDataTree` view |
| Accessibility view | `src/vs/workbench/contrib/accessibility/browser/accessibleView.zig` | text/rows |

### 4.3 Editor chrome

| Widget | Files |
| --- | --- |
| Diff gutter | `src/vs/editor/browser/widget/diffEditor/features/gutterFeature.zig` |
| Diff overview ruler | `src/vs/editor/browser/widget/diffEditor/features/overviewRulerFeature.zig` |
| Moved-blocks lines | `src/vs/editor/browser/widget/diffEditor/features/movedBlocksLinesFeature.zig` (verify the DOM portion) |
| Remaining diff-widget cell paths | `src/vs/editor/browser/widget/diffEditor/diffEditorWidget.zig` |

Editor line numbers, margin, view lines, decorations and the non-diff overview
ruler are already DOM or view-part DOM. Phase 5 audits them and leaves them
alone.

### 4.4 Host, mixed and audit-only files

These are not widgets in their own right but currently contain cell painting or
layout helpers and must be audited in phase 0:

- `src/tui/workbench.zig`, `src/tui/workbenchWindow.zig` — compositor,
  `paintSidebarContents`, `paintEditorGroups`, `paintOverlaysAndStatus`,
  pointer/status overlays, tab drag images.
- `src/tui/editorView.zig` — editor surface host and terminal input; keep cell
  content paths.
- `src/vs/workbench/browser/quickaccess.zig` — quick-pick host render; the
  list itself (`quickInputList.zig`) is DOM.
- `src/vs/workbench/browser/parts/views/viewPane.zig`,
  `viewPaneContainer.zig` — headers are DOM; body rendering is delegated to
  each view.
- `src/vs/workbench/browser/parts/sidebar/sidebarPart.zig`,
  `panelPart.zig`, `statusbarPart.zig` — title/items already DOM; remaining
  frame/row painting.
- `src/vs/workbench/contrib/markdown/browser/markdownPreview.zig`,
  `mediaPreview/browser/imagePreviewPane.zig`,
  `hover/browser/contentHoverStatusBar.zig`,
  `diffEditor/components/accessibleDiffViewer.zig`,
  `platform/quickinput/browser/quickInputList.zig` — already DOM or DOM plus
  image cells; verify.
- `src/vs/workbench/api/browser/extensionHostAdapter.zig` — custom-editor cell
  surfaces, not a workbench widget.
- `src/vs/workbench/contrib/search/browser/searchWidget.zig` — already DOM.
- Tests, benchmarks and fixture renderers under `test/` directories are out of
  scope except where they assert the converted behavior.

## 5. Target architecture

### 5.1 One UI surface and a deterministic paint order

The surface passed to `TerminalWorkbench.init` (currently named
`editor_surface`) is the workbench UI surface: it already owns the part
containers from `renderWorkbench` and the editor group DOM. Converted widgets
become retained nodes under the existing part containers, the editor group's
`title`/breadcrumb nodes, or per-view body nodes.

The frame order becomes:

1. fill the background;
2. paint the workbench UI surface (`paintInto`): parts, chrome, tabs,
   breadcrumbs, lists/trees, editor text lines, status bar, notifications;
3. paint cell content into its DOM-reserved rectangles: terminal emulator,
   kitty images, cell-border frames;
4. paint the dedicated overlay surface: context menu, dialog, breadcrumb
   picker, drag ghost, quick-pick menus;
5. encode the frame diff.

Each converted widget removes its manual call from `paintSidebarContents`,
`paintEditorGroups` or `paintOverlaysAndStatus` in the same change. Transparent
DOM nodes reserve holes for cell content. Phase 0 verifies the current paint
order and establishes this order with frame tests before any widget moves.

### 5.2 Reusable DOM list/tree row host

Add a widget in `ui/src/widgets/` (working name `list_view_dom.zig`) with:

- a clipped viewport, a scrolled content node and recycled absolute row nodes
  at `top = index * row_height - scroll_top`;
- a sticky-row overlay;
- a row-template API (`create`, `update`, `dispose`) shaped like upstream
  `IListRenderer`, with one-cell rows (no measurement engine is needed);
- selection, focus and hover classes, pointer styles, wheel and scrollbar
  integration, and keyboard delegation to the existing tree logic;
- node pooling: only visible rows and sticky rows exist, and scroll/model
  updates splice or reuse nodes instead of rebuilding the document.

The `src/vs/base/browser/ui/list` and `tree` modules keep their range map,
selection, focus, scroll and model logic; only the row surface becomes DOM.
The same host serves every view and the breadcrumb picker.

### 5.3 Overlay surface, focus scopes and event routing

- Add a window-level overlay `ui.Surface` painted last (a separate surface is
  required because cell content is painted after the UI surface).
- The overlay holds a stack of popups, a modal flag and a restore-focus target.
- Keep the current host key/mouse routing to the open overlay at first; migrate
  each widget to DOM focus/events as it is converted.
- Context menu, dialog and the breadcrumb picker become absolute-positioned
  overlay nodes with `z_index` and ported class sheets. Submenu and keyboard
  semantics stay untouched.

### 5.4 CSS, classes, themes and pointer shapes

- Add a workbench CSS registry (`src/vs/workbench/browser/workbenchCss.zig`)
  registered from `renderWorkbench`, analogous to
  `src/vs/editor/browser/editorCss.zig`. Each converted file gets a disjoint
  `u16` class block and `_css.zig` sheet.
- Hand-port the matching upstream `.css` to sibling `_css.zig` files. There is
  still no CSS parser, selector engine, media query or custom-property engine;
  hover/focus/disabled states become explicit class toggles and theme variables
  are resolved at the TUI boundary.
- Set `Style.pointer` on interactive nodes and replace per-widget pointer maps
  with `Surface.elementFromPoint`/DOM listeners. Keep host drag/capture paths
  until the UI library exposes pointer capture.
- Update `docs/css.md` with every new block and sheet.

### 5.5 Focus, context keys and caret

- Drive focus context keys from DOM focus/blur and the overlay focus scope.
  This is required so VSCodeVim list bindings (`listFocus`) and `/` search
  target the focused list by DOM focus, not by the workbench's current
  state-derived approximation.
- Inputs and dialogs use the existing DOM `InputBox` and text layout.
  `cursorCell` derives from the focused node's caret instead of widget-specific
  caret code.

### 5.6 Performance and ownership

- Retained documents and node reuse; no per-frame node creation.
- Only visible rows plus sticky rows are materialized.
- Benchmarks cover list scroll/reveal, tab-strip updates, notifications and
  picker opening. The budget is no more than 5% regression against the cell
  implementations on the same revision.
- `ui/` must not import `src/`; list models stay in `src/vs/base/browser/ui`.

## 6. Phases

### Phase 0 — foundation

Add the overlay surface and focus scope, the DOM list/tree row host, the
workbench CSS registry and a golden-frame harness for current cell-painted
widgets. Establish and test the paint order. No intended user-visible change.

Exit: infrastructure tests, row-host unit tests, list-scroll benchmark and
golden snapshots pass; `check-workbench` still passes.

### Phase 1 — overlays

Convert context menu, dialog and drag/drop ghost to DOM overlay nodes. Preserve
keyboard navigation, submenus, focus restore, wrapping, button rows and drag
ghost behavior. Remove the manual overlay render calls.

### Phase 2 — chrome

Convert the activity bar, editor tab strip, breadcrumb bar, terminal/panel
tabs, notifications and the remaining status-bar row painting. Move them into
the existing part containers and editor group `title`/breadcrumb nodes; remove
the matching cell painters. Cover tab overflow/close/drag/context menu,
activity hover/badges, notification wrapping/actions and pointer shapes.

### Phase 3 — virtualized lists pilot

Convert the list/tree row surface to the DOM host and migrate the Explorer and
breadcrumb picker first. Validate compressed rows, sticky scroll, filtering,
reveal, file icons, wheel/scrollbar, hover/pointer, focus, VSCodeVim
`j/k/h/l/o`, `gg/G`, Ctrl-D/U and `/` search. Benchmark scroll and reveal.

### Phase 4 — remaining views

One change per group: Outline, Search results, Source Control
changes/history, Problems, Output, Testing, Extensions, bulk edit, multi-diff
file list, extension tree views and the accessibility view. Each removes its
row/paint code and adopts the DOM host plus ported class sheets.

### Phase 5 — editor chrome

Convert the diff gutter/overview/moved-lines and any remaining editor cell
chrome to nodes in the editor surface. Audit editor view parts and keep the
already-DOM lines, margin and overlays. Text rendering is not touched.

### Phase 6 — cleanup

Delete per-widget `drawText`/`grid.put*` helpers and manual hit-test/pointer
maps. Remove dead paint paths. Update file headers, [terminal-ui.md](terminal-ui.md),
[design.md](design.md), [css.md](css.md) and `README.md`. Run the boundary
checks and the final benchmarks.

## 7. Testing and acceptance

Per phase:

- Existing widget tests keep reading the composited `Surface.grid()`/frame.
  Add golden-frame comparisons of the old cell output and the new DOM output
  for the same theme, size, focus, hover and scroll states.
- Add node/class/style assertions for structure, focus/blur context-key
  transitions, pointer shapes, hit testing, scrolling, wrapping, overflow,
  sticky rows and drag/drop.
- Run `zig build`, `zig build test --summary all`,
  `zig build check-workbench`, `zig fmt --check` on changed files and
  `git diff --check`. CI must pass on Linux, macOS and Windows.
- Keep the performance budget in section 5.6 and record benchmark deltas in the
  phase description.
- Manual smoke coverage: Explorer navigation, Vim keys and `/`, tab
  drag/close/save dialog, context menu, breadcrumbs/picker, notifications,
  Search/SCM/Problems, and the terminal panel.
- Every phase is revertible by its own commits; there is no flag day.

## 8. Risks

- **Paint order and z-index** between the UI surface, cell content and the
  overlay surface. Golden frames must cover overlapping states.
- **Focus and context keys**: moving `listFocus` to DOM focus can change when
  Vim bindings fire. Tests must cover click, tab, quick open, search input and
  sidebar switches.
- **Virtualized row performance**: node churn, scroll jitter, sticky headers,
  compressed tree rows, wide characters and clipping.
- **CSS fidelity without selectors**: hover/focus/disabled states need
  explicit class toggles; theme re-registration must update sheets.
- **Mouse capture, drag and drop**: DOM listeners plus host drag state until
  pointer capture exists; preserve tab drag, sash resize and drop targets.
- **Cell-content holes**: terminal/image/frame content must not be overpainted
  by the UI surface; paint order needs regression tests.
- **Scale**: roughly thirty widgets and several subsystems. Phase the work and
  keep views independently shippable.

## 9. Assumptions and open decisions

- "DOM element" means the in-repo `ui` DOM-like tree, not a browser DOM.
- The terminal emulator, kitty images, cell-border protocol and final cell/ANSI
  renderer remain cell-based and are documented exceptions.
- Fixed one-cell row height is acceptable for lists and trees; no measurement
  or `getBoundingClientRect` engine is needed for the first migration.
- CSS is hand-ported to `_css.zig`; no parser or selector engine is added.
- The program is multi-phase. Phase 0 and phase 1 are the first implementation
  candidates.

## 10. Implementation status

Implemented:

- **Phase 0.** The window overlay surface (a dedicated `ui.Surface` with a
  full-viewport root), the workbench CSS
  registry (`src/vs/workbench/browser/workbenchCss.zig`), the retained DOM row
  host (`ui/src/widgets/list_view_dom.zig`, used by `ListView`), and the
  space-preserving golden-frame harness (`src/tui/test/goldenFrame.zig`) are in
  place. Frame paint order is documented and tested.
- **Phase 1 (revised for fidelity).** The breadcrumb picker, editor tab drag
  ghost and editor drop-zone preview render as overlay DOM nodes. The context
  menu and confirm dialog stay host-composited cell widgets: the browser
  `Menu` widget and dialogs are native surfaces upstream, not DOM, so making
  them DOM nodes would not be faithful. `ui.OverlayStack` was removed; the
  overlay document root is the only popup contract and document order is paint
  order.
- **Phase 2.** Activity bar, editor tab strip, breadcrumbs, breadcrumb picker,
  terminal/panel tabs, notifications and the status-bar tooltip are DOM. The
  editor tab strip keeps a retained root under the group title node; the
  status bar keeps its retained surface and moved its tooltip to DOM.
- **Phase 3.** Explorer rows use DOM templates under a `ScrollView`; shared
  `ListView`/tree views use the retained `ui.RowHost` window with the
  `DomRenderer` template contract.
- **Phase 4.** Search results, extension tree views, Outline, Problems, Output,
  Testing explorer/results, bulk edit, the multi-diff file list, the
  accessibility caption, the Extensions views and the extension editor body
  build DOM bodies. The shared `src/vs/base/browser/ui/domViewSurface.zig`
  helper owns the per-view surface (with `src/vs/base/browser/ui/domText.zig`
  for cell-budgeted text runs).
- **Phase 5.** Diff gutter/toolbar buttons, moved-block connectors, overview
  ruler lanes and the multi-diff binary placeholder build DOM nodes on a
  retained diff chrome surface; editor line grids stay cell content.

Remaining phase 6 cleanup and documented exceptions:

- The editor tab drag ghost and its drop-zone preview are DOM. The generic
  `ui.drag_drop` session still stores a cell image for non-editor consumers,
  and the side-bar view-pane drop tint (`ViewPaneContainer.paintDropOverlay`)
  remains a cell fill. The drop fill is opaque once faded in (no alpha) and the
  high-contrast outline uses a solid protocol stroke; both are stated in
  `editorDropTarget.zig`'s header.
- The integrated terminal emulator/PTY grids, kitty images and the cell-border
  frame protocol remain cell content. The accessible view's embedded editor
  grid and editor line grids are blitted as cell content.
- The TUI host `/` list-search input and empty-view placeholder are DOM
  overlays on retained `ui.Surface`s; only the compositor's base frame fill
  remains a cell operation.
- The multi-diff scrollbar thumb and empty/loading message now paint on the
  retained DOM chrome surface instead of `frame.next.putAsciiSpan`.
- Sashes and the panel/title frames keep their cell geometry. Scrolling and hit testing for all converted views remain in their
  ported owners; the DOM is the surface only.
- The quick pick was listed as "already DOM" in section 2; the audit found its
  list still cell-painted, so it was converted in phase 4 and now keeps a
  retained widget surface. Only its progress-underline fallback and native
  cell-border pen remain cell attributes.
- The SCM history graph clears graph-center cells with `putCellAt` while the
  graph strokes use the cell-border pen; that pair is part of the documented
  cell-border protocol exception.
- Host-compositor and DOM-body backdrop `fillRect`s remain cell fills under
  the DOM blit; they do not paint widget text or hit boxes.
- DOM focus-driven context keys (`editorFocus`, `listFocus`, `inputFocus`,
  viewlet keys) were not moved off the workbench focus model in this pass.
  Converted widgets declare focus/hover/pointer state, but the VSCodeVim list
  bindings and `/` search still consume
  the existing owner focus state. A follow-up should route focus/blur through
  the DOM documents and derive the context keys from them.
- The performance budget in section 5.6 was not measured against the removed
  cell implementations; the existing `benchmark:` diagnostics (workbench
  scroll, Explorer sidebar scroll, diff scroll) cover the DOM paths and stay
  available behind the `bench` build option. The Linux/macOS/Windows CI matrix
  must be run for the final commit before release.
