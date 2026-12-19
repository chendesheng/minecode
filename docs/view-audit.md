# View fidelity audit

Status: remediation in progress; see the dashboard below.

Upstream: VS Code **1.147.0**, `vscode/` at `e31c2e52f563620846caab877103f630ea361b9c`.
Local: `src/` and `ui/` of this repository.

This document is the audit ledger for the view plan. Every rendered view gets
one row. A row is closed only when it has a verdict, evidence (`file:line`), the
fix (or the documented terminal exception), and the tests that cover it.

## Window input and mounting update (2026-12-17)

| Interaction | Owner and evidence | Remaining work |
| --- | --- | --- |
| Mounted editor | `terminalEditorView.zig:1855` captures widget presses and `:1869` handles bubbling. `mouseTarget.zig:81` uses the window target. `contentHover.test.zig:499` covers both sides, settings, leave and selection. | Standalone widgets still hit-test local samples. |
| Nested editors | `diffEditorWidget.zig:1879` handles diff controls. `multiDiffEditor.zig:179` receives composite input. `multiDiffEditorWidgetImpl.zig:920` runs header actions. `smoke.test.zig:2122` exercises the virtualized pane. | Verify clipped rows and drag behavior in installed builds. |
| Editor keydown | `terminalEditorView.zig:1902` relays the original event through ViewController. `src/tui/workbench.test.zig:1259` checks cancellation of keydown and Tab. | `editorPane.zig:788` applies uncanceled input. `editorGroupView.zig:403` handles sequential focus. The terminal has no separate browser text input event. |
| Group order and focus | `editorGroupView.zig:425` observes container focus. `editorGroupsService.test.zig:592` verifies group index changes. | Group selection still uses the active workbench part. |
| Pointer capture | `ui/src/runtime/window_queue.zig:242` delivers reports from DesktopMain and focus hints. `ui/tests/window_queue.zig` checks delivery through capture. | Single terminal pointer. The window cancels capture on blur and geometry changes. |
| Focus hints | `hints.test.zig` checks F4 remapping, Activity Bar and cursor restoration, dismissal on wheel and resize, listener reuse and both Multi Diff sides. | Synthetic clicks still require terminal coordinate conversion. |
| Inline suggestions | `inlineCompletions/browser/controller/commands.zig` registers editor bindings. `scripts/e2e/extensions/inline-completion.e2e` checks dismissal, explicit trigger, acceptance and saved text. | The resolver uses one window context. Cycling and partial acceptance remain open. |
| Window bars | `statusbarPart.zig:633` clears hover. `statusbarPart.test.zig:494`, `src/vs/workbench/test/browser/parts/titlebar/titlebarPart.test.zig:107` and `scripts/e2e/cases/window-bars.e2e` exercise press, repaint, release, Manage and return to editing. | `builtinExtensionHost.zig:637` captures prompt input. `statusbarPart.zig:418` mounts the prompt before paint. Its entry still dispatches to the built-in extension. |
| Empty pane message | `paneCompositePart.zig` changes visibility at composite transitions and layout. `paneCompositePart.test.zig` removes the last item and opens a replacement. TUI checks late registration and terminal attachment before paint. | A registered descriptor can lack a live body. The terminal keeps its existing text for an unavailable body. |
| View context | `viewsService.test.zig` checks the visibility key during each event, repeated focus, a late blur, Outline collapse and panel restore. `viewPaneContainer.test.zig` checks listener removal and focus loss on collapse. The SCM header test checks the registered Graph ID on click. | Extensions has a fixed search header above registered list panes. |
| Search lifetime | `viewsService.test.zig` checks blur, repeated focus, workspace replacement and reopening. `searchEditorModel.test.zig:21` runs Search Editor before Search and checks service reuse. | Search still uses a local activity alias. |
| Output | `terminalTaskSystem.integration.test.zig` opens the active channel with and without focus and checks view reuse; `outputView.zig` tests embed the ported editor, log grammar highlighting, read-only options, channel switch/removal, hidden-area filtering with find decorations, incremental append/replace filtering, smart scroll and focus/key routing; `src/tui/workbench.test.zig` covers mounted focus, links, filter shortcuts and wheel scrolling; channel document sync and language selection are tested in `outputChannelModel.test.zig` and `outputServices.test.zig`. | Inline `FilterViewPane` widget/more-filters menu, view-title channel dropdown, parsed log-entry/category filters, `OutputLinkProvider` link ranges/underlines and raster minimap remain open; links use the existing mouse-target adapter. |
| Editor command focus | `browser/contextkeys.zig` listens to document focus and editor changes. `src/vs/workbench/test/browser/layout.test.zig:1244` switches editors and focuses Search without key dispatch. `editorStatus.zig` tests releasing a pooled widget. | Terminal command scope is shared across groups. The title menu has a group overlay. |
| Panel tabs and focus | `paneCompositeBar.zig` observes active views. `paneCompositePart.test.zig` checks hidden views, explicit open and unregister. `bulkEditPreview.test.zig:692` checks Refactor Preview before input and after restoration. | The terminal can explicitly reveal an empty composite. Debugger availability is unported. |
| Composite badges | `paneCompositeBar.zig` subscribes per action. `compositeBar.test.zig` checks reorder, removal and re-addition. `sidebarPart.test.zig` checks the ninth badge in the rendered grid. | A terminal action uses the first description. Compact bars show one digit or a glyph. |
| List search and tree find | `listSearch.zig` updates retained query and status segments on input. `sidebarPart.zig` supplies geometry and colors at layout and theme change. `explorerView.test.zig:1093` and `workbench.test.zig:3154` check the DOM before painting, listener lifetime and measured cell positions. | The query takes DOM focus within the sidebar. Painting clips its caret to the query box. The terminal displays type navigation in the title. |
| Sidebar and panel | `sidebarPart.zig:179` and `panelPart.zig:279` receive presses. `viewPaneContainer.zig:1038` and `sash.zig:202` receive leave. `src/tui/workbench.test.zig:3412` checks both cells of the sidebar divider. | The desktop still offers Escape to active drags. |
| Tab gestures | `editorDropTarget.zig:432` and `panelPart.zig:715` take window pointer capture. `src/vs/workbench/test/browser/parts/editor/editorDropTarget.test.zig:194` and `:161` cover group transfer and cancellation. `src/vs/workbench/test/browser/parts/paneCompositePart.test.zig:591` covers panel reorder. `multiEditorTabsControl.test.zig:472` checks independent selection anchors across two splits. | The mounted tab strip handles presses and leave. The capture owner handles Escape and blur. |
| View lifetime | `paneCompositePart.zig:505` mounts the registered body. `sidebarPart.zig:384` and `panelPart.zig:474` delegate layout to it. `src/vs/workbench/contrib/bulkEdit/test/browser/bulkEditPreview.test.zig:692` verifies Refactor Preview button identity and interaction after reopen. | Some bodies still rebuild children on presentation. |
| Problems toolbar | `viewFilter.zig` binds a menu scoped to the view. `src/vs/workbench/contrib/markers/test/browser/markersView.test.zig:891` checks keyboard and mouse activation, group order, toggles and return to the query. | The button uses a single cell icon and a three-cell hit target. |
| Panel keyboard focus | `paneCompositePart.zig:473` focuses the mounted body on open. `src/vs/workbench/contrib/markers/test/browser/markersView.test.zig:951` checks the mounted filter caret before and after paint and verifies that Debug Console input leaves the detached filter alone. | Terminal tab navigation still has local shortcuts. |
| Status bar keyboard focus | `statusbarPart.zig:655` focuses the bar after clearing a label. `statusbarPart.test.zig:668` checks text focus after five picker actions. `statusbarPart.test.zig:423` and `src/tui/workbench.test.zig:1235` cover window dispatch, Escape and Ctrl-Alt-S. | Unbound text stays on the focused element. The status prompt has its own capture listener. |
| Image input | `imagePreviewPane.zig:869` mounts key and pointer listeners. `imagePreviewEditor.test.zig:160` and `imageViewer.test.zig:118` cover group identity, button cancellation, focus before zoom, modifier changes and wheel scaling. | The viewer uses terminal release for a non-button click. |
| Extension Details | `extensionEditor.zig:1141` (`createEditor`), `:1242` (`renderNavbar`) and `:1595` (`renderBody`) keep the upstream template lifecycle on retained DOM; `:1033` receives pointer events on its own body. `src/vs/workbench/contrib/extensions/test/browser/extensionEditor.test.zig` covers selection, retained action buttons across a frame, and deferred dependency opens. | Markdown link and disclosure activation still project through the shared document layout; browser webview find and DOM scrollbars are replaced by the terminal row view. |
| Modal editor | `modalEditorPart.zig` binds backdrop and header events. `src/vs/workbench/contrib/preferences/test/browser/settingsEditor2.test.zig:202` checks content targeting, maximize and restore, resize, release, blur and dismissal. `src/vs/workbench/services/editor/test/browser/modalEditorGroup.test.zig:79` checks live tab visibility. | The terminal uses one header row and cell-sized edges. |
| Testing | `testingExplorerView.zig:330` invokes `vscode.revealTest`. `testing.contribution.zig:176` opens the source through the opener or reveals a directory in Explorer. `testingExplorerView.test.zig` exercises Enter and sidebar focus. | The command accepts open-to-side requests. The tree still lacks the side-by-side gesture, decorated positions and test error peek. |
| Source control | `scm.contribution.zig` observes SCM registration events before the first open mounts both lists. `smoke.test.zig:2963` checks remount with live providers. `scmHistoryViewPane.zig:260` anchors the Graph hover after the shared delay. `viewsService.test.zig:34` checks Escape from both views. `viewsService.test.zig:50` opens, unmounts and reopens the active composite. `src/extensions/git/src/test/smoke.test.zig:2256` and `smoke.test.zig:416` check group commands and the observed button after sync. | One group and three resource actions fit inline. `src/extensions/git/src/test/smoke.test.zig:1660` covers Graph focus after commit input and Ctrl+P bubbling from the tree. |
| Notification center and toasts | `notificationsCommands.zig:336` and `notificationsCommands.zig:386` listen on the shared list. `notificationsList.test.zig:11` covers the opener. The same suite covers focus, blur, retained rows, hover, double click and actions. | Row actions still use cell hit regions. |
| Accessible View | `accessibleView.zig:471` and `accessibleView.zig:521` receive events through ContextView. `src/vs/workbench/test/browser/parts/editor/diffEditorCommandsService.test.zig:424` verifies caret placement, dismissal and restored diff focus. | The terminal adapts the view and title actions to cell geometry. |
| Terminal input | `terminalHost.zig:135` installs the event context and dispatches to the host service, document or window queue. `src/tui/app.test.zig:251` checks focus loss and `src/tui/app.test.zig:282` checks cancellation before shortcut dispatch. | The terminal reports presses without click counts. Blur ends the click sequence. |
| Modal input | `dialog.web.contribution.zig:69` captures keys before `keybindingService.zig:93`. `src/tui/workbench.test.zig:4284` covers the modal shortcut. | The viewport root stands in for the painted backdrop. `ui/tests/surface.zig` checks capture and release over a covered button. |
| Diff focus | `builtinExtensionHost.zig:194` asks `editorPane.zig:528` for the focused text control. `scripts/e2e/cases/git-pager.e2e` exercises both sides in the installed application. | The built-in host yields configured Quit, Quick Open and Show Commands bindings. |
| Context menu | `contextMenuService.zig:119` installs popup listeners. `src/tui/workbench.test.zig:4893` checks open popup icons and focus. `src/tui/workbench.test.zig:5260` checks key capture, pointer movement and listener count on dismissal. | Native popup painting uses the window’s modal layer. |
| Markdown preview | `previewTerminal.zig:240` and `:132` receive keys and pointer events on the preview body. `editorPane.zig:857` identifies that body before group coordinate conversion. `src/extensions/markdown-language-features/src/test/preview.test.zig:145` covers relative links in both preview modes through the window. `previewConfig.zig:56` checks the source resource and `preview.test.zig:495` checks live scroll settings. | Webview messages use typed terminal callbacks. |
| Terminal caret | `terminalTabbedView.zig:712` and `terminalEditor.zig:81` share `terminalRenderer.zig:104` for the focused emulator. `ui/src/render/paint.zig:78` clips it. `terminalEditor.test.zig:70` checks cursor shape and position. `src/tui/workbench.test.zig:2187` covers scrolling without a focus change. | The focused editor publishes its own primary caret in `terminalEditorView.zig`. Modal overlays may suppress it. |
| Terminal | `terminalWindowController.zig:319` opens the merged view through IViewsService. `terminalEditor.zig:47` targets the mounted instance. `terminalInstance.zig:580` and `:619` handle mouse and key reports. `src/vs/workbench/contrib/terminal/test/browser/terminalEditor.test.zig:17` checks removal after a move. | The decoder has no distinct Meta modifier. `scripts/e2e/cases/terminal.e2e` checks Ctrl+P and Ctrl+K at the shell. |
| Search view | `searchViewTerminal.zig:1374` creates the target scope and `:1386` lays out newly visible fields. `src/vs/workbench/contrib/search/test/browser/searchView.test.zig:412`, `searchView.test.zig:443` and `searchView.test.zig:490` verify immediate focus, override precedence and removals. | Finish the editable result preconditions and Search Editor query-details context. |
| Watermark | `editorGroupWatermark.zig:115` subscribes while tips are shown. `editorGroupWatermark.test.zig:99` checks replacement before paint and disposal on disable. | Three fixed terminal tips and artwork remain distinct from the upstream selection of entries. |
| Search Editor | `editorPane.zig:847` respects tab focus and `searchEditor.zig:199` handles form keydown. `src/vs/workbench/contrib/searchEditor/test/browser/searchEditorModel.test.zig:73` checks immediate query edits, retained toolbar identity, height events and result controls, including context toggles after a search. | `scripts/e2e/cases/search-editor.e2e` covers immediate typing and result navigation. Result keys still use the editor adapter. |
| Quick Input | `quickAccess.zig:312` captures input while visible. `contentHover.test.zig:591` checks that Accessible View keeps the hover and Quick Input takes focus after dismissing it. `quickAccess.test.zig:316` checks suggestion dismissal and restored text focus. `src/tui/workbench.test.zig:1768` checks Quit after a binding change. `src/tui/app.test.zig:87` checks listener lifetime. `scripts/e2e/cases/quick-input.e2e` verifies double and triple clicks. | While open, the picker resolves Quit in capture and keeps Ctrl+P for navigation. |
| Breadcrumbs | `breadcrumbsControl.zig:1035` registers focus and navigation. `breadcrumbsPicker.zig:1664` yields chord continuations to the window. `breadcrumbsControl.test.zig:319` checks focus, blur and dismissal. | Picker-specific navigation bindings remain open. |
| Merge result | `mergeEditor/browser/view/mergeEditor.zig:30` binds command scope to a pane. `mergeEditorSession.test.zig:172` covers failure, retry, activation and close. `scripts/e2e/cases/merge-editor.e2e` checks both choices and Save. | The terminal uses a single result pane. |
| Editor and model lifecycle | `src/tui/workbench.test.zig:4391` covers unseen models and final release. `editorService.test.zig` covers editor registration and removal, both diff sides, split pane services and paste. | Some view callbacks still receive their services from the desktop. |

## Remediation status dashboard (2026-12-03)

This is the at-a-glance status of the approved remediation phases. Per-finding
evidence, tests and remaining gaps live in the sections below.

| Scope | Status |
|-------|--------|
| Phase 0 foundations | C1, C2 (normal editors; synchronized diff panes opt out), C4, C6, C8, C9, C10, C11, C12 fixed. C3/C7 documented T. C5 placement upstream-shaped. |
| R1–R10 | R1, R3–R7 and R9–R10 fixed or documented T. R2 uses registered overlay groups with the C7 terminal adaptation. R8 closed by the terminal definitions/references peek and symbol-navigation menu substitutions. |
| V1–V12 | V1, V2, V3, V4 (secondary), V5, V6, V8, V9, V10, V11, V12 fixed. V7 open (documented non-gap). |
| T1–T7 | T1–T6 fixed. T7 documented host compositing (T). |
| W1–W11 | W1–W5, W7–W10 fixed (terminal peek/list T for W4/W5). W2 fixed except the details-pane row cap (accepted panel-size limit). W6/W11 remaining issues are test-breadth debt, explicitly accepted. |
| E findings | All listed E rows are fixed or P/T with documented substitutions: message markdown/alert, peek dirname/meta, parameter caps/separator, snippet border ids, CodeLens spacing/icons, lightbulb titles, rename sizing, zone resize/frame, anchor-select decoration/actions/hover and ghost-text injected single/multi-line decorations. The ghost warning/short-text border and full token/parts model are explicitly accepted as outside the API-only inline-completion bridge. |
| D1–D11 | All fixed; D5/D6/D9 include documented **T** chrome substitutions and D10’s bounded rebuild is a performance tradeoff. |
| O | Mapping recorded; no render work remains. |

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
| Gutter / margin | `vs/editor/browser/viewParts/margin/margin.zig`, `lineNumbers/`, `glyphMargin/`, `linesDecorations/`, `marginDecorations/`, folding decorations | `editor/browser/viewParts/margin/`, `lineNumbers/`, `glyphMargin/`, `linesDecorations/`, `marginDecorations/`, `editor/contrib/folding/browser/` | **P** | Line-number and quick-diff data are ported and painted; the terminal `Theme` bundle resolves `editorLineNumber.foreground/activeForeground`, `editorGutter.foldingControlForeground`, `editorGutter.{added,modified,deleted}Background`, and the active line number is detected. Gutter widths follow the mapped `lineNumbers`, `lineNumbersMinChars`, `folding`/`showFoldingControls` and `lineDecorationsWidth` values; the dimmed/relative line-number flags, gutter background and joined same-z glyph classes now paint (R6/V9). The glyph-margin host paints themed glyphs in up to three compacted lanes, maps the known glyph classes to `●`/`▲`, reports `.gutter_glyph_margin` hit targets, reserves lanes only while a glyph decoration exists, and renders `glyphMarginHoverMessage` as a one-line content-widget tooltip. Both current-line overlays are ported: `renderLineHighlight: gutter|all` paints the gutter row background, with a regression test. `marginClassName` decorations are wired through `MarginViewLineDecorationsOverlay`; the known diff/edit classes tint the gutter row. `linesDecorationsClassName` maps `insert-sign`, `delete-sign`, `comment-range-glyph` and `first-line` to marker-cell glyphs; the marker cell is now reserved automatically while such a decoration exists and released when it disappears. `renderLineHighlightOnlyWhenFocus` follows the workbench focus forwarded to `View.setFocused`, and glyph hover messages render as a one-line content-widget tooltip. Unknown decoration classes remain invisible like classes without CSS. |
| Status bar | `vs/workbench/browser/parts/statusbar/statusbarPart.zig`, `statusbarModel.zig`, `statusbarItem.zig`, `statusbarActions.zig` | `workbench/browser/parts/statusbar/statusbarPart.ts`, `statusbarModel.ts`, `statusbarItem.ts`, `statusbarActions.ts` | **T** | Model/part/item split, ordering, compact flags, focus and hit testing are ported. Item kinds now resolve `statusBarItem.{prominent,warning,error,remote,offline}{Background,Foreground,HoverBackground,HoverForeground}` and `statusBarItem.hoverBackground` through a terminal `Theme`. Compact-group hover lights the referenced entry through `statusBarItem.compactHoverBackground`, the extra flex gap was removed, and a right-click opens a native menu for bar and entry visibility and extension management. Escape now dismisses the hover tooltip while the status bar is focused; tooltip pinning and the browser's non-action context-menu parts remain documented terminal omissions. |
| Tab bar / title control | `vs/workbench/browser/parts/editor/multiEditorTabsControl.zig`, `editorGroupView.zig`, `editorDropTarget.zig` | `workbench/browser/parts/editor/editorTabsControl.ts`, `singleEditorTabsControl.ts`, `multiEditorTabsControl.ts`, `editorTitleControl.ts` | **T** | Right-click opens a terminal context menu (Close, Close Others, Close to the Right, Close Saved, Close All, Pin/Unpin, Split Right/Down) instead of closing or activating a tab; hover foreground/background, `tab.border`, `tab.lastPinnedBorder` and the cell-border active top stroke are themed and tested. EditorGroupView forwards label changes to the title control. The window coalesces requests to redraw the whole group, including inactive editors. The strip reuses group labels until an input, membership, order, capability or format change. TerminalEditorInput subscribes to instance title changes. Duplicate labels now append a dimmed directory description and `workbench.editor.labelFormat` (default/short/medium/long) is read. Clicking the leading ellipsis opens an anchored menu of the clipped tabs, `workbench.editor.tabCloseButton` supports off/left/right, `workbench.editor.tabSizing` supports fit/shrink/fixed, and `workbench.editor.showTabs` none/single hides the row and reclaims its cells for content. The terminal uses one retained strip instead of the browser `EditorTabsControl` class hierarchy; `showTabs`, `tabSizing`, `tabCloseButton`, labels, hover/borders, context actions and clickable overflow share that strip. EditorTitle navigation actions and overflow share the retained strip. Each group supplies its own context. The terminal editor provides a profile dropdown. Modifier state comes from the click because terminals do not report standalone modifier changes. The separate pinned-tabs row (`pinnedTabsOnSeparateRow`) remains a portable gap. |
| Breadcrumbs | `vs/workbench/browser/parts/editor/breadcrumbsControl.zig`, `breadcrumbsModel.zig`, `breadcrumbsPicker.zig`, `breadcrumbs.zig`, `vs/base/browser/ui/breadcrumbs/breadcrumbsWidget.zig` | `workbench/browser/parts/editor/breadcrumbsControl.ts`, `breadcrumbsModel.ts`, `breadcrumbsPicker.ts`, `breadcrumbs.ts`, `base/browser/ui/breadcrumbs/breadcrumbsWidget.ts` | **T** | Inactive groups now keep one persistent breadcrumb control (no per-frame outline rebuild); widget hits respect `enabled`, hover only applies when not focused/selected, `focused.selected` uses `breadcrumb.activeSelectionForeground`, and separators inherit `breadcrumb.foreground`. Also fixed the split path leaving a group without an active tab, the workspace-root inclusion rule, and the picker's leading `..` parent entry. The widget exposes `onDidSelectItem`/`onDidFocusItem`/`onDidChangeFocus` and the control fires them. Standalone files use the resolved file path, including individual home directory segments. Contributed resource label formatters remain unported. The browser editor-type dropdown, breadcrumb drag-and-drop and the outline sibling pick list have no terminal cell equivalent; the terminal reveals outline elements directly and uses the quick pick for directories. |

## Group 2 — remaining editor views and widgets

The paint-boundary audit in Group 2a refines several verdicts below: a view
can be a valid terminal adaptation and still leave a portable option, theme,
cursor-state or widget-chrome behavior unported. The R-findings in Group 2a
carry the exact gaps and evidence.

| View | Local | Upstream | Verdict | Evidence / next action |
|------|-------|----------|---------|------------------------|
| View orchestrator | `vs/editor/browser/view.zig`, `view/viewPart.zig`, `viewLayer.zig`, `viewOverlays.zig`, `renderingContext.zig` | `editor/browser/view.ts`, `view/*.ts` | **P** | Ported `View`/`ViewPart`/content-overlay lifecycle, event fan-out, focus, render scheduling and the accumulated render path. Tests cover part registration, configuration/focus fan-out, line widths/offsets, render scheduling and the `ViewFocusChanged` event. The terminal frame driver substitutes for the browser animation frame only. R2 records shared terminal cells and the remaining overlay differences. |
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
| Suggest widget | `vs/editor/contrib/suggest/browser/*` | `editor/contrib/suggest/browser/*` | **P** | Trigger groups, selection, focused provider resolution, the retained list, hover chevron, optional status actions and Markdown details overlay are ported. Interactive resize and browser accessibility panes remain open. |
| Hover widget | `vs/editor/contrib/hover/browser/*` | `editor/contrib/hover/browser/*` | **P** | Content-hover controller, scheduling, markdown rendering, the marker participant and the `editorHoverWidget.*`/`focusBorder`/scrollbar theme are ported; browser sticky/pin chrome and code-action links are terminal omissions; the status bar exists but lacks its theme/keybinding labels and the copy button. The 66%/25% caps are recorded in R8 (Group 2a). |
| Sticky scroll | `vs/editor/contrib/stickyScroll/browser/*` | `editor/contrib/stickyScroll/browser/*` | **P** | Candidate rebuild, folding, 25% cap, overlay focus and theme are ported; it paints as a top-left overlay instead of an upstream view zone. Missing border/shadow/peek colors and `stackOrdinal` are recorded in R8 (Group 2a). |
| Diff editor | `vs/editor/browser/widget/diffEditor/**`, `vs/workbench/browser/parts/editor/textDiffEditor.zig` | `editor/browser/widget/diffEditor/**`, `workbench/.../textDiffEditor.ts` | **P** | Both real resource models, retained ViewZones, worker/cache/event lifecycle, scoped actions, themed line/character overlays, layout-based gutters, inline/true-inline deleted text, disclosure/overview/moved-block features, accessible review, independent contributions, editable and serialized inputs. Fixed cells, typed CSS, glyphs and accessible keyboard traversal replace browser geometry, compositing and accessibility surfaces. The full render pass found missing pure-deletion revert arrows, no multi-diff scrollbar, unthemed unchanged-region/inline-gutter/toolbar/overview surfaces and one-cell/inverted chrome; see D1-D11. |
| Snippet tab stops | decorations in `src/tui/editorView.zig` | `editor/contrib/snippet/browser/*` | **P** | Parser/session, placeholder groups, transforms, `snippet-placeholder`/`finish-snippet-placeholder` backgrounds and TUI Tab/Shift-Tab/Escape placeholder navigation are ported; the tabstop/final-tabstop border ids are not painted (E). The browser controller's remaining action/context-key plumbing and full upstream session tests are terminal command-layer omissions. |
| Rulers | `vs/editor/browser/viewParts/rulers/rulers.zig` | `editor/browser/viewParts/rulers/rulers.ts` | **P** | Configured `editor.rulers` columns are mapped to visible cell columns and painted as one-cell vertical guides through the view-line guide layer; the guide is skipped where a text glyph occupies the cell because a cell cannot show both. Per-ruler CSS color overrides are not parsed; `editorRuler.foreground` is used. The byte/cell occlusion bug is recorded in R10 (Group 2a). |
| Scroll decoration | `vs/editor/browser/viewParts/scrollDecoration/scrollDecoration.zig` + `src/tui/editorView.zig` | `editor/browser/viewParts/scrollDecoration/` | **P** | The shadow appears after the first view line scrolls away and tints the first text row with `scrollbar.shadow`; the terminal has no alpha/blur, so it is a solid one-row background instead of a CSS box shadow. Covered by a View test. `scrollbar.useShadows` is ignored (R7, Group 2a). |
| View zones | `vs/editor/browser/viewParts/viewZones/viewZones.zig` | `editor/browser/viewParts/viewZones/` | **P** | The ViewZones part is ported and live: model-to-view anchoring, hidden areas, content/margin delegates, node retention and `onDomNodeTop` (`viewZones.zig:1-5,321-395`; attached at `terminalViewHost.zig:283-284`; rendered at `view.zig:198`). It has no tests in its own file (indirect coverage exists through find/diff/workbench tests), and its content root is inserted after the line layer, unlike upstream, which appends zones at `view.ts:279` before `viewLines` at `:280` (R9). The old “absent” entry was stale. |
| Word wrap indicator | `vs/editor/browser/viewParts/wordWrapIndicator/wordWrapIndicator.zig` | `editor/browser/viewParts/wordWrapIndicator/wordWrapIndicator.ts` | **P** | The overlay data is ported and unit-tested, but no host instantiates it and `editor.wordWrapIndicator` is unmapped; the reserved wrapping column never paints the `↩` indicator (`wordWrapIndicator.zig:59-215`; `codeEditorWidgetTerminal.zig:3972`). |
| Inlay hints | `vs/editor/contrib/inlayHints/browser/*` | `editor/contrib/inlayHints/browser/*` | **P** | The controller applies the active link class, pads hints after edits and stops adding hints at 1,500 decorations. The menu resolves the label and uses registered symbol actions. Cell padding approximates browser font widths. |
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
| View / part lifecycle | `View` drives lines and nine registered parts through the four coordinated stages. The terminal binds retained roots only during the synchronous flush. | `view.ts:172-283,597-658` collects dirty parts again after rendering text. | **P** | Scrollbar and margin also check child requests before preparation. A failed render propagates through ViewPart and requests a retry. See R2 for the remaining widget and overlay work. |
| View lines | One retained `.view-line` `ui` node per line with styled text nodes (`viewLine.zig:410-681`; `viewLines.zig:627-653`) | One absolutely positioned `<span>` per rendered part plus innerHTML (`viewLineRenderer.ts:1064-1080`; `viewLines.css:76-81`) | **T** | Fixed cells replace spans and DOM measurement; there is no `dir` attribute, per-part width or `mtkfullwidth` span. The token/decoration/whitespace/wrapping decisions stay upstream-shaped; the line-renderer gaps are P (R3). |
| Line renderer | Flat `RenderedLine` parts with tab expansion, inline-decoration normalization and whitespace splitting (`viewLineRenderer.zig:305-412,418-461`) | HTML builder, `CharacterMapping` and a six-stage normalization pipeline (`viewLineRenderer.ts:382-548`) | **P** | `fauxIndentLength` is ignored, control characters are partial, `stopRenderingLineAfter` is forced off and RTL flags are inert; see R3. |
| View overlays | Five content and four margin overlays share the child lifecycle in `viewOverlays.zig`. Both groups register as view parts. | `ContentViewOverlays` and `MarginViewOverlays` own visible lines and focus styling (`view.ts:218,227`, `viewOverlays.ts:111-268`). | **P** | Both groups receive focus and prepare children. Terminal rows combine the resulting layers (C7). |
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
| Suggest widget | `suggestWidget.zig`, `suggestWidgetRenderer.zig`, `suggestWidgetDetails.zig`, `suggestWidgetStatus.zig`, `media/suggest_css.zig` | `suggestWidget.ts`, `suggestWidgetRenderer.ts`, `suggestWidgetDetails.ts`, `suggestWidgetStatus.ts`, `media/suggest.css` | **P** | Retained list templates and typed CSS, an anchored details overlay, inline signatures and menu-backed status actions. Cell geometry replaces pixel sizing. Drag resize and custom file/color previews remain open. |
| Hover widget | Ported base hover + `ui.ScrollView`, hard 66%/25% caps (`contentHoverWidget.zig:98-104,261-314`) | `ResizableContentWidget` with available-space max dimensions and status-bar/copy chrome (`contentHoverWidget.ts:142-167`; `contentHoverRendered.ts:352-358`) | **P** | Markdown/scroll/focus/verbosity are ported; caps, copy button and status-bar structure/theme are not (R8). |
| Sticky scroll | Retained rows in a top-left overlay widget (`stickyScrollWidget.zig:207-228,350-460,604-650`) | `TOP_CENTER` overlay with `stackOrdinal` and `.sticky-widget` border/shadow/peek CSS (`stickyScrollWidget.ts:343-348`; `stickyScroll.css`) | **P** | Row data/folding/hover are ported; border, shadow, peek colors and stack ordinal are missing (R8). |
| Inlay hints | Injected-text model decorations through the normal line renderer; three color classes (`inlayHintsController.zig:238-289`; `inlayHintsContribution.zig:6-31`) | Injected text with per-hint CSS, active-link underline, fixed cursor-line lengths (`inlayHintsController.ts:535-700`) | **P** | Active links use the link class. The controller preserves cursor-line widths in terminal cells and checks the decoration limit before each hint. |
| Diff editor | Two real editor views share one mounted container; diff chrome builds retained DOM gutter, toolbar, moved-block connector and overview-ruler nodes in the owning window (`diffEditorWidget.zig`; `diffEditorChromeSurface.zig`) | Two code editor widgets with DOM gutter/overview and SVG connectors (`gutterFeature.ts:86-87`; `overviewRulerFeature.ts:53-60`; `movedBlocksLinesFeature.ts:116-160`) | **P** | Fixed-cell gutter/overview/connectors are the documented terminal boundary; missing deletion-revert, multi-diff scrollbar, unchanged-region/inline-gutter/toolbar themes and stale diff-audit claims are D1-D11. |
| Content and overlay widgets | Widgets become `ui` nodes, clamped to the editor rect (`contentWidgets.zig:85-144`; `overlayWidgets.zig:89-172`) | Widgets can use `allowEditorOverflow` and separate overflowing hosts; overlays sort by `stackOrdinal` (`contentWidgets.ts:114-120,205,235`; `overlayWidgets.ts:39-67,105,122,232-237`) | **P** | Overflow hosts and stack ordinals are absent; content widgets also paint above overlay widgets locally (R1). |
| Fallback editor status row | Reverse-video `ui` row painted by `updateStatus` (`editorView.zig:416,2447-2535`) | No editor-view status row; the workbench status bar is a separate part | **A** | TUI-only fallback used by the standalone preview; workbench panes disable it (`editorPane.zig:175`). Its right-aligned text uses a `right` style that `ui` layout ignores (R9). |

Editor-pane content outside the code editor now mounts in the same window
document: the integrated terminal emits DOM text runs (`terminalRenderer.zig`),
image preview (kitty image cells), Markdown preview and extension/custom
editors all own retained DOM under their tab, and the search-editor query
form is part of the editor view rather than a second grid blitted above it.
These surfaces were not re-audited for every upstream interaction here;
their remaining gaps are tracked below and in `docs/terminal-ui.md`.

### Render findings

**R1 — Paint order and overflow hosts are partly fixed.**
- Content widgets now paint above the line layer but before the gutter,
  scrollbar and overlay-widget roots, matching upstream (`view.ts:281-284`);
  block decorations now paint after the overlay widgets instead of before the
  line layer. The terminal comment and root order were corrected in
  `editorView.zig`. Tests for the reordered roots pass.
- Separate overflowing content/overlay hosts now exist on the terminal editor
  root, and `allowEditorOverflow` widgets render there instead of clamping to
  the text area. A content-widget integration test covers the host routing;
  overlay routing and `EditorOption.allowOverflow` share the same path.
- Overlay widgets sort by `stackOrdinal`, resolve per-preference stack
  coordinates and contribute `getMinContentWidthInPx` to the view layout, with
  regression tests.
- View zones are painted below the line layer, matching upstream’s zone
  position; the TUI hit-test path resolves them explicitly through `zoneAt`
  for hover and mouse-down suppression, so the old `elementFromPoint`
  whitespace/zone-row failure no longer applies.

**R2 — Registered parts and overlay preparation.**
The old document pass painted the margin, scrollbar and both widget hosts
even on a clean scheduled frame. All four now register alongside zones,
overview ruler, cursors, glyphs and block decorations. View collects parts
again after text layout, prepares them before rendering, and clears each
request after success. Content placement precedes all afterRender calls.
Zone nodes update during the zone callback. Retained roots survive theme,
option and viewport changes.

The terminal thumb and ruler share cells. The gutter combines its glyphs
and dynamic overlays. The two parts consult their children in
`shouldRender`, following the override in `viewOverlays.ts:39`.
As in `CodeEditorWidget.layoutContentWidget` and `layoutOverlayWidget`,
the widget ID selects the registered widget. The host takes its current
position and minimum width when applicable. The coordinated pass resolves
viewport-dependent placement. Ordinary invalidation schedules the view
without requesting either host. A refresh, theme or geometry change can
still request both.

Both overlay groups now register with the ordinary part list. As in
`ViewOverlays.prepareRender`, each group collects the dirty children
before invoking any of them. If a callback invalidates a previously
clean sibling, that request survives for the next pass. The margin
still consumes the prepared glyphs and overlays in the same gutter
cells. `TerminalViewHost.linePaintData` resolves backgrounds and
vertical guides for the line being painted. This removes the two
viewport-wide guide lists and a background array. The group tests
exercise a second request during preparation, dirtying during text
layout, independent groups and inherited focus.
See C7 for the flattened wrappers.

**R3 — The shared line renderer gaps are fixed; bidi reorder remains T.**
- `fauxIndentLength` is now consumed: the synthetic prefix is emitted as a
  plain default-metadata part, whitespace/control markers are not applied to
  it, and the visible column starts at `startVisibleColumn` after it. Tests
  cover the unmarked prefix and tab-stop behavior.
- Control characters use upstream's predicate exactly (C0 except tab, DEL and
  Unicode directional formatting; C1 is not converted upstream either), with
  U+2400+cp, U+2421 and `[U+XXXX]` output, BOM/LS/PS/NEL replacement, a
  contiguous `is_control` run and the `mtkcontrol` white-on-dark-red paint.
- `editor.stopRenderingLineAfter` is mapped (default 10000, -1 disables);
  truncation uses UTF-16 units and appends the button-styled
  `Show more (N)` `is_overflow` run. Tests cover the truncation/overflow part.
- `containsRTL`/`isBasicASCII` are now populated from the model in both view
  hosts, so whitespace/control decisions are not forced to ASCII. Bidi
  reordering is still a documented terminal **T** omission; the fields are no
  longer inert for the renderer's decisions.

**R4 — Focus-dependent and decoration theme ids are mostly fixed.**
- Selections now use `editor.inactiveSelectionBackground` when the view is not
  focused (falling back to the active color when the theme omits it) and
  `editor.selectionBackground` when focused. The paint cache includes focus and
  the line paint key includes it, so focus changes repaint retained lines.
  A theme test covers the active/inactive transition.
- The current-line background uses `editor.inactiveLineHighlightBackground`
  when unfocused. When the host surface enables cell borders and the theme
  defines `editor.lineHighlightBorder`, the exact current line now paints a
  top/bottom cell border in that color; a regression covers the border plane.
  Surfaces without cell-border mode still omit it.
- Find-match glyphs keep their token foreground by default, matching
  upstream's `.findMatchInline` / `.currentFindMatchInline` rules: the theme
  overrides them through `editor.findMatchForeground` and
  `editor.findMatchHighlightForeground` only when those ids are defined. The
  current find match paints `editor.findMatchBorder` as an underline in the
  border color when the theme defines it; cells have no separate border
  channel, so the upstream 2 px box/padding remains a documented substitution.
- Overview cursor ticks now resolve `editorCursor.foreground` and
  `editorMultiCursor.secondaryForeground` at 0.7 alpha; the scrollbar thumb
  resolves `scrollbarSlider.background`/`hoverBackground`/`activeBackground`
  through a host `Theme` (drag uses the active color; hover tracking remains
  R7). Find/bracket/word and quick-diff overview colors are still compile-time
  constants; the `editorOverviewRuler.*` lookup pass remains.
- `editorGutter.background` is resolved by the gutter row. The color-theme
  scheme is forwarded through `setColorTheme`/`ViewThemeChangedEvent`, and
  `viewLineOptions()` reads `theme.scheme`, so the `ViewLine` high-contrast path
  can run.
- `editor.wordHighlightTextBackground` and
  `editorBracketMatch.foreground` are now resolved; secondary cursors resolve
  the `editorMultiCursor.*` ids and paint a dimmed cursor-color block over the
  editor background with the cursor glyph color. Still unported: the snippet
  tabstop/final-tabstop border ids,
  `editor.foldBackground`/`editor.foldPlaceholderForeground` (R6/folding) and
  the overview-ruler decoration color ids.
- `fontInfo` is now initialized with terminal cell metrics in
  `TerminalViewHost.initializeFontInfo` (half/full/max-digit widths, line
  height and monospace flag); `selections.zig`, `viewCursor.zig` and
  `wordWrapIndicator.zig` no longer see zero widths. Theme-scheme changes are
  also forwarded through `ViewThemeChangedEvent`.

**R5 — Cursor visibility, shape and blink are consumed at the terminal boundary
(fixed; secondary shapes are T).**
`ViewCursorRenderData.visible` now drives the hardware-cursor presentation
(`cursorPresentation` returns null when the primary caret is hidden) and
secondary cursors are only painted when visible. `editor.cursorStyle` is
mapped to DECSCUSR block/underline/bar shapes, and `shouldBlink` chooses the
blinking vs steady DECSCUSR form; the workbench and preview cursor sync paths
emit the sequence. Focus changes force the cursor part to repaint. Secondary
cursors render as dimmed cursor-color blocks (the cursor foreground family
composited 70% over the editor background with the cursor glyph color) rather
than per-shape bars/underlines — a terminal cell cannot share its glyph with a
bar/underline cursor, so this is the documented **T** substitution; the cursor
width/grapheme/token-class fields remain informational. Because the collapsed
paint carries secondary carets in the line flag buffer, the cell after the last
glyph is reserved for a caret at the end of a line, like the upstream cursor
overlay; without it a line-end secondary caret has no cell and disappears
(`Ctrl+D` on a line's final word, `Add Cursors to Line Ends`). Blink is
delegated to the terminal's native cursor blink, not a TUI timer. When a native
extension supplies cursor colors (Helix Select mode), the primary block and
secondary blocks paint as colored cells with separate theme-derived
foreground/background pairs and the hardware caret is hidden; this is a native
modal-extension adaptation rather than upstream cursor theming.

**R6 — Gutter data/settings are mostly ported.**
- `TerminalMargin` now consumes `LineNumbersOverlay`'s `active`, `dimmed` and
  `relative_current` flags: dimmed last-line numbers use
  `editorLineNumber.dimmedForeground`, and relative-current numbers switch to
  left alignment. The gutter row now paints `editorGutter.background` and the
  dimmed/active number colors. `lineNumberClassName` is carried by the overlay
  but arbitrary CSS classes remain a terminal boundary.
- `editor.lineNumbersMinChars`, `editor.showFoldingControls`, `editor.folding`
  and `editor.lineDecorationsWidth` are mapped; `syncGutterOptions` forwards
  the computed widths. `lineDecorationsWidth` still treats its value as cells
  and the auto-reserved one-cell quick-diff column keeps priority.
- Same-z glyph decorations now keep the winner glyph but join all class names
  (`combined_class_names`) like upstream `classNames.join`.
- Past-EOF `~` rows and wrapped-continuation `↪` are removed: continuation
  numbers are blank, filler rows are blank, and the quick-diff marker anchors
  at the quick-diff column (`gutter - marker_width`). Margin decorations are
  computed for every view line; glyph/fold controls remain first-view-line
  only, matching their model-line anchors.
- `gutter-insert`/`gutter-delete` now resolve
  `diffEditorGutter.insertedLineBackground`/`removedLineBackground` (falling
  back to `editorGutter.*`), matching the upstream diff CSS. Fold
  background/placeholder colors still have no consumer.

**R7 — The right edge consumes scrollbar/overview settings and themes
(fixed; browser-only arrows and the cell-width heuristic are T).**
`editor.overviewRulerLanes`, `editor.hideCursorInOverviewRuler`,
`editor.scrollbar.vertical`, `editor.scrollbar.verticalScrollbarSize` and
`editor.scrollbar.useShadows` are now mapped by the terminal configuration.
The overview reads lanes/hide-cursor from the computed options and projects
markers/cursors through `ViewLayout.getVerticalOffsetForLineNumber` (view
zones included), and `scrollDecoration.isVisible` honors `useShadows`.
Scrollbar slider colors were themed earlier (R4), and pointer hover over the
scrollbar column now selects `scrollbarSlider.hoverBackground` while a drag
uses the active color. The reserved overview width remains the terminal cell-width heuristic rather
than a pixel `layoutInfo.overviewRuler` measurement, and scrollbar arrows are
browser-only; both are documented **T** geometry substitutions.

**R8 — Widget chrome is reduced beyond the documented cell substitution.**
- Find: no separate `FindOptionsWidget`; options live in the bar. The count is
  upstream-shaped (`? of N`, `N of M`, `M+` at `MATCHES_LIMIT`, hidden until a
  search string exists), zero matches use `errorForeground`, the current-match
  border resolves as a themed underline (R4), reopening starts find-only, and
  seeding applies the 524288-byte cap/regex escape. History records through the
  500 ms window delayer. Prev/next are disabled while the input is empty or the
  match count is zero, like upstream.
- Suggest: the default row cap is upstream's 12; the status bar shows the
  selected item's "Read more" affordance and `showStatusBar` toggles it; the
  details pane moves below the list when the list lacks side room, is capped at
  six rows and renders Markdown. A per-language in-memory selection memory is
  wired (no session persistence), completion-item commands execute, and labels
  underline the exact fuzzy match positions (shared `fuzzyScoreWithPositions`).
  Codicon/symbol icons are represented by the terminal kind letters, the
  documented cell substitution.
- Hover: the height cap is now upstream's `max(editorHeight / 4, 250px)`
  equivalent (12 cells) and is clamped to the space available above/below the
  anchor (with a fallback to the larger side). The width cap remains 66% of
  the editor. The status bar resolves
  `editorHoverWidget.statusBarBackground`/`foreground`, `textLink.foreground`
  and `disabledForeground`; hover parts expose a `Copy` action backed by the
  workbench clipboard, the accessible text lists the bar actions, and each
  action renders its resolved keybinding label.
- Sticky scroll: `editorStickyScroll.border` is resolved and painted as a
  bottom cell border, and the widget reports upstream `stackOrdinal: 10`;
  `editorStickyScroll.shadow` and peek colors are resolved but the shadow has
  no cell equivalent and there is no peek variant. Ctrl/Cmd-click
  go-to-definition and the sticky context menu remain absent.
- Inlay hints: the controller tracks the hovered label part while the
  alt/ctrl trigger modifier is held and appends `inlay-hint-link` for it; the
  1500-decoration cap is enforced. `offUnlessPressed`/`onUnlessPressed` follow
  the trigger modifier of the last mouse event, and the hover participant
  renders hint/label tooltips plus Go-to-Definition/Execute-Command affordances.
  Right-clicking a location resolves the label and selects the registered
  EditorContext navigation commands. A label command retains its arguments.
  Provider calls use the resolved destination and its UTF-16 position.
  The originating editor keeps the hint anchor. After typing, the next render pads
  hints before the cursor to their previous cell width (the terminal stand-in
  for upstream `widthInEm`).
- Diff: the fixed-cell gutter/overview/connectors are accepted T, but the
  chrome surface and its blit rectangle model are not documented in
  the former diff-view ledger, whose line anchors had drifted.

**R9 — Dead or stale render entries.**
- The `WordWrapIndicatorOverlay` is instantiated as a content overlay on the
  terminal host and reads the mapped `editor.wordWrapIndicator` option
  (default off); the host passes the option to word wrapping. `ViewLine` now
  paints the `↩` at the overlay's wrapping column (clipped to the line width)
  using `editorWordWrapIndicator.foreground`, so the reserved column is no
  longer empty. The isolated suite still misses the mid-token and true
  `scrollLeft` cases.
- View zones are live (`terminalViewHost.zig`) and now have host tests.
  Insertion order and `onDomNodeTop` order are fixed (V5). The zone layer is
  created before `content_root`, so it paints below `view-lines` like upstream
  (`view.ts:279-280`). Explicit zone hit testing (`zoneAt` over the solved box
  tree) runs when the ordinary hit test lands on the line layer or returns
  nothing, with chrome/content/overlay widget hits taking precedence; diff
  CodeLens/disclosure clicks and the focused suite pass with the upstream
  order.
- The fallback status row sets `.right = 0` (`editorView.zig:2523`), but
  `ui` absolute layout ignores `right` (`ui/src/layout/layout.zig:1770-1795`),
  so non-empty right text would paint at the left edge. It is latent today:
  workbench panes disable the row (`editorPane.zig:175`) and the standalone
  preview passes an empty right string (`app.zig:1476`).

**R10 — Ruler occlusion now uses rendered cells.**
The ruler paint walks the rendered `RenderedLine` parts and cell widths with
`renderedCellOccupied`; a wide/non-ASCII glyph before the ruler column no
longer shifts the byte-index check. A regression with `é` and a ruler on the
following cell covers the old byte-index failure. Upstream positions rulers by
column without inspecting text (`rulers.ts:78-91`).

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
- The removed DOM widget migration plan listed `terminalViewHost.zig` and
  `terminalEditorView.zig` among the cell-based editor exceptions; neither
  contains cell painting now (the line, margin and scrollbar paint are `ui`
  DOM).
- The former diff-view ledger pointed at stale render anchors and did not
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

- **C1 (high) — computed layout/wrapping info is now produced.**
  `TerminalViewHost.initializeFontInfo` supplies cell metrics and
  `updateComputedOptions` calls `ComputedEditorOptions.compute` when the cell
  geometry/options change, then dispatches the same
  `ViewConfigurationChangedEvent` (`terminalViewHost.zig`). `View` registers
  its handler before `ViewLines` so the shared theme/layout context is updated
  first. Tests cover font metrics, wrapping-info updates and the theme event;
  the remaining layout-info fields stay terminal-cell approximations.
- **C2 (high) — fixed for normal editors.** The terminal host now keeps the
  upstream `scrollBeyondLastLine = true` and `scrollBeyondLastColumn = 5`
  defaults; `ViewLayout.configure` applies the viewport remainder, padding and
  content width, and the configuration maps all three keys. Diff child editors
  deliberately disable scroll-beyond because the two panes share one scroll
  domain (documented terminal synchronization adaptation), so diff/multi-diff
  fillers stay aligned. Scroll-related view tests and the chrome golden frames
  were updated for the new default; tests that target thumb/glyph geometry
  explicitly configure scroll-beyond off.
- **C3 (medium) — documented terminal limitation.** `LineHeightsManager`,
  custom line-height data and `LinesLayout` stay ported and tested;
  `editor.allowVariableLineHeights` is mapped. Every terminal row is one cell
  high, so no terminal paint path installs variable heights. The limitation is
  recorded in `lineHeights.zig`, `docs/design.md` and `docs/terminal-ui.md`;
  this is terminal **T**, not an unported bridge.
- **C4 (medium) — fixed.** `ViewModelDecorations.create` now receives
  `filterValidationDecorations`/`filterFontDecorations` derived from the
  computed options in both `terminalViewHost.zig` and `viewModelImpl.zig`;
  `setFilters` re-derives them when the configuration changes. Tests cover
  `on`/`off`/`editable` and read-only filtering.
- **C5 (medium) — placement is now upstream-shaped.** `IContentWidgetPosition`
  carries the ordered `preference[]`, `secondary_position` and
  `position_affinity`; `ViewContentWidgets.place` ports the primary/secondary
  anchor mapping, secondary-left reduction, two-pass above/below fit
  negotiation, exact-anchor clamping and overflow escape. Off-viewport widgets
  keep their container mounted at `top:-1000` when focused instead of being
  destroyed. Still missing: separate overflowing roots wired by the TUI,
  `beforeRender`/`afterRender`, and passing hover's
  `show_at_secondary_position` (`contentHoverRendered.zig:53,139`).
- **C6 (medium) — fixed.** Content-widget containers are retained by widget
  context across frames; `add`/`remove` dispose through
  `on_before_node_removed`, and the render path updates the retained container
  instead of clearing the root. Suggest, find and hover implement `update`:
  each keeps its root node (and root focus/listeners) while moving freshly
  built children into it. Node-local focus is restored after rebuild and
  covered by regressions; rebuilding only the children is the terminal
  equivalent of upstream’s in-place content replacement.
- **C7 (medium) — T, flattened overlay roots.** Two `ViewOverlays`
  instances now run in production. The pin uses separate content and
  margin DOM wrappers and toggles their focused class. Text and
  decorations share one terminal cell. The line and gutter painters
  consume the prepared data on retained rows, with focus supplied by
  view events. The string projection exercises `ViewOverlayLine` in
  tests. Both groups request a redraw on scroll.
- **C8 (low) — fixed.** `View.renderText`/`ViewLines.renderText` take an
  optional `StringBuilder`; the terminal host passes `null` and
  `paintViewport` is the only paint path. `scratch_text` and its per-frame copy
  are removed. Tests still exercise the retained text path with a buffer.
- **C9 (low) — fixed.** `ViewLines.getLineWidth`/`View.getLineWidth` return
  -1 outside the rendered window like upstream; the terminal host keeps its
  paint-facing `usize` wrapper. `View.getOffsetForColumn` validates/clamps the
  model position before converting (null still represents upstream -1). Tests
  cover outside, first and last positions.
- **C10 (low) — fixed.** The test-only duplicate editor widget is gone and
  eager contribution instantiation marks its phase finished. Contribution view
  state is a string-keyed memento map with upstream-shaped JSON. View parts and
  dynamic overlays self-register with the view event dispatcher, and the
  hand-written duplicate fan-out/`setFocused` loops were removed; the View
  handler now only marks the view dirty (and updates theme state), matching the
  upstream event path. Tests dispatch through the registered handlers.
- **C11 (low) — fixed.** `GlyphMarginLanesModel.push` now skips lane bits whose
  byte is outside the host-reserved buffer instead of indexing past it,
  matching the guarded readers, with a regression test for an over-range push.
- **C12 (low) — fixed.** Hidden areas are stored as tracked model decorations
  (`hidden-area`, `NeverGrowsWhenTypingAtEdges`) like upstream’s
  `_hiddenAreasDecorationIds`; edits shift the ranges, and the view model
  re-reads them before recalculating projection visibility. A regression inserts
  a line before a fold and verifies the fold stays on its content.
- **V1 (high) — ruler columns are now mapped.** `editor.rulers` numbers and
  `{ "column": N }` objects are read into the computed option and painted;
  per-ruler CSS colors are still ignored (`editorRuler.foreground` is used).
  The original inertness finding, now historical: no `"editor.rulers"` key existed in
  `terminalEditorConfiguration.zig`; `ComputedEditorOptions.rulers` defaults to
  empty (`editorConfiguration.zig:335`), and only a test writes it
  (`editorView.zig:6718`). The paint path reads it (`editorView.zig:2192-2194`),
  so the feature works only programmatically. The Group 2 “columns are mapped”
  wording is true of the paint helper, not of the setting.
- **V2 (medium) — fixed for the gutter.** The invented `↪`/`~` glyphs are
  removed (continuation/filler rows are blank), margin decorations are
  computed per view line, and the quick-diff marker anchors at
  `gutter - marker_width`. Glyph/fold controls remain on the first view line of
  their model line, matching their anchors.
- **V3 (medium) — fixed.** `TerminalViewHost.initializeFontInfo` populates the
  terminal cell metrics, so the selection epsilon, line-cursor width and
  word-wrap-indicator left are real values. The computed options also refresh
  from the live scheme; a host test covers both. The corners/indicator still
  need their own paint work (R4/R9).
- **V4 (medium) — fixed for secondary cursors.** The paint path resolves the
  upstream `editorMultiCursor.secondary.foreground/background` ids (both inline
  and overview markers). Inline blocks fall back to the `editorCursor.*` family
  and dim the cursor color over the editor background, so secondary carets read
  as the hardware primary caret instead of a reverse-video block. A primary
  cursor joined by secondaries still uses the single-cursor `editorCursor.*`
  ids; distinguishing the `.cursor-primary` class when multiple cursors exist
  remains a documented approximation.
- **V5 (medium) — fixed.** Zones are stored in a
  `StringArrayHashMapUnmanaged`, so iteration, overlapping-zone paint and
  `onDomNodeTop` follow insertion order like the upstream string-keyed object.
  `changeViewZones` returns whether anything changed and marks its transaction
  accessor invalid after the callback. A host test covers insertion order,
  removal and the no-op result; the find/diff/workbench paths cover the rest.
- **V6 (medium) — fixed.** Marker overview decorations carry
  `editorOverviewRuler.{info,warning,error}Foreground` theme ids; the TUI
  resolves them against the current palette when appending overview markers, so
  a themed diagnostic color reaches the ruler instead of the fixed dark color.
  Added a resolution regression.
- **V7 (low) — the generic overview ruler is missing but unused.**
  `overviewRuler.ts` (`IOverviewRuler`, zone-based ruler) has no local
  counterpart, and the ported `overviewZoneManager.zig` has no production
  caller (only `src/tests.zig`). The diff editor uses its own
  `decorationsOverviewRuler` adaptation (`overviewRulerFeature.zig:22,128-165`).
  This is dead code/deliberate omission, not a functional gap.
- **V8 (low) — fixed.** Overlay widgets support `stackOrdinal`,
  `getMinContentWidthInPx`, `allowEditorOverflow`, explicit coordinates without
  clamping and the separate overflow host; the view layout consumes the
  minimum content width. Content widgets gained secondary anchors/affinity and
  the two-pass fit in C5. Tests cover ordinal stacking, min width, overflow
  routing and unclamped coordinates.
- **V9 (low) — fixed.** Same-z glyph decorations keep the winner glyph and
  join every class name into `combined_class_names`, matching upstream
  `classNames.join`; the one-cell lane itself remains **T**.
- **V10 (low) — fixed.** Direct tests cover a track press (jump toward the
  document end), thumb drag (advances the viewport), drag state and endDrag;
  together with the existing glyph/geometry/wheel/retention tests this matches
  the click/drag coverage claimed in `docs/terminal-ui.md`.
- **V11 (low) — fixed.** The terminal guide loop breaks at the content
  width/in-indent boundary like `indentGuides.ts:141-143`, and
  `editor.guides.bracketPairs` defaults to off. The
  `editor.guides.{bracketPairs,bracketPairsHorizontal,highlightActiveBracketPair,indentation,highlightActiveIndentation}`
  keys are now mapped, including the boolean/`active`/`always` forms.
- **V12 (low) — fixed.** `editor.lineNumbersMinChars`, `editor.lineDecorationsWidth`,
  `editor.showFoldingControls`, `editor.folding` and `editor.foldingStrategy`
  are mapped into the computed options that `syncGutterOptions` forwards; user
  overrides now reach the gutter/folding parts.

### T — TUI host

- **T1 (high) — fixed.** The preview calls `View.setFocused(true)` before its
  first paint, so the ported view-cursor part emits visible render data and
  `syncCursor` places the hardware caret; a standalone regression asserts
  `cursorPresentation()` after focus/paint.
- **T2 (high) — fixed.** `applyTopInset` shifts `overlay_widgets_root` with the
  other editor roots, so corner overlays are placed inside the inset and a
  bottom-right widget no longer floats one inset too high. The search-editor
  query form and editor are siblings in the same mounted document, so the
  header no longer needs a post-composite blit.
- **T3 (medium) — fixed.** `paintBlocks` retains one node per visible block
  and restyles/reuses it on subsequent frames, adding only new blocks and
  releasing nodes whose block disappeared; a regression asserts the same node
  pointer survives a refresh. Upstream keeps block nodes and updates
  style/class (`blockDecorations.ts:77-100`).
- **T4 (medium) — fixed for unchanged frames.** Search Editor and Search
  sidebar layout place their query forms on mount, size and theme changes.
  Editing or toggling an option updates the existing controls before
  presentation. Height and Replace changes rebuild the form structure,
  retaining the InputBoxes. Tests check toolbar and input identity.
- **T5 (low) — fixed.** `View.setTopInset` now calls
  `Editor.setTopInset`, so the two owners cannot diverge; the inset regression
  asserts both values.
- **T6 (low) — fixed.** The fallback status root is created before the
  scrollbar/overlay roots, and its right text is positioned with a computed
  `left` (`cols - rightLength`) instead of the ignored `.right = 0`. A test
  with non-empty right text covers the alignment. Workbench panes still
  disable the row; preview still passes an empty right string.
- **T7 (low) — fixed.** The search editor’s query form and the mounted editor
  share the window document as sibling containers; there is no second
  `CellGrid` composited above the editor surface. The editor’s top inset and
  mouse/cursor paths still account for the header.

### W — Find, suggest, hover, sticky scroll, inlay hints

- **W1 (medium) — fixed.** Seeding uses the upstream 524288-byte cap and
  regex-escapes in regex mode, find-only reopen resets the replace row,
  `FindModel.cannotFind` reveals a selection scope, and find/replace history
  is recorded by a 500 ms window task (`onHistoryDeadline`) instead of only on
  Enter/close; the delayer is canceled on detach. Count/no-results/border
  details remain under R8.
- **W2 (high) — largely fixed.** The host maps `editor.suggest.*`
  quick-suggest, trigger-character, insert-mode, show-deprecated, kind filters,
  selection mode and status-bar keys; insert mode is applied when accepting and
  selection honors first/always/never/trigger. A per-language memory records the
  accepted label and preselects it when matching items return; the browser
  storage persistence is intentionally in-memory for the terminal session. The
  details pane renders Markdown and moves below the list when narrow; its
  scroll/truncation is still capped by panel rows. The list cap is 12 rows.
- **W3 (medium) — fixed.** Actions, transient message, wrapping,
  enable/disable, focus and themed status/action colors are present. Hover parts
  expose the upstream “Copy” affordance through the workbench clipboard, and
  status-bar actions render the resolved command keybinding label and include it
  in the accessible description. Diff and multi-diff panes receive the same
  resolver.
- **W4 (medium) — partial.** Right-click opens the
  registered StickyScrollContext menu. Modifier hover requests definitions
  for the projected span and invalidates the candidate row on completion.
  The controller cancels requests when the pointer leaves or the model
  changes. Clicking uses the shared definition action. The source
  editor owns the peek zone with a shared-model preview. Cross-resource
  preview text remains unported. Border, shadow and
  `stackOrdinal` are otherwise resolved; clicking the blank area right of a row
  navigates locally where upstream requires `isInStickyLine`.
- **W5 (high/medium) — fixed.** The active hovered part is tracked
  (item/index) and `inlay-hint-link` is applied only while the trigger modifier
  is held; the 1500-decoration cap is enforced. `offUnlessPressed`/
  `onUnlessPressed` follow the last mouse event's modifier state (no
  modifier-only emitter, documented). Fixed cursor-line widths pad the next
  render after typing; the label context menu exposes go-to/peek symbol
  navigation plus the label command; hover renders provider hint/label tooltips
  and command affordances.
- **W6 (test, low) — widget test coverage is narrower than the ledger.**
  Find has 3 upstream suites (`findController`, `findModel`, `replacePattern`)
  but no local `find.test`/widget tests; suggest has 2 of 9 upstream files and
  no `suggestModel`/`suggestController`/widget/memory test; hover has 3 files
  but no copy-button test; sticky has its suite; inlay has no test dir
  (matching upstream).
- **W7 (theme, low) — fixed.** Suggest panel border/focus border, selected-kind
  icon, status-row and both match-highlight colors resolve
  `editorSuggestWidget.border`, `.focusBorder`, `.selectedIconForeground`,
  `editorSuggestWidgetStatus.foreground`, `.highlightForeground` and
  `.focusHighlightForeground`; hover status colors were already themed. Details
  render through the terminal Markdown renderer (with the raw-text fallback)
  and are truncated to the panel rows.
- **W8 (high) — fixed for the ported session/model policy.** Quick-suggest
  delay/switch, trigger characters, Enter/commit acceptance, insert mode,
  show-deprecated, kind filters, selection mode, status-bar visibility,
  completion-item command execution and `snippetSuggestions` are wired and
  covered. Per-token quick-suggestion contexts are read from the object form and
  checked against the typed token type; explicit invocation now works with an
  empty prefix. Deferred provider results append and refilter the open session;
  accept inserts undo stops around normal and snippet insertions.
- **W9 (medium) — fixed.** Severity glyphs resolve
  `problems{Error,Warning,Info}Icon.foreground` from the hover palette (with the
  cell fallbacks) instead of hardcoded RGB. The accessible hover text includes
  the status-bar action descriptions and resolved keybinding labels for the
  Copy/action affordances. Ordering is faithful.
- **W10 (medium) — fixed.** The candidate walk now updates its last accepted
  start line after each child, so siblings sharing a start line cannot both
  become candidates. The sticky model provider retains the previous outline
  provider id across updates (and frees it on dispose), so multi-provider
  outlines keep their group.
- **W11 (test, low) — partly fixed.** Coverage now includes completion-model
  ordering/selection-disabled behavior, suggest kind filters and selection-mode
  configuration, status-bar copy/accessibility descriptions, find-history
  debounce, guide settings/defaults and overview theme-id resolution.
  `SuggestMemoryService`, the full suggest-session lifecycle and hover-copy
  integration through a real tab remain untested; `glyphHoverComputer` is
  **F** (lane/line selection, emptiness rule and message order match).

### E — Other editor contribution widgets

| Widget | Verdict | Render gaps |
|--------|---------|-------------|
| Inline-completion ghost text | **P** | Ghost text is injected as `ghost-text-decoration` after the cursor, hides the characters it replaces and is painted with `editorGhostText.foreground/background`/`inlineEdit.modifiedChangedTextBackground`. Multi-line text injects its first line and adds a real additional-lines view zone (ghost colors, no overlay). The warning/short-text border decorations and the full `GhostText`/`GhostTextReplacement` token/parts model are not exposed by the API-only inline-completion bridge; that remainder is explicitly accepted (`ghostTextView.ts:241-340`; `ghostTextView.css:30-71`). |
| Anchor select | **P** | The controller creates the upstream tracked `selection-anchor` decoration (`NeverGrowsWhenTypingAtEdges`), paints one themed `selectionAnchor.background` cell, exposes the “Selection Anchor” hover message through the markdown hover participant, and registers the four editor actions against the decoration range. The browser’s fixed 2px marker narrows to one terminal cell (T). |
| Folding | **P** | `folded-background` now paints `editor.foldBackground` (selection at 30% fallback) and the folded ellipsis uses `editor.foldPlaceholderForeground`; a regression checks the collapsed row tint. Fold `linesDecorationsTooltip` is still dropped (`margin.zig:829`). |
| Code lens | **P** | Known `$(codicon)` markup maps to terminal glyphs (unknown icons drop), `Command.tooltip` becomes the title attribute, and commands are separated by a one-cell gap instead of an invented ASCII `|`; the extra hover underline remains a terminal substitution. |
| Lightbulb / code actions | **P** | The lightbulb carries an owned title/`aria-label` (auto-run, preferred-fix or default) that includes the resolved quick-fix keybinding when available, `role=listbox` and the gutter tooltip. Code-action rows resolve command keybinding accelerators and prefix AI actions with the sparkle marker; refactor/surround/source group headers carry their icon glyphs. Model-content/mouse-enter hiding remains unported. |
| Parameter hints | **P** | Widget id is `editor.widget.parameterHintsWidget`, the overload counter zero-pads (`01/12`), the wrapper caps at ~55 cells (440 px) and the height at `max(editorHeight/4, 12)`, and a signature with docs paints a bottom separator. Remaining: overflow scrollbar for clipped docs and exact pixel padding. |
| Rename | **P** | Input width follows the replaced range (minimum 20, preview 34), placement offers below then above fallback, and the box exposes `role=dialog`/an aria-label. The preview hint label is still hardcoded English and the terminal box uses the themed opaque surface rather than CSS inheritance. |
| Message | **P** | Messages are parsed with the terminal markdown renderer and painted as one row per rendered line (inline link/action handling and the fade animation remain omitted); the overlay carries `role=alert`/`aria-live=assertive`. Upstream’s markdown-string/plain-string API split and opener service are not represented. |
| Peek view | **P** | Secondary title now paints the `.dirname` span, `setMetaTitle` paints `.meta` with the upstream `-` separator, and the primary heading carries its `title` tooltip. The default close action and title-click handling remain caller-owned/absent. |
| Zone widget | **P** | Drag-resize clamps to the editor viewport. When the host surface enables cell borders, `show_frame` paints top/bottom frame borders in `frame_color` on the layout-free border plane (fallback mode still omits them, since CSS borders shifted peek hit targets). `show_arrow` remains a browser-only anchor affordance. |
| Goto error | **P** | Severity frames now resolve `editorMarkerNavigation*` and fall back to the upstream `oneOf(editorError/Warning/Info.foreground, …border)` chain via `ThemeColors.hasColor`; a regression covers `hasColor`. `.message`/`.details` classes remain unused and the related tooltip is still missing. |
| Bracket matching | **P** | Paints `editorBracketMatch.border` as the glyph color plus underline; `editorBracketMatch.foreground` and the 1 px border are missing (`editorView.zig:2712-2716`; `bracketMatching.ts:421-428`). |
| Word highlighter | **P** | `wordHighlightText` uses `editor.wordHighlightBackground` instead of `editor.wordHighlightTextBackground` (`editorView.zig:2702-2703`; `highlightDecorations.ts:27`); border ids are never painted. |
| Snippet placeholders | **P** | Borders are approximated by underlining tabstop text in `editor.snippetTabstopHighlightBorder` / `editor.snippetFinalTabstopHighlightBorder` (the paint path has no cell-border plane); backgrounds remain. |
| In-place replace | **T** | Border replaced by an underline in the bracket-match color, documented. |
| Anchor/ghost tests | — | No tests for anchor select or ghost text; no `messageController`/`codeActionKeybindingResolver` tests. |

### D — Diff and multi-diff render

- **D1 (high) — fixed.** Pure-deletion modified-side fillers now carry a
  revert arrow in their margin (`arrow` zone spec + `build_margin` delegate)
  and click it to revert the mapping through the widget's revert callback. A
  regression paints a deletion-only diff and asserts the `→` cell.
- **D2 (high) — fixed for the vertical scrollbar.** The multi-diff pane now
  reserves its rightmost column, paints a proportional thumb from
  `scrollbarSlider.background`, and supports click/drag scrolling through the
  compressed scroll view. The horizontal bar and workbench scrollable-element
  parity remain future work. A regression paints and drags the thumb.

- **D3 (medium) — fixed for code/region colors.** `lineBackground` maps
  `diff-unchanged-lines` to `diffEditor.unchangedCodeBackground` (dark default
  composited at 16% over the editor background), and the unchanged-region
  disclosure center paints `diffEditor.unchangedRegionBackground`/`Foreground`.
  `unchangedRegionShadow` remains a browser-only shadow.
- **D4 (medium) — fixed.** The inline deleted-code margin root now paints
  `diffEditorGutter.removedLineBackground` (falling back to
  `diffEditor.removedLineBackground`) behind its rows, matching upstream’s
  `.inline-deleted-margin-view-zone`; the action glyph still uses the indicator
  color.
- **D5 (medium) — fixed; overlay effects are T.** Each diff header paints
  `multiDiffEditor.headerBackground` and a cell-border separator from
  `multiDiffEditor.border` (falling back to `focusBorder`); active headers bold
  and the focused state is tracked. The browser `header-hovered`/
  `header-focused` pseudo-element outlines and compact panel-border rules have
  no cell overlay equivalent and remain documented **T** chrome effects.
- **D6 (medium) — fixed; merged edges are T.** Gutter-toolbar buttons paint the
  `editorGutter.itemBackground` pill and resolve
  `editorGutter.itemGlyphForeground` for the normal glyph (falling back to
  `disabledForeground`). Upstream’s adjacent 1 px borders on both editor edges
  share the one terminal divider column (**T**); hover/active pill colors have
  no upstream theme ids and remain omitted.
- **D7 (medium) — fixed.** `createMovedBlock` uses upstream `[4,0,4,4]`
  padding, with a regression, so moved blocks enclose four context lines.
- **D8 (low) — fixed for z-order/background.** Markers paint first and the
  viewport thumb paints last (upstream `.diffOverview` z-index 9,
  `.diffViewport` 10), and the overview paints
  `editorOverviewRuler.background` behind both. The thumb now uses
  `scrollbarSlider.hoverBackground` while hovered and
  `scrollbarSlider.activeBackground` during a drag.
- **D9 (low) — fixed; gutter markers are T.** Multi-diff status `A/D/R`
  resolves `gitDecoration.{added,deleted,renamed}ResourceForeground`. Diff
  gutter `+/-/~`/`│` markers and the current-hunk tint have no upstream
  counterpart and are the documented terminal **T** adaptation.
- **D10 (low) — fixed (bounded rebuild is a performance tradeoff).** The diff
  chrome surface retains its document and root node across paints, clearing
  only the bounded chrome children; focus/hover and the document arena are no
  longer reset each frame. Rebuilding the visible chrome window is O(viewport
  cells), like the shared body surface, and does not change rendered output;
  the under-editor blit order is the documented terminal compositing order.

- **D11 (docs) — fixed.** The former diff-view ledger was reconciled with the
  current ported diff architecture (status table for zones, gutter/toolbar,
  overview, moved blocks, hidden regions, revert/accessible viewer, retained
  chrome and the multi-diff scrollbar; historical findings marked superseded)
  before it was removed. Remaining diff gaps are recorded in §D above.

### O — Render-option and theme mapping

**Mapped (current):** line numbers/min-chars, whitespace, word wrap and column,
wrapping indent, control characters, final newline, line highlight and
focus-only, rounded selection, cursor blinking/style, selection clicks,
multi-cursor modifier, bracket matching, glyph margin, CodeLens, folding
strategy/highlight/imports/max regions/on-off/show controls, inlay hints,
sticky scroll, hover, find, lightbulb, occurrences highlight, parameter hints,
format-on-type, bracket-pair-colorization model options, indentation/tab
options, `editor.wordWrapIndicator`, `editor.stopRenderingLineAfter`,
`editor.padding`, `editor.scrollBeyondLastLine/Column`,
`editor.renderValidationDecorations`, `editor.rulers`,
`editor.scrollbar.{vertical,verticalScrollbarSize,useShadows}`,
`editor.overviewRulerLanes`, `editor.hideCursorInOverviewRuler`,
`editor.quickSuggestions{,Delay}`, `editor.suggestOnTriggerCharacters`,
`editor.acceptSuggestionOnEnter/CommitCharacter`,
`editor.suggest.{insertMode,showDeprecated}`.

**Forced/terminal adaptation:** one cell per line (`lineHeight = 1`); no
alpha-composited backgrounds (colors are resolved against the editor
background); `allowVariableFonts`/`minimap` off; embedded diff sub-editors use
read-only fixed overflow and their own geometry. `wordWrap` starts at `on` as
the terminal pre-settings default but user settings override it; it is no
longer forced after configuration. Bracket-pair guides start on as a documented
terminal default.

**Still unmapped (setting has no effect or terminal-inapplicable):** every
`editor.guides.*`, `editor.minimap.*` (no renderer), font/line-height options
(cell grid), `editor.cursorWidth`, `cursorHeight`, `cursorSurroundingLines`,
`cursorSmoothCaretAnimation`, `overtypeCursorStyle` (cell cursor is a hardware
DECSCUSR shape), `editor.selectionHighlight*`, the remaining
`editor.suggest.show*` kind filters and `suggestSelection`,
`editorOverviewRuler.*` decoration colors besides the background/lanes,
`scrollbarSlider.*` for the editor pane (workbench/themed scrollbar covers the
diff and multi-diff bars), `editor.foldPlaceholderForeground` is mapped but
snippet border ids and `editor.snippet*Border` remain unpainted, and the
`editor.suggest.*` details/status UI options.

**Theme scheme** is now forwarded from the active palette
(`setColorTheme`/`ViewThemeChangedEvent`); it is not fixed to dark. Remaining
theme ids and their status are tracked in R4/D3/D5/D6/D8/D9 and the E table.

**Corrections:** the earlier “forced `stopRenderingLineAfter = -1`”, fixed dark
scheme, and “every scrollbar/ruler/line-number setting unmapped” statements are
historical and no longer true.

### Corrections to Group 2a

- R1: content widgets are also after gutter/scrollbar roots; block
  `movedOriginal`/`movedModified` are the only upstream block classes, so the
  class-mapping sentence is not a gap. Z-order/overflow/stack stand.
- R2 originally missed the overlay render stage. Both groups now
  participate in all four stages. See C7 for cell projection and C8
  for the removed `scratch_text` copy.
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
- The former diff-view ledger §2.3/§3.x/§5/§6/§7 is obsolete; see D11.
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
| Problems | `vs/workbench/contrib/markers/browser/markersView.zig` | `workbench/contrib/markers/browser/markersView.ts` | **T** | Resource rows, severity, selection, scrolling, keyboard navigation and pointer targeting share the marker model. The tree and table share filter options. A retained InputBox supplies history, focus and a delayed projection with an inline badge. The markers controller requests quick fixes. Related-information children and the inline filter toolbar remain open. |
| Terminal panel | `vs/workbench/contrib/terminal/browser/terminalTabbedView.zig`, `terminalRenderer.zig` | `workbench/contrib/terminal/browser/terminalTabbedView.ts` | **T** | Side list, title actions, tab visibility, split groups and sash, cell rendering, and terminal editor hosting. The TUI uses glyphs and quick picks for browser affordances. |
| Markdown preview | `extensions/markdown-language-features/src/preview/*` | markdown preview webview | **T** | Scroll sync, themed cell rendering and chrome are ported; the webview HTML/CSS/script and in-preview link/action surface are terminal-rendered. |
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
- Render remediation Phase 0: initialized terminal `fontInfo` metrics and made
  `ComputedEditorOptions.compute` run on cell-geometry changes from
  `TerminalViewHost`, registering the `View` event handler first so theme/
  layout context updates precede part handlers (C1, V3). Added
  `ViewLayout.configure` for the upstream scroll-beyond/padding content
  geometry and mapped `editor.scrollBeyondLastLine`, `scrollBeyondLastColumn`,
  `editor.padding` and `editor.allowVariableLineHeights`; the terminal defaults
  remain off/0 until the Phase 6 scroll-beyond rollout updates the diff/
  multi-diff consumers and fixtures (C2). Derived validation/font decoration
  filters from the computed options and re-derived them on configuration
  changes (C4). Made the `renderText` buffer optional for the terminal paint
  path and removed `scratch_text` (C8). Forwarded view focus through
  `IViewModel.setFocus` and color-scheme changes through
  `ViewThemeChangedEvent` (C10 focus, theme bus). Added host/view-layout/
  configuration regressions and the `test-view` filters for them. Full
  `zig build test` passes on the Phase 0 tree.
- Render remediation Phase 1a: corrected the editor view root order so content
  widgets paint above the lines but below the gutter/scrollbar/overlay chrome,
  and block decorations paint after the overlay widgets like upstream's
  `blockOutline` (R1). View zones remain above the line layer until explicit
  zone hit testing lands (R9), because the line container otherwise wins
  `elementFromPoint` on zone rows. Guarded `GlyphMarginLanesModel.push` against
  out-of-range lines with a regression test (C11). `zig build test-view`
  passes.
- Render remediation Phase 1b: switched view zones to insertion-ordered
  storage, made `changeViewZones` report changes and invalidate its accessor
  after the callback, and added a host regression for insertion order/removal/
  no-op transactions (V5). Zone paint order above the line layer remains until
  explicit zone hit testing (R9). Updated the call sites that ignored the new
  boolean result.
- Render remediation Phase 1c: restored the upstream -1 outside-window result
  for `ViewLines`/`View` line widths, kept the terminal host's paint-facing
  width wrapper, and validated model positions in `View.getOffsetForColumn`
  with regressions for out-of-window and clamped positions (C9).
- Render remediation Phase 1dw: secondary caret blocks use the dimmed cursor
  foreground family and cursor glyph color instead of reverse video, with
  fallback and themed paint tests (V4).
- Render remediation Phase 1dv: multi-line ghost text via a real additional-lines
  view zone; E ghost row closed as P with the accepted API-bridge remainder.
- Render remediation Phase 1du: single-line ghost text uses injected decorations
  with hidden replaced characters (E ghost row remains P for multi-line).
- Render remediation Phase 1dt: theme ghost-text/removed-text backgrounds
  (E ghost row A→P).
- Render remediation Phase 1ds: anchor-select tracked decoration, themed cell and
  registered actions (E anchor row M→P).
- Render remediation Phase 1dr: focusHighlightForeground for selected suggest
  matches and W7/W9 close-out; W6/W11 test-breadth debt explicitly accepted.
- Render remediation Phase 1dq: terminal definitions/references peek (shared
  PeekViewWidget list body with previews), wired to multi-definition sticky
  navigation and inlay Go/Peek actions; closes W4 and R8 (peek body T).
- Render remediation Phase 1dp: inlay symbol-navigation menu actions
  (definition/type/implementation/references); peek-specific actions remain.
- Render remediation Phase 1do: multi-definition chooser for sticky and inlay
  go-to-definition (terminal peek substitute; W4/R8 partial).
- Render remediation Phase 1dn: sticky Ctrl-hover definition preflight and
  candidate underline (W4 partial).
- Render remediation Phase 1dm: fixed cursor-line inlay widths via padded
  injected text (R8 partial).
- Render remediation Phase 1dl: explicit suggestions at an empty prefix,
  deferred-result refilter regression, and W8 close-out.
- Render remediation Phase 1dk: inlay label right-click context menu with the
  location/command actions (R8 partial).
- Render remediation Phase 1dj: classify R2’s direct chrome painting as the
  terminal paint-boundary T (frame diff + retained roots replace ViewPart
  shouldRender), leaving R8 as the remaining R-group gap.
- Render remediation Phase 1di: correct the R8 inlay-hover status (provider
  tooltips and affordances are rendered), narrowing the gap to fixed lengths
  and the multi-definition menu.
- Render remediation Phase 1dh: sticky Ctrl-click definition query and
  navigation through the workbench host (W4 partial).
- Render remediation Phase 1dg: sticky-row right-click opens the context menu
  with the toggle action, wired through Tab/View/host (W4 partial).
- Render remediation Phase 1df: close D10 (retained chrome; bounded rebuild is
  a performance tradeoff).
- Render remediation Phase 1de: classify D5/D6/D9 browser chrome effects as T
  and record the shared divider column.
- Render remediation Phase 1dd: classify suggest kind letters as the documented
  icon substitution and narrow R8.
- Render remediation Phase 1dc: suggest labels highlight the exact fuzzy match
  positions instead of a contiguous substring (R8 partial).
- Render remediation Phase 1db: suggest labels underline the matched filter
  substring (R8 partial).
- Render remediation Phase 1da: disable find prev/next without an input/matches
  (R8 partial).
- Render remediation Phase 1cz: hidden areas use tracked decorations and follow
  edits, with a regression (C12 fixed).
- Render remediation Phase 1cy: refresh R6 fold background/placeholder status
  (both consumed).
- Render remediation Phase 1cx: ViewOverlays always requests a redraw on
  scroll; C7 classified as the flattened-root T boundary.
- Render remediation Phase 1cw: diff gutter markers resolve
  `diffEditorGutter.*` before the editor gutter fallback (R6).
- Render remediation Phase 1cv: remove View’s duplicate part/overlay event
  fan-out; handlers self-register and tests dispatch through them (C10 fixed).
- Render remediation Phase 1cu: classify R5 secondary cursor shapes and R7
  arrows/overview-width heuristic as documented T substitutions.
- Render remediation Phase 1ct: per-token quick-suggestion contexts
  (`other`/`comments`/`strings`) from the object form (W8 partial).
- Render remediation Phase 1cs: code-action group headers carry their icon
  glyphs (E partial).
- Render remediation Phase 1cr: diff overview thumb hover/active theme colors
  (D8).
- Render remediation Phase 1cq: document the fixed zone/layer hit-test order
  (R1).
- Render remediation Phase 1cp: map and apply `editor.snippetSuggestions`
  (`top`/`bottom`/`inline`/`none`) in the completion model (W8 partial).
- Render remediation Phase 1co: suggest accept inserts before/after undo
  stops, with an undo-grouping regression (W8 partial).
- Render remediation Phase 1cn: completion-item commands execute through the
  workbench command host; W8 ledger refreshed.
- Render remediation Phase 1cm: AI code-action rows carry a sparkle marker
  (E partial).
- Render remediation Phase 1cl: hover retains its root through `updateContent`
  (C6 fixed).
- Render remediation Phase 1ck: hover status actions render keybinding labels
  and include them in accessible text (W3 fixed).
- Render remediation Phase 1cj: lightbulb titles include the resolved
  quick-fix keybinding label (E partial).
- Render remediation Phase 1ci: code-action menu rows resolve command
  keybinding accelerators through the workbench keybinding service (E partial).
- Render remediation Phase 1ch: contribution view state is a string-keyed
  memento map with typed values and upstream-shaped JSON (C10 partial).
- Render remediation Phase 1cg: correct stale R4 theme notes (gutter
  background, scheme/ViewLineOptions, snippet/overview ids).
- Render remediation Phase 1cf: per-language suggest selection memory, applied
  before the initial selection and updated on accept (W2/R8 partial).
- Render remediation Phase 1ce: quick-diff overview decorations carry
  `editorOverviewRuler.{added,deleted,modified}Foreground` ids (R4 partial).
- Render remediation Phase 1cd: find/bracket/word/range overview markers carry
  overview-ruler theme ids (R4 partial).
- Render remediation Phase 1cc: correct R8 hover-copy and inlay press-mode
  status.
- Render remediation Phase 1cb: scrollbar thumb hover uses the themed hover
  color (R7 partial).
- Render remediation Phase 1ca: correct D5 (header background and separator are
  painted; only hover/focus outline overlays remain).
- Render remediation Phase 1bz: direct scrollbar track-jump/thumb-drag
  regressions (V10 fixed).
- Render remediation Phase 1by: find overlay retains its root and replaces only
  rebuilt children via `updateOverlay` (C6 partial).
- Render remediation Phase 1bx: suggest details render Markdown through the
  terminal renderer with a raw-text fallback (W7/R8 partial).
- Render remediation Phase 1bw: refresh W11 coverage (completion model,
  status bar, configuration, history, theme ids) and narrow the remaining
  lifecycle/integration gaps.
- Render remediation Phase 1bv: suggest panel border/focus/selected-icon/status
  theme ids (W7 partial).
- Render remediation Phase 1bu: suggest details pane moves below the list when
  the list lacks side room (R8 partial).
- Render remediation Phase 1bt: reclassify the search-editor header as a
  documented host-composited cell surface (T7 T).
- Render remediation Phase 1bs: hover accessible text includes the status-bar
  action descriptions (W9 accessibility partial).
- Render remediation Phase 1br: marker-hover severity glyphs resolve
  `problems*Icon.foreground` from the palette (W9 partial).
- Render remediation Phase 1bq: map all `editor.guides.*` settings, including
  boolean/`active`/`always` forms (V11 fixed).
- Render remediation Phase 1bp: diff gutter-toolbar glyphs resolve
  `editorGutter.itemGlyphForeground` (D6 partial).
- Render remediation Phase 1bo: map `editor.lineDecorationsWidth` (integer
  form) into the gutter options (V12 fixed).
- Render remediation Phase 1bn: indent-guide loop breaks at the content/indent
  boundary and bracket-pair guides default off like upstream (V11 partial).
- Render remediation Phase 1bm: marker overview decorations resolve
  `editorOverviewRuler.*Foreground` theme ids at paint time, with a regression
  (V6 fixed).
- Render remediation Phase 1bl: resolve upstream
  `editorMultiCursor.secondary.foreground/background` ids for secondary cursors
  and overview markers (V4 partial).
- Render remediation Phase 1bk: hover-part Copy action backed by the workbench
  clipboard, threaded through editor/diff panes, with a status-bar unit test
  and updated marker-hover action expectations (W3 partial).
- Render remediation Phase 1bj: `--preview` focus causes the view cursor part
  to render a caret, with a standalone regression (T1 fixed).
- Render remediation Phase 1bi: correct W2/W3 ledger text (suggest
  configuration, status-bar theming and the 12-row default cap are present).
- Render remediation Phase 1bh: `editor.suggest.showStatusBar` mapped to the
  status row's visibility/height (W8 partial).
- Render remediation Phase 1bg: suggest status row with the selected item's
  Read-more affordance (R8 partial).
- Render remediation Phase 1bf: cell-border-gated zone frame using
  `show_frame`/`frame_color` (E zone partial).
- Render remediation Phase 1be: exact current-line border on the cell-border
  plane when `editor.lineHighlightBorder` is defined, with a regression
  (R4 partial).
- Render remediation Phase 1bd: CodeLens commands separated by cell spacing
  instead of the invented ASCII `|` (E CodeLens partial).
- Render remediation Phase 1bc: inlay-hint press-to-show modes driven by the
  last mouse modifier state, with clearing/rescheduling on toggle (W5 partial).
- Render remediation Phase 1bb: suggest selection-mode mapping
  (`first`/`always`/`never`/`trigger`) with disabled-selection model coverage
  (W8 partial).
- Render remediation Phase 1ba: current find-match border id painted as a
  themed underline (R4 partial).
- Render remediation Phase 1az: rename input range-width sizing, below/above
  placement fallback and dialog aria-label (E rename partial).
- Render remediation Phase 1ay: lightbulb accessible title/aria/tooltip from
  the action set, with owned lifetime (E lightbulb partial).
- Render remediation Phase 1ax: 500 ms find/replace history delayer with
  task cancellation and a debounce regression (W1 fixed).
- Render remediation Phase 1aw: parameter-hint 440px/height caps and
  signature docs separator (E parameter partial).
- Render remediation Phase 1av: snippet tabstop border ids painted as
  underline substitutions (E snippet partial).
- Render remediation Phase 1au: `editor.suggest.show*` kind filters parsed
  into a `SuggestFilters` mask and applied to immediate/deferred completion
  items (W8 partial).
- Render remediation Phase 1at: zone-widget viewport-clamped resizing (E zone
  partial). Frame borders were prototyped but reverted: layout-consuming cell
  borders shifted peek hit targets; they need the cell-border paint plane.
- Render remediation Phase 1as: peek view dirname/meta split, meta separator
  and heading tooltip (E peek partial).
- Render remediation Phase 1ar: message markdown rows and
  `role=alert`/`aria-live` semantics (E message partial).
- Render remediation Phase 1aq: enable upstream scroll-beyond defaults for
  normal editors, disable them on synchronized diff panes, update affected
  view expectations and regenerate chrome goldens (C2 fixed).
- Render remediation Phase 1ap: sticky candidate last-start-line update and
  retained outline provider id across updates, freed on dispose (W10 fixed).
- Render remediation Phase 1ao: goto-error severity fallback chain
  (`editorError/Warning/Info` foreground→border) with a `ThemeColors.hasColor`
  regression (E goto-error partial).
- Render remediation Phase 1an: CodeLens codicon label mapping and command
  tooltip attribute, with a formatting regression (E CodeLens partial).
- Render remediation Phase 1am: delete the test-only duplicate editor widget
  and mark the eager contribution phase finished (C10 partial).
- Render remediation Phase 1al: implement the suggest widget’s retained
  `update` contract (root retained, children moved in), leaving hover/find on
  the replace path (C6 partial).
- Render remediation Phase 1ak: reconcile the O mapping ledger with the
  settings actually mapped by `terminalEditorConfiguration`, the remaining
  forced/terminal adaptations, and the still-unmapped cursor/guide/minimap
  options (O docs fixed).
- Render remediation Phase 1aj: reconcile the former diff-view ledger with the
  current ported diff architecture and mark stale sections historical (D11
  fixed).
- Render remediation Phase 1ai: retain the diff-chrome document/root instead
  of `doc.clear()`, with a root-identity regression (D10 partial).
- Render remediation Phase 1ah: multi-diff header separators
  (`multiDiffEditor.border`) and `gitDecoration.*ResourceForeground` status
  colors (D5/D9 partial).
- Render remediation Phase 1ag: gutter-toolbar `editorGutter.itemBackground`
  pill (D6 partial).
- Render remediation Phase 1af: overview slider z-order (thumb above
  markers) and `editorOverviewRuler.background` tint, with an updated
  combined-overview regression (D8 partial).
- Render remediation Phase 1ae: unchanged-code line tint and unchanged-region
  disclosure colors from the diff theme (D3 partial; shadow remains T).
- Render remediation Phase 1ad: deleted-margin removed-gutter tint (D4) and
  upstream four-line moved-block padding with a regression (D7).
- Render remediation Phase 1ac: multi-diff vertical scrollbar (reserved
  column, themed thumb, click/drag) with a paint/drag regression (D2 partial).
- Render remediation Phase 1ab: pure-deletion diff filler margin arrows,
  wired to the widget revert callback, with a painted-arrow regression (D1
  fixed).
- Render remediation Phase 1aa: parameter-hints widget id and zero-padded
  overload counter, with a formatting regression (E parameter hints partial).
- Render remediation Phase 1z: paint the folding `folded-background` tint from
  `editor.foldBackground` and the ellipsis from
  `editor.foldPlaceholderForeground` (E folding partial).
- Render remediation Phase 1y: honor `editor.suggest.insertMode` (insert
  is the default and both modes overwrite the typed prefix) and
  `editor.suggest.showDeprecated`, with an insert-mode controller regression
  (W8 partial).
- Render remediation Phase 1x: pass the typed trigger character through
  `triggerNow` into `CompletionContext.trigger_character`, with a controller
  regression that captures it (W8 partial).
- Render remediation Phase 1w: map `editor.quickSuggestions`,
  `quickSuggestionsDelay`, `suggestOnTriggerCharacters`,
  `acceptSuggestionOnEnter` and `acceptSuggestionOnCommitCharacter`; forward
  them through the suggest controller host to the model's quick/trigger
  scheduling and acceptance paths (W8 partial). Config mapping is covered by
  the view-settings test.
- Render remediation Phase 1v: `FindModel.cannotFind` reveals the selection
  find scope when no match exists, and `FindModel:` is registered in the
  focused test filter (W1 partial). History debounce remains.
- Phase 1u moved Search query form updates to layout and input events.
  The original form signature has been removed. Result row template
  signatures remain separate.
- Render remediation Phase 1t: retain block-decoration nodes across frames and
  reuse them instead of destroying/recreating the DOM (T3 fixed).
- Render remediation Phase 1s: overlay roots now follow the editor top inset
  (T2 partial), `View.setTopInset` synchronizes the editor owner (T5 fixed),
  and the fallback status row right-aligns numerically and paints before the
  scrollbar/overlay roots (T6 fixed). Search-editor header integration remains
  the T2/T7 step.
- Render remediation Phase 1r: non-ASCII ruler regression (R10).
- Render remediation Phase 1q: move the view-zone layer below `view-lines`
  like upstream and complete explicit zone hit testing (`zoneAt` over the
  solved box tree) with a zone fallback when the ordinary hit is the line
  layer or null. This fixes diff CodeLens/disclosure interaction under the
  upstream order (R9 zone ordering fixed).
- Render remediation Phase 1p: instantiate the ported word-wrap indicator
  overlay on the terminal host, map `editor.wordWrapIndicator`, and paint the
  `↩` cell through `ViewLine` with the themed
  `editorWordWrapIndicator.foreground` (R9 partial). Arrow paint is now live;
  only the missing mid-token/scrollLeft tests and zone ordering remain.
- Render remediation Phase 1o: inlay-hint active-part tracking by
  item/index, `inlay-hint-link` only while the trigger modifier is held, and
  the 1500-decoration cap (R8 partial). Remaining: off-unless-pressed modifier
  state, cursor-line lengths and the context menu.
- Render remediation Phase 1n: hover height uses the upstream 12-cell
  minimum and the available space above/below the anchor; the hover status
  bar is themed from `editorHoverWidget.statusBarBackground`/`foreground`,
  `textLink.foreground` and `disabledForeground` (R8 partial). Still open: the
  copy button and keybinding labels.
- Render remediation Phase 1m: suggest default row cap 12; sticky-scroll
  stack ordinal 10, `editorStickyScroll.border` bottom border and resolved
  shadow color (R8 partial). Still open: suggest drag resize,
  hover sizing/copy/status-bar theming, sticky peek and
  shadow rendering.
- Render remediation Phase 1l: upstream-shaped find match counts (hidden
  empty counter, `? of N`, `MATCHES_LIMIT` `+`, error foreground), find-only
  reopen after a replace session, and 524288-byte regex-escaped selection
  seeding (R8 partial). Still open: disabled find controls, wait/no-cross
  states, history debounce, and the find options widget.
- Render remediation Phase 1k: mapped `editor.rulers`, overview lanes/hide
  cursor, scrollbar vertical visibility/size and `useShadows`; the overview
  projection follows view-layout line offsets (view zones), and ruler
  occlusion walks rendered cell widths instead of UTF-8 bytes (R7/V1/R10
  partial). Remaining: per-ruler colors, overview width from layout info,
  scrollbar hover/active tracking, and the non-ASCII ruler regression.
- Render remediation Phase 1j: consume dimmed/relative/active line-number
  state, paint the gutter background and dimmed/active number colors, remove
  the invented continuation/filler glyphs, anchor the quick-diff marker at
  the decorations column, map the min-chars/folding/show-folding-controls/
  line-decoration-width settings, and join same-z glyph class names (R6/V2/
  V9 partial). Golden fixtures were regenerated for the removed `~` fillers.
- Render remediation Phase 1i: honor cursor visibility in the hardware and
  secondary cursor paths, map `cursorStyle`/`shouldBlink` to DECSCUSR shapes,
  and emit the style from the workbench and preview cursor sync paths. Added
  the preview caret sync (T1) and focus-repaint/visibility regressions
  (R5/T1 partial). Remaining: per-shape secondary cursor cells and the cursor
  width/grapheme fields.
- Render remediation Phase 1h: focused/unfocused selection and current-line
  colors, a focus-aware paint cache/line key, multi-cursor ids, themed overview
  cursor ticks (0.7 alpha), scrollbar slider theme bundle, and the
  `editor.wordHighlightTextBackground`/`editorBracketMatch.foreground` ids
  (R4/V4 partial). Tests cover inactive/focused selection and the thumb/cursor
  defaults. Remaining R4 items are the cell-border find/current-line borders,
  snippet/fold border ids and overview-decoration color lookups.
- Render remediation Phase 1g: consume `fauxIndentLength`, port the upstream
  control-character predicate and styling (`mtkcontrol`, `[U+XXXX]`, DEL,
  BOM/LS/PS/NEL replacement), map `editor.stopRenderingLineAfter` with the
  button-styled `mtkoverflow` run, and populate the model RTL/basic-ASCII
  flags. Unit tests cover faux indent/tab stops, controls and overflow (R3).
- Render remediation Phase 1f: split the coordinated render into
  `prepareRenderText` / `renderTextLines` / `prepareRender` / `renderParts` and
  drive the stages from `TerminalViewHost.renderPartial`; registered
  `ViewCursors` as a real view part and removed the manual prepare/render pass
  (R2 partial). Margin, scrollbar and widget hosts plus the `ViewOverlays`
  container remain for C7/R2.
- Render remediation Phase 1e: added overlay-widget `stackOrdinal` sorting and
  per-preference stack coordinates, `getMinContentWidthInPx` feeding the view
  layout, `allowEditorOverflow` routing and unclamped explicit coordinates, and
  created the terminal overflowing content/overlay hosts on the editor root
  (V8/R1). Tests cover ordinal stacking, minimum width, overflow routing and
  explicit placement. Content widgets gained secondary anchors/affinity and
  the two-pass fit in C5.
- Render remediation Phase 1d: extended the content-widget contract with the
  ordered preference list, secondary position/affinity, overflow flags,
  optional update callback and removal hook. The host now ports the
  primary/secondary anchor reduction, two-pass preference negotiation,
  exact-anchor extent clamping, overflow escape and off-viewport focus
  preservation, and retains containers across frames with focus restoration
  tests (C5/C6 partial). Remaining: `beforeRender`/`afterRender`, the separate
  overflow root wiring, and migrating the existing widgets to `update`.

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
