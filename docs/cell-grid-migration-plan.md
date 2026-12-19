# Move framebuffer access out of Minecode views

**Proposed plan** · Minecode `d569579ea` · VS Code 1.147.0 at `e31c2e52`

**Every affected view must be a faithful, literal port of the pinned VS Code
view.** Removing framebuffer access is one acceptance criterion. A view can
already use DOM elements and still have the wrong owner, widget, event flow
or lifetime. This plan tracks both obligations.

**Status after migration.** The framebuffer-ownership migration and the
boundary enforcement described below are implemented. No view in `src/vs/` or
`src/extensions/` receives, allocates or paints into a framebuffer, and no
view test creates one. Verification results are recorded in
[the baseline notes](cell-grid-migration-baseline.md#post-migration-verification).
The per-view fidelity comparisons remain the long-lived specification: open
portable gaps listed in [the view audit](view-audit.md) and the component
notes keep their entries open, so this status does not claim the final
criterion "no open portable gaps". The retention re-audit has removed every
`ViewBody.update` call site from the view bodies, row lists, sash overlay and
terminal-output containers.

```text
View / ViewPart / list renderer → ui.Node and styles
                               → ui.Window → layout boxes → paint
                               → CellGrid → frame diff → ANSI
```

Keep [CellGrid](../ui/src/render/cell.zig) and double buffering in `ui/`.
The [window](../ui/src/window.zig) already owns rendering, and the
[workbench](../src/tui/workbench.zig) already renders one document per window.
Preserve that path. A mounted view must never allocate a second window to
render itself.

## Required evidence for every view

Use the [pinned source](https://github.com/microsoft/vscode/tree/e31c2e52f563620846caab877103f630ea361b9c)
in `vscode/` as the specification. Paths below start at `src/vs/` unless
they name an extension. The owner tables identify where to start tracing.
They do not certify that the current Zig implementations match.

1. **Trace before editing.** Read the registration, caller, TypeScript class,
   CSS, child widgets, services and upstream tests. Record the first differing
   method and its observable effect. Trace through terminal-specific filenames
   to their portable owners. Include views whose only grid reference is a test.
2. **Port missing prerequisites first.** Preserve the upstream files, classes,
   methods, dependencies, creation order and ownership. Mirror paths and
   basenames under `src/vs/` and `src/extensions/`. Keep the same list, tree,
   editor, pane and toolbar types. If a prerequisite is absent, add a separate
   buildable change for it before migrating the consumer.
3. **Follow the actual call sequence.** Match explicit and implicit defaults,
   options, branches, error paths, event order, visibility and focus, async
   cancellation, result ordering and disposal. Preserve contribution IDs,
   commands, context keys, keybindings, menu grouping and enablement. Update
   the DOM from upstream events. No polling, state fingerprints, extra render
   loops or controller logic moved into the native host.
4. **Port the visible behavior.** Reproduce element hierarchy, row and
   template reuse, classes, styles, decorations, clipping, stacking, scroll,
   hit testing, keyboard and mouse handling. Port CSS by hand to sibling
   `*_css.zig` sheets and register and test them per [CSS rules](css.md).
   A view that upstream retains must survive relayout without clearing and
   rebuilding its children. Audit `ViewBody.update` and `clearChildren` calls.
5. **Prove the correspondence.** Port relevant upstream cases under matching
   test paths and register them in the owning test root. For each discrepancy,
   add a regression that fails before the fix and passes afterward. When no
   direct upstream test exists, derive the case from the pinned call path.
   Assert event order, identity, input, focus and disposal as well as cells.
   Compare the final Zig methods against TypeScript again before closing a row.

Keep adaptations at the DOM, terminal I/O, cell geometry and UTF-16/UTF-8
boundaries. For browser-only capabilities, identify the exact unavailable
API and document the substitute in the Zig header, `docs/design.md` and
`docs/terminal-ui.md` where applicable. Track missing portable behavior as
**open**. Existing Zig behavior and old screenshots are regression evidence.
When they disagree with the pin, record why the expected behavior changes.
Preserve documented product choices such as the Open VSX provider.

Maintain one review entry per concrete view, including each member of a
grouped row below. Fill it in as the implementation lands.

| View and status | Pinned file, methods and upstream tests | Zig owners and prerequisites | Trigger → updates → disposal | Regression and result | Boundary adaptations and open gaps |
| --- | --- | --- | --- | --- | --- |
| Output · open | `outputView.ts` · `renderBody`, `setInput`, `OutputEditor`, `FilterController` | `outputView.zig` mounts the ported `Editor`/`IEditorView` via `OutputEditor`; channel documents live in `outputServices.zig`; filters use hidden areas and find decorations; `log` grammar and `log`/`Log` modes are bundled | Trace visibility, channel change, input cancellation and teardown | Direct Output view tests cover editor rendering, log tokenization, read-only options, channel switching, filtering (full and incremental), smart scroll, focus/key routing and empty state; workbench tests cover mounted focus, links, filtering and wheel scrolling | Inline `FilterViewPane` widget/more-filters menu, view-title channel dropdown, compound logs/log-entry categories and `OutputLinkProvider` underlines remain open; one-row header and click-link mouse-target adapter are terminal substitutions |

Each stage's exit checks below apply **in addition** to this review. A
portable gap keeps the affected entry open even if its grid count is zero.

## Scope and baseline

### What changed on main

Main contains the single-window renderer in `bff9520c8`. Compared with the
previous planning baseline (`9745e87dc`), the same files name `CellGrid` or
`ui.Frame`. The main changes affect **how views receive input** and **which
editor features depend on the shared document**. Preserve these paths while
moving painting out of views.

| Already present at `d569579ea` | Remaining migration work |
| --- | --- |
| `089a3f293` adds pointer capture, synthetic key dispatch and inherited `pointer_events` to `ui/`. | Use these primitives for interaction tests. Keep capture, focus, default actions and hit testing in the UI library. |
| `fbcc7191e` routes input through mounted bodies, pane headers, rows, tabs and sashes. | Remove the paint targets while keeping the listeners and the DOM nodes they belong to. Verify each owner against the pin. |
| Editor contributions now include color swatches and pickers, linked editing, drag and drop, middle scrolling, overlays and Unicode highlighting. | Migrate the new color-picker test's indirect grid read. Preserve the contribution lifecycle, decorations and input paths in stage 5. See the [contribution audit](editor-contribution-ownership.md) for remaining gaps. |
| `d569579ea` separates workbench CSS IDs from the editor contribution sheets. | Keep pane headers at `0x0270`–`0x0276` and the editor drop overlay at `0x0280`. Test the combined document so later sheets cannot silently replace these styles. |

### Framebuffer inventory

These are distinct tracked files matching each literal, including comments,
inline tests, test helpers and benchmarks. The two columns overlap.

| Directory | `CellGrid` | `ui.Frame` | Either |
| --- | ---: | ---: | ---: |
| `src/vs/` | 62 | 16 | 77 |
| `src/extensions/` | 1 | 1 | 2 |
| `src/tui/` | 2 | 1 | 2 |
| Total | 65 | 18 | 81 |

The 81 files are a starting inventory. Both `src/tui/preview.zig` and
[the color-picker pointer test](../src/vs/editor/contrib/colorPicker/test/browser/colorPickerPointerMonitor.test.zig)
call `view.grid()` without naming its type. Conversely, a hit in the Markdown
document renderer is a comment about a test assertion. Reproduce the inventory
and check indirect uses before each stage.

```sh
git grep -lF -e 'CellGrid' -e 'ui.Frame' -- src
git grep -nE '\.(grid|frame|paintInto|paintElementInto|paintFrame)\(|[.]next[.]|skipCellRow' -- src
```

| Observed dependency | What needs to change |
| --- | --- |
| [ViewBody.paint](../src/vs/base/browser/ui/viewBody.zig) accepts an optional grid. Live Explorer passes `null` while its tests supply a grid. | Mount the same DOM in both cases. Let tests paint their window after the update. |
| [List contracts](../src/vs/base/browser/ui/list/list.zig) expose both cell rows and DOM templates. Explorer and Outline register `skipCellRow`. | Complete the shared DOM list and tree lifecycle, then delete the cell callbacks. |
| [Tab.paint](../src/vs/workbench/browser/parts/editor/editorPane.zig) passes an optional frame through several vtables. Some panes ignore it and others pass `&target.next` to children. | Migrate pane implementations, callers and vtables together. Include the Markdown extension. |
| [PanelPart.buildDragImage](../src/vs/workbench/browser/parts/panel/panelPart.zig) draws glyphs into a grid during a real drag. | Give the drag session the source element and let the UI library capture the image. |

## Delivery order

Start with **stage 1**, then port the common contracts in **stage 2**.
Each checkbox is a reviewable change or a small series.
Keep each commit buildable by changing an API, its callers and its tests
together. Remove each obsolete path as soon as its final consumer moves.

| Stage | Deliverable | Depends on |
| --- | --- | --- |
| 1 | Window-based test fixtures and a dependency baseline | Existing single-window workbench |
| 2 | Shared widget, pane and editor prerequisites | 1 |
| 3 | Workbench parts, Quick Input and shared controls | 2 |
| 4 | Contribution views, including Explorer and Outline | 2, 3 |
| 5 | Editor, diff and preview panes | 2, 3 |
| 6 | Panel drag and drop | 3 |
| 7 | Delete remaining bridges and enforce the boundary | 2–6 |

Stages 4–6 can land separately. Keep `ViewBody.paint` available only while
unmigrated callers require it. Avoid adding replacement wrappers
that forward a grid, hide it in a context or call a painter from a view.

### 1. Make tests exercise the mounted window

- [x] Record the current layer test results and representative frames before
  changing production code. Include narrow and resized windows, wide glyphs,
  styled blanks, borders, overlays and the focused input cursor. Save a
  `zig build bench-tree` baseline with build mode, fixture sizes and allocator.
- [x] Start with independent fixtures in Breadcrumbs, hover, Quick Input,
  sidebar and terminal tabs. Mount into a test-owned `ui.Window`, update the
  component, call `window.paintFrame()`, then read `window.grid()`. Keep the
  window alive until assertions finish. Copy expected values needed across
  repaints because the buffers are reused.
- [x] Convert `terminalRenderer.test.zig` and its callers in
  `src/tui/workbench.test.zig` together. The terminal renderer already emits
  DOM runs. Preserve emulator scrollback, cursor and focus assertions.
  Make `goldenFrame.zig` and workbench snapshot helpers take the owning window
  or read-only test output. Keep the terminal emulator's own model intact.
- [x] Record remaining production symbols and test-only uses separately for
  the boundary check in stage 7. Include inline tests, helper functions and
  extension-host fixtures. Check each stage's diff for new dependencies.
- [x] Reuse the input regressions already on main. Run the capture and
  synthetic key cases in [event.zig](../ui/tests/event.zig), hit testing in
  [box.zig](../ui/tests/box.zig), mounted body and sash capture in
  [viewPaneContainer.test.zig](../src/vs/workbench/test/browser/parts/views/viewPaneContainer.test.zig),
  and tab focus across redraw and key bubbling in
  [workbench.test.zig](../src/tui/workbench.test.zig). Record the actual
  results before migration. The presence of a test alone gives no pass result.

**Exit** — Run `zig build ui-test`, `zig build test-base`, `zig build test-editor`,
`zig build test-platform`, `zig build test-terminal` and `zig build test-tui`.
The converted fixtures never supply a writable target. Assertions still
cover text, style, geometry and cursor state. Tests tied to a view API
that still takes a grid move with that API in the following stages.

### 2. Port the shared view contracts before their consumers

This is the largest behavior change. Follow pinned `base/browser/ui/list/list.ts`
and `listView.ts`, then `tree/abstractTree.ts` (`TreeRenderer` and
`StickyScrollWidget`), the concrete trees and their upstream tests.

- [x] **Lists.** Compare `listWidget.ts`, `listView.ts` and `rowCache.ts` with
  [ListView.renderDom](../src/vs/base/browser/ui/list/listView.zig)
  and [ui.RowHost](../ui/src/widgets/list_view_dom.zig). Keep portable
  decisions in the corresponding VS Code classes. Restrict the UI helper to
  DOM and terminal primitives. Verify template
  selection, creation, element binding, recycling, element disposal and
  template disposal. Keep virtualization and scroll geometry in the list.
  Exercise Suggest and Extensions as existing DOM consumers. Retain the old
  contract only while tree consumers still require it.
- [x] **Trees.** Connect AbstractTree and IndexTree to DOM row templates.
  Cover ObjectTree, DataTree, CompressibleObjectTree and AsyncDataTree.
  The tree owns collapse state, twisties, indent guides, compressed paths,
  focus and sticky row selection. Follow `objectTree.ts` for
  `CompressibleRenderer`, compressed template calls and the sticky delegate.
  Preserve async cancellation, splice ordering and disposal.
- [x] **Row targeting.** Trace `ListView.updateItemInDOM` and
  `getItemIndexFromEventTarget` through selection and context menus. Main
  already stamps `data-index` and resolves nested targets in
  `ListWidget.eventIndex`. Compare the ancestor walk carefully. The pin
  stops at `rowsContainer` and requires containment in the scrollable
  element. Zig currently stops at `event.current_target`. Test a nested
  list and an indexed ancestor outside its rows to verify the same boundary.
  Preserve `AbstractTree.stickyRowForEvent` and
  `data-sticky-index` when moving sticky rows into shared templates.
  Recycle a row, then click its label and nested icon. Check that the new
  item receives the event, a gap selects nothing and a wheel event scrolls
  once. Coordinate-only model tests cannot prove DOM targeting.
- [x] **Workbench controls.** Trace `platform/list/browser/listService.ts`
  through the base widgets, including `listPaging.ts` and the table when
  required. Port the workbench wrappers' focus, selection, configuration,
  context keys and service registrations. Use the pinned control for each
  consumer in stages 3–5.
- [x] **Pane and editor prerequisites.** Port missing pieces of
  `base/browser/ui/splitview/paneview.ts`, `splitview.ts`, `base/browser/ui/sash/sash.ts`,
  `workbench/browser/parts/editor/editorPane.ts`,
  `editor/browser/widget/codeEditor/codeEditorWidget.ts` and
  `editor/browser/view.ts`. Preserve the `View` and `ViewPart` event,
  invalidation, prepare and render order before using embedded editors.
  Reuse the mounted sashes and window drag listeners. Test capture through
  redraw, motion outside the viewport, release, cancellation and detach.
  During capture, `elementFromPoint` must still report the underlying drop
  target.
- [x] **List and tree tests.** Port the cases in `listView.test.ts`,
  `listWidget.test.ts`, `objectTree.test.ts`, `dataTree.test.ts` and
  `asyncDataTree.test.ts`. Migrate `treeBenchmark.test.zig`. Keep
  model-only benchmarks independent of painting. Report the changed work
  in rendering benchmarks separately from like-for-like measurements.

**Exit** — The shared templates and required pane and editor contracts work
without a writable grid. Retire the old tree callbacks with their last
consumers in stage 4. Run `test-base`, `ui-test`, `test-platform`,
`test-editor`, `test-tui` and `bench-tree`. Cover partially
visible variable-height rows, empty lists, scroll and rebind, sticky focus,
hover, collapse, compressed paths and disposal while loading. Confirm that
off-screen items do not each acquire a DOM node.

### 3. Port workbench parts and shared controls

Start at `workbench/browser/parts/` for workbench parts. Follow the matching
`workbench/test/browser/` suites, including `viewPaneContainer.test.ts`,
`statusbarPart.test.ts`, `notificationsList.test.ts` and
`notificationsToasts.test.ts`.

| View | Pinned owners and required behavior |
| --- | --- |
| Pane header and container | `views/viewPane.ts`, `viewPaneContainer.ts`, `PaneView`. Trace header and body creation, welcome content, toolbar menus, visibility, expansion and layout. |
| Activity Bar, sidebar and panel | `activitybarPart.ts`, `sidebarPart.ts`, `panelPart.ts`, `paneCompositePart.ts` and `compositeBar.ts`. Preserve active composite, ordering, overflow, focus and action updates. |
| Editor tabs and drop feedback | `editor/multiEditorTabsControl.ts`, `editor/editorDropTarget.ts` and `multiEditorTabsControl.test.ts`. Preserve nested label and close targets, focus after redraw, context menus, insertion and delayed activation. |
| Status bar and entries | `statusbarPart.ts` and `statusbarItem.ts`. Verify entry identity, order, visibility, command enablement and hover lifetime. |
| Notification center and toasts | `notificationsCenter.ts`, `notificationsToasts.ts`, `notificationsList.ts`, `notificationsViewer.ts`, `notificationsCommands.ts`. Use `WorkbenchList` and notification templates. Preserve action, focus and timer ownership. |
| Quick Input | `platform/quickinput/browser/quickInputController.ts`, `quickInput.ts`, `quickInputList.ts`. Restore controller events, `WorkbenchObjectTree`, separator and item renderers. Audit the Zig fingerprint-based updates against upstream. |
| Breadcrumbs, hover and Suggest | `base/browser/ui/breadcrumbs/breadcrumbsWidget.ts`, `editor/contrib/hover/browser/contentHoverStatusBar.ts`, hover participants and `editor/contrib/suggest/browser/suggestWidget.ts`. Check keyboard navigation, action lifetime and list focus. |
| Terminal tabs and terminal surface | `terminalTabsList.ts` uses `WorkbenchList`. Follow `terminalTabbedView.ts`, `terminalInstance.ts` and `xterm/xtermTerminal.ts` for attachment, split handles, resize, scroll and focus. Keep unclaimed input and terminal mouse reporting on the PTY path. |

- [x] Convert `viewPane.zig` and `viewPaneContainer.zig` together. Start with
  header hover and action hit testing. Update the host calls that pass
  `null`, then paint the entire mounted container once in tests.
- [x] Preserve [ViewBody.mountWithListener](../src/vs/base/browser/ui/viewBody.zig)
  across reparenting. Verify one listener per mounted body, one delivery
  after redraw and cleanup on disposal. Trace `dispatchKeyTo` through the
  focus scope to `workbench/services/keybinding/browser/keybindingService.ts`.
  A handled key stays consumed. An unhandled key reaches the window resolver
  once. Keep `Document.dispatchEventInFocusScope` for native key defaults
  separate from `Node.dispatchEvent` for forwarded keys. The latter skips
  Tab and copy defaults. Verify editor-local Tab traversal before workbench
  part navigation.
- [x] Convert `statusbarPart`, `statusbarItem`, tooltips, `notificationsCommands`
  and `notificationsList`. Remove the unused Activity Bar alias. Preserve
  layout before geometry queries, including early returns and reused nodes.
  Verify notification ownership against the pinned center and toast classes.
- [x] Review each remaining control above even if stage 1 already converted
  its tests. Port the affected cases in `quickinput.test.ts`,
  `breadcrumbsWidget.test.ts`, `contentHover.test.ts`, `suggestWidget.test.ts`
  and `terminalTabsList.test.ts`.

**Exit** — The parts have no grid argument or subtree paint call. Verify
header collapse, hover, status action bounds, tooltip stacking, toast
dismissal and resize using the affected layer suites and `test-tui`. The
panel's drag image has its own acceptance checks in stage 6.

### 4. Migrate contribution views in small groups

For each group, remove optional targets from the public method down to the
last helper. Update the TUI call sites and associated tests in the same change.
Use the matching upstream contribution and tests to check ownership, event
order, layout and disposal. Preserve the current live DOM path when it already
matches upstream.

Paths here start at `workbench/contrib/`. Follow the matching test
directory. Each row requires its own upstream comparison and regression.

| Batch | Pinned view and dependencies | Regression checks |
| --- | --- | --- |
| 4a | `output/browser/outputView.ts` · `FilterViewPane`, `OutputEditor`, `FilterController` | Input cancellation, selection, links, filtering and scroll lock |
| 4a | `debug/browser/repl.ts` · `createReplTree`, `WorkbenchAsyncDataTree`, `createReplInput`, `CodeEditorWidget` | Read-only and active sessions, prompt focus, history, filtering and disposal. The current no-session shell leaves portable work open. |
| 4a | `accessibility/browser/accessibleView.ts` · service, toolbar and editor | Provider switch, navigation, overlay dismissal and focus restoration |
| 4b | `search/browser/searchView.ts`, `searchWidget.ts` · `createSearchResultsView`, `WorkbenchCompressibleAsyncDataTree` | Replace the flattened adapter with the pinned hierarchy. Test cancellation, expansion, replace, keyboard focus and cursor position. |
| 4b | `searchEditor/browser/searchEditor.ts` · results editor input | Keep Search Editor separate from the Search view. Exercise double-click behavior from the editor's release event, keyboard navigation and listener disposal when results change. |
| 4b | `extensions/browser/extensionsViews.ts` · `WorkbenchPagedList` | Input changes, paging, item reuse, empty state and actions |
| 4b | `markers/browser/markersView.ts`, `markersTable.ts` · `MarkersTree`, `MarkersTable` | Tree and table modes, filter, reveal, selection and actions |
| 4c | `bulkEdit/browser/preview/bulkEditPane.ts`, `bulkEditTree.ts` · `WorkbenchAsyncDataTree` | Grouping, check state, preview selection and cancellation |
| 4c | `testing/browser/testingExplorerView.ts` · `TestingObjectTree`, `ListProjection`, `TreeProjection` | Projection switch, filtering, expansion and run actions |
| 4c | `testing/browser/testResultsView/` · `testResultsTree.ts`, `testResultsViewContent.ts`, `testResultsOutput.ts` | Compressed tree, split layout, message and output selection, narrow widths and focus |
| 4d | `scm/browser/scmViewPane.ts`, `scmHistoryViewPane.ts` · compressible async trees and their input, resource and history renderers | Repository changes, input caret, graph borders, hover, history navigation and row actions |
| 4e | `files/browser/views/explorerView.ts`, `explorerViewer.ts` · `WorkbenchCompressibleAsyncDataTree` | Lazy expansion, compressed segment navigation, rename, selection, sticky rows and icons |
| 4e | `outline/browser/outlinePane.ts` · `WorkbenchDataTree` and outline service | Active editor changes, provider replacement, cursor following, reveal and disposal |

- [x] Land 4a–4e separately. For SCM, replace the explicit rectangle fills and
  border clearing with the correct container background, clipping and
  decorations. Exercise both border capability settings. Use the mounted
  geometry for mouse targets, including fixtures with a nonzero origin.
  **Landing proof:** after the shared DOM-host prerequisite `34f33cb2e`,
  the five batches are separate commits `a0fc8697a` (4a), `78bfb7aa0` (4b),
  `9f5c09589` (4c), `2f78008ca` (4d) and `821ce3902` (4e). The re-split
  history preserves the pre-resplit final tree exactly; the original main is
  kept at the `backup/pre-stage4-resplit` tag.
- [x] With Explorer and Outline, remove `skipCellRow`, local row loops and
  grid fills. Once the last caller moves, delete `list.Row.grid`, the
  cell renderer, grid-taking tree methods and the cell sticky-scroll painter.
- [x] Check the whole window after hiding or replacing a view. Verify that
  old rows, input cursors and hit targets disappear when the owner detaches.
- [x] Dispatch through mounted nodes for Problems, Output, REPL and Bulk
  Edit. For Apply and Discard, press one button and release over the other
  to verify cancellation. For Explorer, verify folder and sticky-row clicks,
  file preview opening and focus preservation after a row is recycled.

**Exit** — All five groups use their pinned widgets and render without a
target argument. Run `test-workbench`, `test-tui` and the affected
extension-host cases. Record a
skipped host suite separately if its Node bundle or fixture is absent.

### 5. Port editor panes, diff views and previews

Trace `workbench/browser/parts/editor/editorGroupView.ts` through
`editorPanes.ts` and `editorPane.ts` before changing the terminal `Tab`
adapter. Follow creation, input replacement, cancellation, visibility,
layout, focus, clearing and disposal. Check `editorPane.test.ts` and the
widget and contribution suites for each pane.

| View | Pinned files and behavior to compare |
| --- | --- |
| Text editor | `editor/browser/widget/codeEditor/codeEditorWidget.ts`, `editor/browser/view.ts`, view parts and contribution controllers. Preserve the model → view model → decorations → view parts path. |
| Diff and accessible diff | `textDiffEditor.ts`, `diffEditorWidget.ts`, `components/accessibleDiffViewer.ts`. Compare sub-editor lifetime, layout, accessible navigation, focus and disposal against `diffEditorWidget.test.ts`. |
| Multi Diff | `multiDiffEditorWidget.ts`, `multiDiffEditorWidgetImpl.ts`, `diffEditorItemTemplate.ts` and workbench `multiDiffEditor.ts`, `multiDiffEditorWithFileListWidget.ts`, `multiDiffEditorFileList.ts`. Preserve virtualization, binding lifetime, `SplitView`, sash and `WorkbenchCompressibleObjectTree`. Port widget and file-list tests. |
| Settings | `preferences/browser/settingsEditor2.ts` · `createHeader`, `createTOC`, `createSettingsTree`, `SplitView`, `TOCTree`, `SettingsTree`. Test search, scope, control reuse, dropdown focus and edits. |
| Extension details | `extensions/browser/extensionEditor.ts` · `createEditor`, `setInput`, navbar, action bar, body, Markdown and `clearInput`. Test rapid input changes, links, scrolling and disposal. |
| Image preview | `mediaPreview/browser/imagePreviewEditor.ts` and `imageViewer.ts`. Match both upstream test suites for loading, reload, zoom, scroll, errors and teardown. Keep terminal image transport at the UI boundary. |
| Markdown preview | `extensions/markdown-language-features/src/preview/preview.ts`, `documentRenderer.ts`, `preview-src/index.ts`, `preview-src/scroll-sync.ts` and `src/test/preview.test.ts` in that extension. Compare source lifetime, preview reuse, live updates, scroll synchronization and navigation. Isolate the unavailable webview APIs. |

- [x] **Editor view.** Remove `IEditorView.grid`, its vtable entry and the
  standalone `View.grid` forwarding method. Use `Window.textCursor()` for
  the focused-input check and preserve the editor caret fallback.
  Move sticky scroll, editor view, color-picker and diff tests to the owning
  window in the same change. In `colorPickerPointerMonitor.test.zig`, read
  the painted swatch from that window, then exercise the real editor mouse
  target and hover activation. Preserve drag, format, replace and undo checks.
  Follow `editor/contrib/colorPicker/browser/colorDetector.ts` and
  `colorPickerWidget.ts` and port the matching `colorPickerPointerMonitor.test.ts`
  cases. Keep the render scheduling and view-part ordering from the pinned
  `editor/browser/view.ts`.
- [x] **Editor integration.** Exercise both standalone and mounted views with
  the editor, contribution and workbench sheets registered by their owners.
  Check a color picker beside pane headers and a drop overlay. Retain
  `codeEditorWidget.test.zig` coverage of drag and drop, middle scrolling,
  placeholder and Unicode decorations. Verify linked edits remain one undo
  step and model replacement cancels pending language requests. Distinguish
  minimap metadata from the still unavailable raster minimap.
- [x] **Diff and Multi Diff.** Convert `accessibleDiffViewer`,
  `diffEditorWidget`, `textDiffEditor`, the Multi Diff widget, implementation,
  item template, file list, sash and workbench wrappers. Replace writes
  through `frame.next` with mounted elements. At the outer pane boundary,
  leave the existing parameter unused until the vtable change below.
  Test side-by-side and inline changes, moved blocks, accessible mode,
  collapsed items, sticky headers,
  file list resizing and stale content after switching inputs.
- [x] **Pane contracts.** Remove the frame argument from `editorPane.zig`
  callbacks, `Tab.paint` and all adapters in one buildable change. Include
  Settings and Extension Editor, which currently discard it, plus image
  preview and Markdown's `previewTerminal.zig`. Update the active pane call
  in the host. Convert remaining pane tests that construct frames or read
  `frame().next`. Preserve image placement, selection and link hit testing.
  Port each concrete pane above in a separate change before removing the
  common argument. A discarded argument says nothing about view fidelity.

**Exit** — No editor or extension API exposes a grid or frame. Run
`test-view`, `test-editor`, `test-workbench` and `test-tui`. Exercise
split panes, focus changes, typing immediately after opening,
diff navigation and Markdown preview updates in a real terminal.

### 6. Capture panel drag images inside the UI library

- [x] Keep `PanelPart`'s delegated title listeners. Moving focus along the
  bar must leave the active composite unchanged until activation. Resolve
  the source tab from its nested label or badge. The drag can outlive the
  pressed node, so never retain a borrowed event target after dispatch.
- [x] Follow pinned `workbench/browser/dnd.ts`,
  `CompositeDragAndDropObserver.registerDraggable`. On drag start, supply the
  mounted tab element with offset `(0, 0)` before notifying drag listeners.
  Remove `PanelPart.buildDragImage` and its separate text and color drawing.
- [x] Let [ui.DragSession](../ui/src/widgets/drag_drop.zig) own the snapshot
  and replacement, cancellation and release. Capture the element while it
  is valid. Keep terminal clipping and composition inside `ui/`. Preserve the
  pinned drag-enter, drag-over, leave, drop and drag-end ordering. Compare
  panel registration and behavior with `workbench/test/browser/dnd.test.ts`
  and add coverage for panel-specific interactions.
- [x] Verify the editor drop overlay and its nested text remain transparent
  to hit testing through inherited `pointer_events = .none`. An explicit
  `.auto` descendant can opt back in. Keep this distinct from the local
  `Node.setPointerEvents` switch and from panel drag image capture.

**Exit** — No workbench part paints a drag image into a grid. Run `ui-test` and
`test-tui` for icon and text tabs, wide labels, edge clipping, cancellation,
reorder, a removed source and repeated drags. Check the drawn image and
the final tab order in a terminal.

### 7. Close the boundary

- [x] Delete [ViewBody.paint](../src/vs/base/browser/ui/viewBody.zig) after its
  last caller migrates. Preserve mounting, delegated input, focus scope,
  layout and disposal for remaining DOM consumers.
  Remove unused public framebuffer exports only after checking standalone
  UI consumers.
- [x] Extend [check-workbench](../scripts/check-workbench.zig) and its fixtures
  to reject framebuffer types, mutable frame access and explicit paint targets
  in portable code, including aliases and extension adapters. Cover inline
  tests and test helpers. Allow tests to inspect the **presented** window
  read-only. Include passing and failing fixtures. Check for indirect access
  in review as well. A text search alone cannot prove the boundary.
- [x] Reconcile [terminal UI](terminal-ui.md), [design](design.md) and
  [view audit](view-audit.md) with the implemented ownership. Record any
  remaining terminal adaptations. Verify the inventory again and remove
  temporary migration exceptions.

**Final acceptance** — Every concrete view has a completed comparison with
the pinned implementation, registered regression coverage and no open
portable gaps. Review each remaining adaptation against the boundary rules.
No production view in `src/vs/` or `src/extensions/`
can obtain a framebuffer, paint a subtree into one or require a dummy renderer.
No test in `src/` creates a writable framebuffer for a view. Read-only window
snapshots remain valid. The native host presents the window once. UI library
tests continue to cover painting, frame diffs and ANSI output directly.

Run `zig build check`, `zig build check-tests`, `zig build check-workbench`,
`zig build test` and the focused terminal and extension-host suites. Compare
against stage 1, including skipped tests, visual differences and benchmark
scope. Report local, live terminal and cross-platform CI results separately.
