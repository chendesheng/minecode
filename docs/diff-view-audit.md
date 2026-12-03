# Diff view audit: terminal port vs VS Code 1.147.0

**Status:** all 19 numbered remediation requirements implemented and locally
verified (2026-11-27, code commit `e78d1027`). The historical findings below
describe the re-audited baseline; the verification index and final validation
record provide the current evidence. Browser-boundary substitutions and the
optional external diff-package fallback are described separately. Cross-platform
CI is not claimed by the local validation.
Re-audited after the 2026-11-26 source refactor.
**Date:** 2026-11-25, re-audited 2026-11-26
**Initial audit commit:** `cdde4cf8`
**Re-audited local commit:** `90d001e9`
**Upstream:** VS Code 1.147.0, `vscode/` pinned at
`e31c2e52f563620846caab877103f630ea361b9c`
**Local scope:** `src/vs/editor/browser/widget/diffEditor/**`,
`src/vs/workbench/browser/parts/editor/textDiffEditor.zig`,
`src/vs/workbench/browser/parts/editor/diffEditorCommands*.zig`,
`src/vs/workbench/services/editor/browser/editorService.zig`,
`src/extensions/git/src/{commands,git}.zig`,
`src/vs/workbench/common/editor/diffEditorInput.zig`, and the `src/tui/`
workbench/view glue that opens, paints and routes input.

**Method:** read both implementations and their tests; trace the widget,
workbench, Git extension and TUI call paths; compare the upstream feature
objects, options, commands and view state against the local composition. The
initial audit used code evidence; the later native performance checkpoint
records the benchmark matrix and a sampled render-path investigation.

The reported symptoms are "the diff view seems slow" and "there are missing UI
elements of the diff view". This audit confirms both. It also records several
correctness gaps that are visible as missing or misplaced UI and that should be
fixed together with the presentation work.

---

## Implementation ledger (2026-11-26)

The following changes are implemented in separate commits. The ledger records
progressive implementation checkpoints; the historical findings below remain
useful as a baseline, not as a description of the current source.
The subsequent implementation passes established shared view-zone geometry,
retained both real snapshot models in all modes, and removed the pre-aligned
text representation. Deleted-code zones render only their visible rows using
the original model and the shared line renderer.

| Plan item | Current implementation |
|---|---|
| 1 — worker and snapshot reads | Initial SCM and history diff opens/refreshes resolve owned Git virtual snapshot sources and compute diffs on the native editor worker. A one-second progress deadline, detached stale replies, and a 10-entry content/computation-options cache are implemented. Mounted diff models share the editor worker, debounce model-content events by 200 ms, and schedule computation-option changes immediately. Superseded/closed requests detach from completion; direct isolated construction computes synchronously. The pinned upstream incremental-edit helpers are disabled, so an old result may remain visible during recomputation. |
| 2 — double rendering | Diff tab refresh invalidates both views; rendering is deferred to the frame. |
| 3–4 — gutter and moved coordinates | The shared EditorGutter visits intersecting real-layout hunk bounds with one binary search per viewport; pure deletion and post-zone paint regressions. In a local Debug benchmark of 1,000 40-row traversals, 1k/10k hunk cases took about 19–23 ms instead of 230–320 ms for per-row lookups, with identical checksums (not end-to-end rendering). Moved-block geometry follows the real pane layout. |
| 5 — hidden coordinates | Convert view rows to model rows for line numbers/gutter, use model positions for navigation. The upstream region range model owns both panes' direct hidden areas, independent of generic folding; compact keyboard disclosures and default reveal controls are implemented. Regions remain tracked even with hiding disabled; lower-edge click/drag reveal anchors the first line following the region. The model serializes collapsed ranges. The document-symbol contribution uses the shared cancellable outline service, with a 100 ms content debounce and clickable/keyboard breadcrumb items that reveal hidden modified lines. |
| 6 — narrow fallback | Automatic inline layout across width transitions retains both real text models. Deleted original code uses model-anchored view zones and the shared token/decoration renderer; the optional true-inline mode injects original word text through the shared view projection and renders strikethrough. Width-based layout state and upstream resize cases are ported; the host supplies continuous resize and pointer events, and a 200 ms deadline distinguishes an active resize from a discrete layout. |
| 7 — key routing | Shared editor key dispatch and scroll synchronization restored. Independent contribution controllers attach to both views; focus and mouse/key routing use the active inner editor. Contributions operate on the real original and modified models. |
| 8 — indicators | Margin classes and indicator glyphs are ported. Filler blocks are real view zones, not model decorations. Empty character ranges use a one-cell marker instead of the browser’s three-pixel border. |
| 9 — theme/settings | Both panes receive theme updates; line and filler colors resolve theme IDs. Editor and diff settings are reapplied on configuration events; presentation-only options update the mounted editors without recomputing or replacing either model; computation options update the diff via the worker. |
| 10 — gutter/sash | Current hunk follows the cursor; split ratio validation and disabled-sash behavior corrected. Gutter theme colors are resolved; the sash has its own drag/reset lifecycle. The visible-item traversal, scoped gutter hunk/selection menus, and primary/overflow action cells are ported; Git stages the exact captured changes into the index without writing the working file. Legacy glyph-margin revert buttons use the shared widget view part and honor the upstream option predicates. |
| 11–13 — features | Combined two-lane overview ruler and viewport slider are wired. The upstream `UnchangedRegion` range/reveal model drives disclosure widgets, direct hidden areas, and fold-unchanged glyphs. Moved-block connectors, active borders, hover/cursor state, Compare controls and synchronized comparison alignment are implemented. |
| 14 — commands and swap | Swap reverses mappings, decorations, snapshot identity and title, including inline layout. Exit Compare Move is registered. Upstream command IDs for focus side, toggle inline, explicit view modes, ignore whitespace, switch side with mapped selection, collapse/show regions, and accessible viewer navigation are registered. Toggle settings use their upstream IDs. The retained EditorTitle toolbar uses scoped context and registered menu groups. F5/Alt-F5, F7/Shift-F7, and opening either real side in a regular editor are wired. |
| 15–17 — larger parity | `ViewLayout` whitespace transactions update scroll dimensions and notify listeners before render. View lines, margin, cursor, widgets, scrollbar and mouse targets use zone-aware vertical offsets. The retained ViewZones delegate/node owner renders model-anchored filler and inline deletion content. Accessible viewer owns grouped unified review rows, keyboard navigation, selection/reveal, and a token-rendered retained terminal surface. The editor supports undoable focused-hunk and inner-range revert; the workbench resolves virtual revision resources to distinct model URIs and working files to the shared file input/document. Inline deleted-code margin controls support exact copy to the terminal clipboard, original-model text selection, original line numbers, and version-guarded undoable revert. The SCM change peek uses a retained ZoneWidget/PeekViewWidget and an embedded inline diff over the shared working document and provider URI. It owns its mount, provider selection, navigation, focus, resizable height and scoped SCM action menu. Git stages or reverts one provider change through the registered commands. Multi-diff now mounts independently owned real document/diff models through compressed virtual scrolling and typed template pools. Graph “Open Changes” reads all changed resources on the worker, distinguishes added/deleted/binary sides, and opens a real composite pane with sticky headers, editor-local view modes and registered navigation/collapse actions. Live SCM group/history sources, explicit resource pairs, resource-resolution cancellation, and native URI/encoding handling are wired through the registered source resolver. The optional file-list composite uses the shared compressed object tree, supports responsive collapse, list/tree order, click/keyboard reveal, profile visibility/position/width and accessibility help. Middle-clicking an SCM resource reveals it in its group while preserving the list focus. A source/item-scoped registered file toolbar forwards the URI; binary Open Diff is limited to the button. Reusable child code editor widgets and the general URI model-provider registry are implemented; see the later checkpoints. |
| 18 — state | Refresh retains real resource inputs, models and mounted controls, including split, cursor and scroll; working files are not overwritten by stale snapshot bytes. Working-copy ownership and dirty/save forwarding follow the shared document. Explicit diff word wrap is applied to both sides with the hidden original forced off. Unequal wrapped rows and foreign-zone heights participate in alignment. Unchanged-region visibility follows tracked model ranges across recomputation. The code editor state stores model-position scroll anchors, cursor selections and checksum-checked folding mementos; the diff state adds both pane states and collapsed regions. The composite serializer restores file-to-file diffs through the normal pane creation/configuration path, resolving shared documents and group/resource-keyed state. Virtual Git resources do not have the upstream text-resource serializer. CodeLens follows the upstream diff option (default off), mounts model-anchored rows in both real editors, resolves visible commands and supplies the command picker. The bridge supports provide/resolve/release, provider-change events and typed command arguments, mirrors both real resources independent of focus, and sends UTF-16 model-change ranges through the document lifecycle. The public CodeLens execution command supports both resources, resolution budgets and delayed release. The diff helper registers a whitespace-only-change overlay and timeout notification; settings updates follow the effective modified-resource/language scope. The legacy collapse setting migrates at Eventually with source-preserving JSONC edits. The registered diff accessibility help uses a real read-only editor, focus restoration, resolved shortcuts and verbosity settings. Multi-diff item state preserves selections, collapsed state and the active URI pair through template eviction and variant replacement; the pane state is serialized to a group/resource-keyed value. Source-backed and explicit resource inputs serialize separately from the resolved model set, restoring the pane before the provider activates and applying collapsed/active selection state after current resources arrive. User configuration and profile state are loaded before restored pane creation. The Developer layout-debug action opens a pinned side-editor JSONL report with initial geometry and event-backed structural patches, detached on disposal. |
| 19 — tests | New focused regressions cover input/scroll, narrow transitions, gutter paint, filler grouping, hidden coordinates, theme and swap/refresh. The worker/cancellation/cache tests and SCM integration are in `test-view`. New coverage includes ruler cells/slider, sash reset, independent find, all four upstream unchanged-region range scenarios, whitespace event ordering, zone-row paint, hit testing and scrolling, real snapshot identity, wrapped/foreign-zone alignment, windowed deleted-code rendering, the upstream compact disclosure keyboard and width-based layout scenarios, true-inline injection and empty-range marker paint, accessible viewer navigation, moved-block comparisons, live options preserving editor/model identity, model content events and detached worker replies, editable model/range revert, composite side input events, virtual URI lifetime, shared-file refresh and working-copy reference lifetime. Additional view-state tests cover both panes, model-based scroll anchors across width changes, folding checksums, and real-file composite session restoration with shared documents. All eight cases in upstream `diffEditorWidget.test.ts` are ported, including compact disclosure accessibility/focus, width state and unchanged-region construction. SCM integration covers gutter click, provider switching, embedded focus and cursor, command navigation, selected-change index staging and saved revert/undo. The upstream compressed scroll geometry/anchor cases and typed-template lifecycle cases pass, along with multi-diff widget regressions for original-number options, variants, visible items, binary placeholder, bottom padding, clamped restored scroll and collapsed-template recycling. A real local Git commit checks Graph Open Changes with modified, added, deleted and binary resources, native painting, active code-editor lookup, Alt-F5 navigation and registered collapse/view-mode actions. Native end-to-end open, refresh and interaction measurements are recorded below. |

Local verification through the multi-diff widget: `zig build test --summary all`
(3,539 editor/workbench tests and 310 UI tests passed, 21 skipped; 48/48 build
steps). The subsequent native Graph integration and registered actions passed
`zig build test-view --summary all` (461/461). The real Node extension-host
suite (`zig build test-e2e --summary all`, 18/18) confirms that CodeLens
providers receive each distinct single-diff model before focus changes and
the public execution command releases resolved results. The full suite was
run outside the filesystem sandbox because native watcher tests cannot
receive events within it. Multi-diff extension-host integration, end-to-end
large-file terminal latency and cross-platform CI results are not yet proven.

### Subsequent verified multi-diff checkpoint

The native source, configuration and file-list integration now pass
`zig build test-view --summary all` (480/480), including the live Git group,
middle-click reveal, file-list actions, shared profile preferences, and the
registered file toolbar's source/item-scoped action with typed URI forwarding.
The full suite through the layout-debug checkpoint passes 3,580/3,601
(21 skipped; 48/48 build steps). The four upstream structural JSON-patch
cases and the side-editor live-log/disposal test pass. The source resolver
retains binary resources but reports and omits other model-resolution errors.
Range reveal uses a timed model decoration without moving the selection.

### URI model, extension-host and reusable widget checkpoint (2026-11-27)

* `ITextModelService` now owns the canonical URI document reference collection,
  deferred last-reference disposal, dirty working-model lifetime and registered
  text-content providers. Asynchronous acquisitions of the same URI share one
  load, returning independently owned references; canceled or failed loads
  cannot publish obsolete models. Single and multi-file diff inputs use the
  same resolver. Multi-diff input owns per-resource acquisition and cancellation,
  reports failed resources and retains binary placeholders. Provider change
  events reload existing virtual models in place; Git repository changes use a
  1,100 ms debounce and wait for window focus, without recreating the input.
* The extension-host bridge mirrors all real multi-diff documents independently
  of virtualization. The typed Tabs actor exposes `TabInputTextDiff` and
  `TabInputTextMultiDiff`, including declared resource pairs. Real editor-group
  move/close operations, dirty-close confirmation, tab and group change events,
  and per-resource CodeLens are covered by the Node extension-host suite
  (19/19 before the reusable-widget change).
* A pooled multi-diff template now owns one diff widget and two reusable code
  editor widgets. `CodeEditorWidget.setModel` detaches model registrations,
  cursor tracking and model-bound view-model state while preserving the widget
  and its event subscriptions. `DiffEditorWidget.setDiffModel(null)` releases
  the model-bound Views and features; direct model replacement retains any
  unchanged side's View and emits a single model-change event for each changed
  side. The viewport eviction test checks actual pointer identity across two
  different items, retained model identities and independent restored selections.
  Native contribution adapters still attach/detach their model-bound bindings
  with each View; further upstream contribution lifecycle coverage is needed.

The full suite through the initial reusable multi-diff checkpoint passes
3,611/3,633 (22 skipped; 48/48 build steps). The focused view suite through
same-model and direct replacement goes further, passing 486/486. The resolver
fixtures cover provider-event targeting, a newer event during an immutable
worker capture, and real Git model refresh after window focus. Final full-suite
and end-to-end verification of later changes are still required.

### Shared Quick Diff service and interaction checkpoint (2026-11-27)

* The window owns the Quick Diff model reference collection. Split editors
  and the change peek share one model per canonical resource and computation
  options, with independent reference lifetimes and one worker. Providers
  return original Git URIs; their original models resolve asynchronously
  through the shared text-model service. The worker captures immutable
  snapshots from these models, and the peek mounts the same URI document.
  All providers and fixtures now use URI-only descriptors, with no inline
  content or synthetic original fallback. Snapshots live only in the worker
  request arena, not in published provider metadata. The registered
  `IQuickDiffService` and `IQuickDiffModelService` expose actual provider
  registration/disposal events and typed original/modified result URIs.
  The provider registry matches actual resource URI schemes, authorities,
  parent roots and language selectors; rooted providers have priority over
  unrooted providers.
* The Git primary and secondary providers live in the upstream
  `quickDiffProvider` module. The primary excludes merge/untracked resources,
  non-regular files and Git internals; the secondary is offered only when
  the file is in the index group. Encoded original URIs preserve special
  characters and the quick-diff extension.
* Multi-diff header disclosure and scoped toolbar actions participate in
  retained DOM focus and keyboard navigation; the toolbar has roving focus.
  Hide-unchanged-region drag uses window pointer capture, including motion
  outside the editor and release on cancellation/disposal. Both upstream
  multi-diff layout-debug action cases exercise target selection; native
  auxiliary windows are unavailable, not silently replaced by side groups.

The full suite through the URI-only Quick Diff services passes 3,622/3,644
(22 skipped; 48/48 build steps), and the focused view suite through pointer
capture passes 488/488.

### Registered Git filesystem and encoding checkpoint (2026-11-27)

* `IFileService` owns disposable scheme registration, URI-aware stat,
  immutable read requests and exact change events. Git registers its
  read-only, case-sensitive filesystem provider at window startup; it no
  longer registers the old text-content provider or resolves refreshes
  through a diff-specific snapshot request. The text-model resolver decodes
  raw bytes through the shared text-file codec. Git reads preserve BOM-marked
  UTF-16, distinguish missing resources from binary data, support empty-tree
  hashes, merge-stage `~1`/ `:1` refs and parent-repository submodule patches,
  and expose object sizes and mtime. Initial single-file diffs use the same
  byte decoder and propagate encoding to both real documents.
* Staging or reverting index contents emits the upstream exact original
  resource changes immediately. Repository-wide changes use the 1,100 ms
  focus-gated debounce and cached resource URIs. Cache cleanup retains
  resources for three minutes or while their working file model is open,
  and runs every five minutes; the window disposes the registration, timers
  and listeners with their owners.

The full suite through this checkpoint passes 3,628/3,650 (22 skipped;
48/48 build steps), including real Git conflicts, submodule patches, raw
buffer/stat and binary/missing resolution, shared filesystem change events,
provider cache retention and UTF-16 single-diff integration. Remaining
portable gaps include automatic repository discovery for Git URIs in empty
windows and multi-repository workspaces, further contribution lifecycle
and focus/capture coverage. Native large-diff benchmarks are recorded below. Browser pixel geometry, browser accessibility-tree traversal and
a native separate Agents window remain genuine terminal-boundary adaptations.

### Native focus and gesture checkpoint (2026-11-27)

The upstream Tab Focus action and global change emitter now drive the
workbench context and editor-status entry. Native Tab/Shift-Tab traversal
crosses the real original/modified panes, retained multi-diff header stops,
adjacent items and optional file list without inserting indentation while the
mode is enabled. The native window is the boundary between independently
mounted focus surfaces. Sash, overview slider, unchanged-region drags and
inline deleted-code selection use window capture through mouse release and
cancel on detach. The focused suite passes 490/490 through this checkpoint,
including actual action registration, header-to-body and reverse traversal,
and the exact original text copied after a drag outside the deleted-code zone.

### Repository and extension-host Quick Diff checkpoint (2026-11-27)

* The Git model owns independently registered repositories, with exact/root
  ancestor lookup and resource-scoped filesystem events. Multiple workspace
  roots and initialized configured submodules register SCM and Quick Diff
  providers; Git URI resolution in an empty window discovers the repository.
  The port retains exact Gitlink/submodule URIs, distinguishes deletion
  conflicts from their surviving merge stage, and uses the old path for
  renamed index baselines. The upstream Git configuration parser cases cover
  `.gitmodules`; status events drive the configured, debounced discovery.
  Initial Git URI reads discover repositories and capture status on the worker,
  then publish the repository and its providers on the window dispatcher.
  Cancellation before publication is covered by the focused suite (496/496).
  Direct synchronous filesystem stat retains its synchronous discovery path.
  Linked worktrees follow the upstream filesystem metadata and configured
  detection/limit checks on status events, including detached refs and pruned
  entries. Submodule/worktree scans and workspace-folder additions use the
  immutable repository-open worker. A stable workspace context emits the
  folder delta after configuration is loaded. Removed folders release their
  Git/SCM/Quick Diff registrations independently unless a visible real text
  editor (including mounted multi-diff children) or another workspace ancestor
  retains them. `SCMViewService` owns the latest active editor/repository focus
  and pinned selection; Graph, Git actions, activity counts and the status bar
  follow it. The native integration suite passes 497/497, including cancellation
  before publication and shared-view identity across provider removal and
  reopen. Initial workspace startup and direct stat remain synchronous;
  explicit repository-list selection and working sets are still unported.
* Async Quick Diff queries preserve provider priority and cancellation while
  independently resolving contributed originals. Real extension-host actors
  now register Quick Diff and virtual text content providers through RPC.
  Their originals are shared through the URI resolver. `IModelService`
  registration/removal events mirror the actual unmounted model lifetime
  without a strong reference cycle; the source-control diff-information API
  receives the primary original, modified version and change mappings.

The full suite through this checkpoint passed 3,645/3,669 (24 skipped;
48/48 build steps), the focused repository/submodule view suite passed
494/494, and the actual Node extension-host suite passed 20/20, including
an asynchronous contributed Quick Diff provider, a shared virtual baseline
with URI escaping, in-place content update, and provider disposal.
Further virtual-model minimal-edit and native widget contribution lifecycle
work is in progress.

### Widget contribution and resource-focus checkpoint (2026-11-27)

* The reusable code editor owns its Find, word highlighting, Sticky Scroll,
  Hover, Suggest and CodeLens contribution instances. Find retains the search
  query and controls while replacing its model-bound search; word highlighting
  retains its contribution and serializable view state. Sticky Scroll retains
  its provider and widget, and cancels the old outline on model change.
  Hover and Suggest keep their widgets, cancel stale computations/snippet
  sessions and attach model listeners and native view bindings on replacement.
  CodeLens cancels provider requests and removes old zones before attaching the
  same contribution to the new model. Overlay DOM listeners are removed before
  native node destruction. Scroll events hide hovers before another frame.
* `MainThreadDocumentContentProviders` awaits the minimal-edit worker result
  (or the upstream one-second whole-edit fallback) before replying to the
  extension host. The worker normalizes the model's line endings, preserves
  code-point boundaries and unchanged ranges, and detaches canceled or disposed
  model updates. The port includes both upstream content-provider lifecycle
  cases and the full-range minimal-edit regressions.
* Each view computes its resource/language `editor.tabFocusMode` OR the global
  Tab Focus state and receives configuration events. Scoped DOM tab navigation
  honors widget listeners before yielding at a native pane boundary. Reverse
  traversal enters the prior pane at its last stop without wrapping into
  unrelated controls. The terminal text area is a virtual focus stop.

The full suite passed 3,656 editor/workbench tests and 311 UI tests (24 skipped;
48/48 build steps, 3,967/3,991 total). The actual Node host suite passed 20/20,
including pointer identity for all six contributions across eviction and
rebinding of a real multi-diff template, and the scoped portal tests verify
Tab Focus in both directions without changing the model.

### Contribution instantiation and Find view-zone checkpoint (2026-11-27)

* The code editor contribution registry now owns pending descriptors and
  instantiated contributions in registration order. Eager Find and word
  highlighting preserve their widget lifetime; Sticky Scroll and CodeLens
  instantiate at AfterFirstRender (50 ms fallback), Hover and Suggest before
  first interaction, and Eventually/Lazy registrations follow their upstream
  idle/on-demand policies. Model-bound factory contexts detach before a pooled
  view is released. Native idle/deadline dispatch prioritizes due work.
* Cached inert CodeLens rows remain visible without a provider until the
  upstream 30-second timeout, which only expires the same cache entry.
* Find now owns a real view zone before line 1 rather than a native top inset.
  The zone follows reveal, replace-height, configuration, model and scroll
  events; the fixed overlay and spacer have independent geometry. The code
  editor registry saves/restores the Find widget and word-highlighter mementos
  by their contribution IDs. The focused tests verify creation before paint,
  scrolling and restoration with the same zone, and independent zones in both
  real diff editors.

The full suite through the shared scheduler passed 3,660 editor/workbench
tests and 311 UI tests (24 skipped; 48/48 build steps). The actual Node suite
passed 20/20 after native contribution scheduling, and the focused view suite
passed 499/499 after the Find zone work.

### Provider-backed word highlighting checkpoint (2026-11-27)

* The real code-editor service registry includes both single-diff sides and
  pooled multi-diff editors. Fresh, refreshed and restored single-diff panes
  share the same editor/language-service binding. The window-scoped query
  coordinates registered editor contributions and retains model references
  while asynchronous providers execute. Model-owned decorations persist until
  the last highlighter of the resource detaches. The resource/language options
  drive the independently timed query/render operations, including switching
  between single- and multi-file modes and canceling in-flight merged results.
* The provider contracts implement upstream ordered single-answer, concurrent
  deduplicated semantic merge, textual fallback, and selector-filtered
  multi-document results. The extension-host actors send real resource URIs
  and UTF-16 positions, merge repeated multi-document DTO entries, and
  detach canceled RPCs. The registered `_executeDocumentHighlights` command
  resolves models by URI and reads the resource/language merge option; the
  public `vscode.executeDocumentHighlights` call is exercised by the actual
  Node extension host.

The full suite through the provider actors and registry cleanup passed
3,673/3,697 (24 skipped; 48/48 build steps). The subsequent actual Node suite
passed 21/21, including semantic read/write highlights on both distinct diff
models and the public command. The `hasWordHighlights` context and upstream
F7/Shift-F7 text-focus navigation are now wired; terminal-native screen-reader
announcements, notebook UI and the minimap remain separate native surface gaps.

### Hover lifecycle and provider checkpoint (2026-11-27)

* Both real editors own independent content and glyph/line-number hover
  contributions. The shared hover operation starts asynchronous requests at
  half the configured delay, emits partial results at the full delay, shows
  the loading participant after three delays and cancels obsolete work.
  Glyph hover uses model/lane targets, the glyph-margin decoration messages,
  the shared base HoverWidget and overlay geometry. Native motion and pointer
  leave on pane boundaries cancel before another render. The two editor
  widgets use the same base scrolling container and themed CSS classes.
* Actual Node and JSON-language providers use detached cancellation callbacks.
  Public `vscode.executeHoverProvider` and the recursive variant resolve the
  target model and collect valid results in resolution order, including UTF-16
  DTO ranges. The same command path works for either real diff resource.

The full suite through the asynchronous provider implementation passed
3,682/3,707 (25 skipped; 48/48 build steps). The subsequent focused view suite
passed 500/500, including themed glyph hover painting, and the actual Node
suite passed 22/22, including partial/loading results, pane-crossing
cancellation and public hover execution. See the subsequent checkpoint for
verbosity, context and code-action integration.

### Code actions and workspace refactoring checkpoint (2026-11-27)

* Hover visibility/focus contexts, navigation commands and extension-provider
  verbosity controls now follow the shared hover lifecycle on both panes.
  Provider refreshes retain individual hover IDs and cancel superseded results.
* The shared `CodeActionModel` and oracle retain provider sets, apply upstream
  hierarchical kind filtering and ordering, and schedule automatic queries
  after the cursor/marker/registry events. The registered actions, lightbulbs
  and shared action widget operate on the focused real diff editor, including
  nearby diagnostic quick fixes and keyboard selection. Disabled actions use
  the editor's inline message controller; focused actions decorate their ranges.
* The extension-host bridge resolves code actions with provider identity and
  forwards typed workspace edits through the bulk edit service. Text edits
  resolve the URI model references, check supplied versions, convert UTF-16
  ranges and validate the text group before changing models.
* Refactor preview groups operations by file or category, tracks confirmation
  checkboxes, detects model/file conflicts, and exposes retained read-only
  preview models through the multi-diff source. The registered pane opens
  transient multi-diff inputs and applies only the selected changes; the
  native integration test checks the real preview models and acceptance.

The last actual Node suite at this checkpoint passed 22/22. See the
subsequent workspace edit checkpoint for native verification and remaining
provider-command/hover gaps.

### Workspace file edits and shared undo checkpoint (2026-11-27)

* Text models created through the workbench resolver, normal editor input and
  session deserializer now share one resource-keyed undo service. Closed model
  history retains owned URI identity, bounded heap accounting, a content hash,
  version IDs and the initial snapshot; reopening restores matching history
  rather than retaining pointers into disposed models. Encoded and raw paths
  address the same undo stack.
* Contiguous workspace resource groups execute in order. File creation,
  deletion, rename and copy use the registered working-copy file service,
  preserve raw inverse contents and upstream option semantics, and retain the
  operation in the same undo group as text edits. The native disk provider is
  registered through `IFileService`, not bypassed by the bulk edit service.
* Working-copy file events capture dirty source snapshots and restore target
  models before editor replacement. The editor service consumes the operation
  on the window dispatcher, preserving the active editor, pinned state and
  per-group cursor/view state. An undo-triggered rename does not destroy the
  code editor while its undo call is on the stack.

The full suite through file operations passed 3,727/3,753 (26 skipped; 48/48
steps), including all six upstream `bulkFileEdits.test.ts` deletion cases and
real provider create/copy/rename undo. The subsequent native view suite passed
504/504 with actual checked refactor preview acceptance, mixed file/text
workspace undo/redo, and dirty-file renaming/undo preserving content and cursor
state. Subsequent verification and further contributions are recorded below.

### Public code actions, refactor auto-save and marker hover checkpoint (2026-11-27)

* The registered `_executeCodeActionProvider` command uses the real URI model,
  resolves only the requested valid actions, preserves selection direction,
  and releases provider results after the upstream cache deadline. Node tests
  execute the command on both real diff resources. Text workspace edits install
  labeled single/multi-model undo elements before applying the group.
* Refactor auto-save uses the actual canonical working-copy URI, not a path
  reconstructed from an editor label. The resolver registers mounted and
  unmounted writable file-model working copies for their real lifetime.
  Multi-resource refactor edits save only modified, affected copies when
  `files.refactoring.autoSave` and the request's opt-in are enabled.
* Diagnostic related information and linked code targets retain structured URIs
  through marker ownership and extension-host forwarding. Marker hover renders
  related locations, supplies their accessible text, and sends both mouse and
  keyboard activation through the resource opener. The view regression opens
  the real editable file from either diff pane and checks the UTF-16 position
  after a non-BMP character. The rendered result owns its status request,
  cancellation, delayed checking/empty state and provider action set. Writable
  markers query the full original diagnostic range with the Quick Fix filter;
  the action widget adopts that result without querying the cursor again.
  Read-only markers do not invoke the provider. Status controls wrap and support
  keyboard focus under terminal cell constraints.

The actual extension-host suite through the public code-action execution
passed 22/22 (43/43 build steps). The focused native view suite through marker
quick fixes passed 508/508. The full suite passed 3,741/3,767 (26 skipped;
48/48 build steps). Remaining portable work includes active-editor snippet
edits, closed-resource multi-model undo preparation, marker-hover contributed
menus and the View Problem widget, accessible hover and preview refinements.

### Hover accessibility and marker navigation checkpoint (2026-11-27)

* The registered hover accessible view and help consume the live focused
  editor's rendered parts, react to content replacement and model detachment,
  execute per-part verbosity changes, and return focus to the originating
  pane. Terminal output has no native screen-reader announcement API.
* The marker-hover status menu is resolved against the actual owning
  editor's context, not the currently focused diff side. Activation hides
  the hover, selects the diagnostic range and executes the contributed
  action; the AI action suppresses the redundant menu entry.
* The marker navigation service tracks severity/position ordering and live
  marker changes. The registered View Problem and next/previous commands
  open a retained PeekView/ZoneWidget on the actual model, with message,
  code and related-resource links, title menu, wrapping and stale-marker
  handling. Cross-file navigation continues after the resolved editor is
  mounted through the shared editor service.

The native view suite passed 511/511 including the marker-navigation title
action and cross-file regressions. The full suite at the earlier marker
model checkpoint passed 3,743/3,770 (26 skipped and one timing-sensitive
Quick Access responsiveness failure); the final suite must reverify that
case. Active-editor snippet edits, closed-resource workspace undo
preparation and preview refinements remain in progress.

### Active workspace snippets checkpoint (2026-11-27)

* The lazy `SnippetController2` owns the session on the real code editor,
  independently of Suggest. Model detachment, undo and cursor-selection events
  clear or advance snippet state; the terminal Suggest widget consumes the
  controller's active-choice event. The next/previous/leave/accept commands
  and all four snippet context keys are registered for the actual focused
  control.
* Bulk-edit requests and previews retain a detachable reference to the
  initiating editor and recheck model identity after resource resolution.
  A live writable target uses the snippet controller for mixed snippet and
  literal edits, escaping the latter; unmounted/other-resource edits use
  the parser's plain-text fallback. Editor operations append to the existing
  workspace undo group without inserting a new stop between models.
* The initiating cursor command suppresses transient model-event and
  layout-remapping cursor changes until its computed selections are
  published. This restores the upstream deletion and nested-tabstop cases
  without disabling cursor recovery in other panes.

The focused suite passed 90 tests with one explicitly skipped upstream case
and zero failures, including all 41 active cases in the current controller
suite, 15 legacy controller cases, existing snippet session/Suggest tests,
and a real Git diff workspace edit exercising tabstops, mixed literal text
and shared undo/redo. Closed-resource undo preparation and refactor preview
refinements remain; full regression verification is running.

### Closed-resource undo, preview and direct editor contribution checkpoint (2026-11-27)

* The model undo/redo participant resolves closed affected text models through
  the URI resolver. It holds acquired references for the group, cancels
  obsolete preparation, checks stack versions after resolution, and releases
  references before continuing. A changed or missing model follows the
  workspace-element split path; the initiating editor receives the resulting
  selection asynchronously. Tests reopen saved files, cancel resolution,
  remove a file during preparation and grow the resource stack map in flight.
* Refactor preview preserves expanded and focused identities independently
  for its category and file grouping modes. The registered panel-title
  grouping action, context menu and tree disclosure operate on the retained
  tree; the first ten roots are recursively expanded, with explicit collapse
  state distinguished from default expansion.
* `diffEditor.contribution.zig` owns the upstream gutter hunk/selection revert
  actions, secondary title actions for showing moved code and opening the
  accessible viewer, and the two legacy diff-review command aliases.
  The code-editor service registers the stable diff widget for its lifetime.
  Typed toolbar arguments resolve the original and modified URI pair rather
  than the active pane. Two primary actions occupy the two gutter cells;
  remaining actions use overflow. Read-only resources suppress revert; the
  gutter validates the captured versions on activation and revert rejects an
  out-of-date diff. The generic editor
  delegation resolves the modified control, independently of the focused
  original contribution. Switch Side also supports the dry-run selection
  result without mutating focus.
* `registrations.contribution.zig` owns the ten upstream decoration variants.
  Pure insertions/deletions carry both the line and whole-line character
  decoration; normal multi-line character ranges fill through the row end
  where the upstream overlay would emit a full-width rectangle. The terminal
  clips that range to cells and uses the resolved character tint where two
  translucent browser backgrounds would composite. Theme color IDs are shared.
* Diff settings preserve upstream numeric bounds, deprecated algorithm aliases
  and requested package identifiers. The native algorithm provider owns its
  fallback to built-in advanced diff when the optional JS/Wasm package is not
  installed. The Git blob size setting accepts zero for unlimited reads.
  Detailed diff results expose the real line/inner-range mappings; the
  legacy line result also contains the original and modified character
  coordinates, omitting character arrays for pure insertion/deletion.
  Generic subeditor controls remain stable even before/after model attachment.
  Navigation follows the modified exclusive-range reveal, including wrapping
  from the last modified line before an EOF deletion. Compact smart mode
  retains the first defined decision for the attached model, as upstream
  does, rather than changing layout every time an edit changes the hunks.

The preceding full regression pass after snippets was 3,802/3,829 (27 skipped;
48/48 steps). The closed-resource undo and preview probes passed 10/10 and
38/38 respectively. The focused diff action/decoration suite passed 87/87;
the subsequent focused suite passed 90/90 with real multiline tail, detailed
result, EOF navigation and inactive-diff revert coverage. The full regression
pass through the initial option validation passed 3,810/3,837 (27 skipped).

The compact-layout live-edit regression exposed a shared interval-tree bug:
relative node coordinates and max-end bounds had been unsigned even though
the upstream right-subtree delta may make them negative. The correction
uses signed relative coordinates throughout insertion, deletion, rotation,
edit and normalization, including the TextModel EOL-change path; only the
resolved absolute UTF-8 offsets cross back to unsigned. Both the actual
diff editing regression and the focused interval-tree insertion/edit/
deletion regression pass. The final focused run passed 94/94.

### Requirement-by-requirement verification index

The original numbered plan in §8 is the acceptance scope. The source and
regression names below are current, unlike the historical line numbers in
Appendix A. The widget tests live in
`src/vs/editor/test/browser/widget/diffEditorWidget.test.zig`; native workbench
integration tests live in `src/tui/workbench.test.zig`. All TypeScript files
in the pinned `editor/browser/widget/diffEditor/` directory now have
corresponding Zig files at the same relative path; this inventory alone is not
the proof of behavioral coverage.

| Item | Current owner and proof |
|---|---|
| 1 | `diffProviderFactoryService`, `editorWorkerService`, model-content events in `diffEditorViewModel`, Git URI resolver, 200 ms debounce, 1 s progress, 10-entry cache. "worker drops superseded results and detaches on dispose", "content events recompute the real model diff", benchmark cached refresh matrix. |
| 2 | `Tab.refresh`, shared View event/render pipeline, retained two-pane widget; the benchmark records viewport render/layout counts during input. |
| 3 | `utils/editorGutter` and `features/gutterFeature`: binary search then visit intersecting item bounds. 1k/10k hunk benchmark with identical checksums and layout-only timings. |
| 4 | Real layout offsets for gutter/moved connectors, not materialized display rows. "gutter paints pure deletions and hunks after fillers", "moved blocks connect real ranges and compare them through view zones". |
| 5 | `UnchangedRegion`, `HideUnchangedRegionsFeature`, direct ViewModel hidden areas, document-symbol breadcrumb service. "unchanged disclosure owns direct hidden areas and its fold glyph", "bottom unchanged reveal anchors the following line", model-coordinate navigation and upstream compact disclosures. |
| 6 | `DiffEditorOptions.WidthBasedLayout`, `DiffEditorViewZones`. "narrow panes keep deleted text in inline layout", "large deleted-code view zone renders only visible rows", both upstream smooth/discrete resize cases. |
| 7 | Delegated modified control and independent focused editor dispatch. "keyboard navigation reaches the focused editor and syncs scrolling", "Diff editor commands resolve the active snapshot pane through their service", native focus traversal. |
| 8 | `registrations.contribution`, `DiffEditorDecorations`, shared DecorationsOverlay and view-line renderer. Indicator, empty marker, whole-line insertion/deletion and multiline continuing-row paint regressions. |
| 9 | `textDiffEditor.computeConfigurationForResource`, live configuration and theme events, `diffEditorOptions.normalize`. "live options preserve both models and recompute only diff options" and "inner editor options follow inline and hide-unchanged layout"; native diff helper/configuration test. |
| 10 | Scoped registered hunk/selection toolbar, legacy revert feature and sash. "git scm integration stages selected inner changes through the diff gutter" includes real stage, revert, undo, inactive-diff URI-targeted revert; mouse-capture/reset cases. |
| 11 | Direct hidden areas, disclosure controls and serialized model ranges. All four upstream UnchangedRegion cases and both compact keyboard disclosure modes. |
| 12 | `OverviewRulerFeature` and two-lane viewport slider. "combined overview reserves two lanes and scrolls both panes"; window pointer capture regression. |
| 13 | `MovedBlocksLinesFeature`, block decorations, comparison view zones and Exit Compare Move. Connector/active comparisons and inline suppression cases. |
| 14 | `diffEditor.contribution`, `commands`, workbench `diffEditorCommands` and retained title menu. Native menu, move toggle, accessible viewer, aliases, dry-run side switching, open side, navigation/EOF-wrap, swaps and refresh. |
| 15 | Shared model-anchored `DiffEditorViewZones`/renderLines and `InlineDiffDeletedCodeMargin`. Real model identity, wrapped/foreign-zone alignment, visible deleted rows, original selection/copy/revert, injected true-inline strikethrough. |
| 16 | `AccessibleDiffViewer`, dedicated grouped model and retained line surface. Group/line navigation and reveal, accessible-only mode, registered accessibility help and return focus. |
| 17 | Code-editor contribution registrations on both real models, model-lifetime cancellation; native independent Find, Hover/marker/code actions, Suggest/snippets, Sticky Scroll, word highlights, menu, Quick Diff peek, workspace edit/undo and extension-host integration regressions. |
| 18 | Two model-position editor view states, collapsed ranges, resource/group memento, serialized file and multi-diff inputs, live working document, CodeLens, word wrap and model resolver. View-state restoration/checksummed folds, native composite restoration, CodeLens provider/command tests. |
| 19 | All eight pinned widget scenarios (two compact disclosure variants, two width-layout cases, four UnchangedRegion cases), additional model/paint/input/worker/lifecycle tests, real Git integration and the recorded native benchmark matrix. Final build and suite totals are recorded after the verification gates. |

The terminal boundary substitutions are fixed-cell geometry, typed CSS class
rules (no selector engine, transforms, CSS transitions, shadows or subpixel
units), resolved cell colors instead of alpha-composited rectangles, glyphs
instead of browser icons/SVG and retained keyboard navigation instead of a
browser accessibility tree and screen-reader/audio services. They do not
replace the portable diff/model/feature state. The optional external JS/Wasm
diff package itself is not bundled; its documented built-in fallback is
distinct from a terminal rendering limitation. Independent SCM repository
working-set selection and unrelated extension API coverage are tracked
separately from the numbered diff-view plan.

### Final local validation (2026-11-27)

Code verified at `e78d1027` against the pinned upstream
`e31c2e52f563620846caab877103f630ea361b9c`; both upstream submodules were
left unchanged. Direct diff-editor source correspondence is 24/24 files,
and all eight pinned widget scenarios are represented in the registered suite.

| Gate | Result |
|---|---|
| `zig build` | Passed (native application) |
| `zig build test --summary all` | 3,814/3,841 passed; 27 skipped, zero failures/crashes, 48/48 build steps |
| `zig build test-view --summary all` | 519/519 passed; 43/43 build steps |
| `zig build test-e2e --summary all` | 22/22 passed; real Node extension-host integration, 43/43 build steps |
| Focused diff and interval-tree regressions | 94/94 passed |
| `zig build check-workbench` | Passed |
| `zig fmt --check` | Passed on the changed Zig files |
| `git diff --check` | Passed on the committed range and worktree |

The full and native suites run outside the filesystem sandbox so the native
watcher tests can receive filesystem events. The final working tree retains
only the seven pre-existing, unrelated user edits; no submodule pin changes
or source changes were discarded. Stale disposable Zig binary caches were
pruned, leaving roughly 10 GiB free after the final suites. This is local
macOS verification, not a Linux/Windows CI result. The benchmark matrix
below is the measured earlier Debug checkpoint rather than a claim that
all large-file diff performance costs have disappeared.

### Native performance measurements (2026-11-27)

The opt-in `zig build bench-open --summary all` benchmark exercises native
Git acquisition, the asynchronous snapshot worker and the actual workbench
pane and retained frame. The second Debug run passed 8/8 benchmark tests
(43/43 build steps): 90 open cases (3 file sizes × 5 change patterns × 3
computation budgets × move detection on/off), 15 cached refreshes, and three
50-row interaction runs. The [complete open matrix](diff-view-benchmark.csv)
includes both model/view line counts, authored decorations, view zones and
memory measurements. These are local measurements, not cross-platform or
upstream-browser comparisons.

Default 5,000 ms budget, move detection off; times are milliseconds, rounded
to the nearest millisecond. All cases return a first frame; a timed-out result
is explicitly marked rather than claimed as the exact diff.

| Lines | Pattern | Git acquisition | Diff + handoff | Mount | First frame | Total | Hunks / timeout |
|---:|---|---:|---:|---:|---:|---:|---|
| 1,000 | identical | 16 | 0 | 30 | 30 | 77 | 0 |
| 1,000 | one | 16 | 2 | 30 | 31 | 79 | 1 |
| 1,000 | many | 16 | 26 | 32 | 31 | 106 | 100 |
| 1,000 | insert_all | 16 | 0 | 25 | 18 | 59 | 1 |
| 1,000 | delete_all | 16 | 0 | 26 | 18 | 60 | 1 |
| 10,000 | identical | 16 | 3 | 140 | 229 | 388 | 0 |
| 10,000 | one | 16 | 15 | 140 | 228 | 400 | 1 |
| 10,000 | many | 16 | 2,316 | 164 | 238 | 2,735 | 1,000 |
| 10,000 | insert_all | 16 | 1 | 82 | 119 | 219 | 1 |
| 10,000 | delete_all | 16 | 1 | 77 | 117 | 211 | 1 |
| 100,000 | identical | 20 | 30 | 839 | 2,216 | 3,105 | 0 |
| 100,000 | one | 19 | 147 | 841 | 2,289 | 3,296 | 1 |
| 100,000 | many | 18 | 5,067 | 855 | 2,190 | 8,132 | 1 (timeout) |
| 100,000 | insert_all | 18 | 11 | 463 | 1,114 | 1,605 | 1 |
| 100,000 | delete_all | 19 | 11 | 401 | 1,111 | 1,541 | 1 |

At 100,000 lines the unlimited many-hunk diff returned all 10,000 hunks,
taking 236.4 seconds for computation/handoff (239.8 seconds to frame) with move
detection off, and 230.3 seconds (233.8 seconds total) with it on. The 100 ms
budget returned a coarse mapping after about 214 ms of computation; the
5,000 ms budget returned a coarse mapping after about 5.07 seconds. The
deadline is cooperative, not a hard wall-clock limit. Even identical
100,000-line files spend roughly 2.2 seconds in first-frame work in this
Debug build, so opening a large diff is not instantaneous. Insertion/deletion
of the complete 100,000-line file uses one zone and two authored decorations
per pane, rather than 100,000 materialized filler lines.

Window allocation peak deltas were about 58.5 MB for a 100,000-line identical
or coarse-diff case and 71.4 MB for the exact 10,000-hunk case. Cumulative
process peak RSS across the matrix was 1.33 GB; it includes all previous
cases and is not an isolated per-document memory measurement.

All 15 refreshes hit the calculation cache; total elapsed milliseconds:

| Lines | Identical | One | Many | Insert all | Delete all |
|---:|---:|---:|---:|---:|---:|
| 1,000 | 39 | 40 | 40 | 39 | 37 |
| 10,000 | 46 | 51 | 50 | 41 | 41 |
| 100,000 | 110 | 168 | 173 | 73 | 74 |

Steady-state 50-row scroll/input measurements (microseconds unless noted):

| Actual hunks | Scroll p50 / p95 (ms) | Gutter layout p50 / p95 | Mouse p50 / p95 | Key p50 / p95 | Key frame p50 / p95 (ms) |
|---:|---:|---:|---:|---:|---:|
| 100 | 4.646 / 4.753 | 18 / 19 | 17 / 18 | 85 / 154 | 3.057 / 3.094 |
| 1,000 | 4.703 / 4.778 | 23 / 24 | 17 / 18 | 119 / 849 | 3.276 / 3.344 |
| 10,000 | 5.035 / 5.313 | 32 / 34 | 17 / 18 | 465 / 8,236 | 6.448 / 6.729 |

The gutter visits 250 visible items over the interaction sample at each hunk
count, with 51 viewport renders out of 100 events and one full layout solve per
pane. A native sample of the first run identified a whole-document dynamic
bracket-decoration lookup while computing glyph-margin lanes. The port now
follows upstream `View._computeGlyphMarginLanes` and calls
`TextModel.getAllMarginDecorations`; the terminal margin class lookup also
requests only authored line decorations, since dynamic bracket color
decorations have no gutter classes. The regression checks that glyph-margin
layout does not force the bracket tree to materialize. This fixes a real
unnecessary dependency, not the dominant large-file initial rendering cost.


> **Current status (2026-12-03).** This document describes the implementation as
> audited on 2026-11-26 and is retained as history. The portable diff pipeline
> has since been reworked: dedicated `diffEditorViewZones/`, `gutterFeature.zig`,
> `overviewRulerFeature.zig`, `hideUnchangedRegionsFeature.zig`,
> `movedBlocksLinesFeature.zig`, `revertButtonsFeature.zig`,
> `accessibleDiffViewer.zig` and `diffEditorSash.zig` now exist; the diff chrome
> is a retained DOM surface; multi-diff has a vertical scrollbar; pure-deletion
> fillers show revert arrows; unchanged/deleted/moved/overview/gutter chrome is
> themed. The current render verdicts and remaining gaps are tracked in
> `docs/view-audit.md` §D. Sections below that say "absent", "no", or
> "ad-hoc" are historical unless the current-status table explicitly keeps them.
>
> | Area | Current state | Remaining gap |
> |---|---|---|
> | View zones / inline deleted code | Ported `diffEditorViewZones` with fillers, margins and revert arrows. | D4 tint now ported; horizontal/DOM parity not claimed. |
> | Gutter / toolbar | Ported gutter feature with cursor-driven hunk, toolbar pills and themed separators. | Hover/active pill colors, modified-edge separator (D6). |
> | Overview ruler | Combined two-lane ruler, thumb above markers, themed background, click/wheel. | Hover/active thumb states (D8). |
> | Moved blocks | Connectors, compare state, four-line padding. | — |
> | Hidden unchanged regions | Disclosure widgets, counts, breadcrumbs, collapse/show-all commands, themed center. | Browser shadow is **T**. |
> | Revert / accessible viewer | Revert buttons and the accessible diff viewer are ported. | — |
> | Multi-diff | Header separators/status colors, vertical scrollbar. | Compact borders, horizontal bar (D2/D5). |
> | Diff chrome | Retained document/root. | Per-frame child rebuild and under-editor blit order (D10). |

## 0. Historical re-audit update (2026-11-26)

The source tree changed substantially after the first audit, mainly through the
portable-workbench split (`src/tui/workbenchWindow.zig`,
`src/vs/workbench/services/editor/browser/editorService.zig`,
`src/extensions/git/src/commands.zig`) and the generic editor-view injection
(`DiffEditorWidget(View)` / `DiffView(View)`). This revision re-checked every
finding at commit `90d001e9` and updated the evidence paths.

What changed:

* The diff widget no longer imports `src/tui/editorView.zig`. It is a generic
  `DiffEditorWidget(comptime View: type)`, and `textDiffEditor.zig` is generic
  over the injected `View`; the composition root supplies the real terminal
  view (`src/vs/workbench/browser/parts/editor/editorPane.zig:24`,
  `src/vs/workbench/services/editor/browser/editorService.zig:109-170`). This
  is an ownership/import-boundary refactor, not a behavior change to the
  alignment, gutter, decorations or navigation logic.
* Diff configuration moved from `Workbench` to
  `textDiffEditor.computeConfiguration`
  (`src/vs/workbench/browser/parts/editor/textDiffEditor.zig:27-80`). It is
  still the same reduced option projection, read when the diff is opened or
  refreshed.
* Diff opening/snapshot resolution moved to
  `EditorService.openSnapshotDiff` plus the Git extension
  (`src/vs/workbench/services/editor/browser/editorService.zig:109-170`,
  `src/extensions/git/src/commands.zig:458-485`,
  `src/extensions/git/src/git.zig:534-562`). The reads remain synchronous on
  the UI-thread path.
* Normal editor keys now flow through the `CodeEditorWidget` input boundary
  (`IEditorKeyTarget` / `codeEditorWidgetTerminalInput.zig`). The diff path was
  not changed: it still calls `View.dispatchKey` directly and never invokes the
  editor dispatcher, so the keyboard finding remains.
* New upstream-path test files now exist
  (`src/vs/editor/test/browser/widget/diffEditorWidget.test.zig`,
  `src/vs/workbench/test/browser/parts/editor/textDiffEditor.test.zig`), but
  they contain the same terminal helper/pane cases as before. The upstream
  compact-disclosure, width-layout and `UnchangedRegion` tests are still not
  ported.
* `src/tui/editorView.zig` now resolves character backgrounds and moved-block
  borders through the theme (`diffEditor.insertedTextBackground`,
  `diffEditor.removedTextBackground`, `diffEditor.move*.border`). Diff views
  still never receive the palette because both theme paths skip diff tabs, and
  whole-line/filler backgrounds remain hard-coded.
* No functional change was found in the gutter coordinate bug, the narrow
  modified-only fallback, the hide-unchanged folding model, the synchronous
  diff computation, the per-input double refresh, the filler-line explosion,
  swap state, or command coverage. All findings below still apply.

Verification note: the audit is documentation-only. At `90d001e9`,
`zig build check-workbench` passes, and
`zig build test-view --summary all` passes with 368/368 tests once Zig's global
cache is redirected into the writable workspace
(`ZIG_GLOBAL_CACHE_DIR=$PWD/.zig-cache/global`); the default `/root/.cache/zig`
write is denied by the sandbox. The findings below come from code-path reading
plus the existing test sources.

---

## 1. Executive summary

The current diff view is a working **read-only, two-snapshot comparison**, but
it is not yet a port of the upstream diff editor's view layer. The line-diff
model and a subset of model decorations are shared with upstream; the rest is a
terminal-only composition:

* two read-only `Editor`/`View` instances built from **pre-aligned display
  texts**;
* whole-line/character/filler decorations applied directly to the two snapshot
  models;
* a one-cell hand-painted center gutter;
* mouse-only split resizing;
* no view zones, no widget/view-part orchestration, no diff-specific overlays.

Upstream instead composes two full `CodeEditorWidget`s with a diff view model,
view zones, a gutter with an action toolbar, a sash, a combined overview ruler,
moved-block line connectors, hide-unchanged-region widgets, an accessible diff
viewer, revert buttons, and the normal editor contributions (find, hover,
context menu, etc.). Most of those have no local equivalent.

Highest-impact findings:

1. **Diff pane keyboard input is effectively disconnected from the editor.**
   The diff key path ends at `View.dispatchKey`, which only dispatches to a
   focused DOM widget and never invokes the editor command dispatcher. Normal
   tabs call `codeEditorWidgetTerminalInput.handleKeyEvent` (which does invoke it);
   diff tabs do not. Arrow/Page/Home/End/selection/fold/copy/find keys are
   therefore no-ops unless a widget owns DOM focus. See §3.2.
2. **Narrow widths lose deletions.** When the pane is narrower than the
   hard-coded 50-cell threshold, the widget paints the modified pane only and
   does not switch to inline mode. Deleted content exists only in the original
   aligned text, so it disappears from the UI. Upstream switches to the inline
   view using `useInlineViewWhenSpaceIsLimited` and the configurable breakpoint.
   See §3.3.
3. **Opening/refreshing a diff blocks the TUI thread.** Diff computation is
   synchronous inside `DiffEditorWidget.create`, with a default 5 s budget and
   an unbounded budget when `diffEditor.maxComputationTime` is `0`. Upstream
   computes in a worker, caches results, and shows progress. See §4.2.
4. **The aligned-display representation explodes for whole-file changes.** A
   new/untracked file is represented as N filler lines in the original snapshot
   plus one `diff-filler` model decoration per filler line. Upstream uses one
   view zone per changed block with a pixel height. This is both memory and
   open-time cost. See §4.3.
5. **Display-row and real-line coordinates are mixed.** The gutter and moved
   block decorations use real model line numbers while the editor view is
   indexed by aligned display rows. Pure deletions get no gutter marker at all,
   and markers after earlier fillers are shifted. Hide-unchanged folding
   additionally invalidates the line-number map and navigation because folding
   changes view-line numbering without any conversion. See §5.
6. **The diff view never receives the active theme or live editor settings.**
   `TextEditorConfiguration.applyToTab` and `TerminalWorkbench.applyThemeToParts`
   skip diff tabs; whole-line/filler/gutter colors stay hard-coded dark-theme
   constants and the newer themed character/moved-border mappings never receive
   a palette. Diff options are only read when the widget is created. See §3.10.

A short version of the verdict: the diff **model/decoration subset is partial**;
the diff **view layer is an ad-hoc terminal painter**, and several visible
features are missing rather than merely simplified for a cell grid.

---

## 2. Pipeline comparison

### 2.1 Upstream composition

```text
original text model ─┐
                     ├─ DiffEditorViewModel (worker/cache, observable)
modified text model ─┘
        │
        ├─ DiffEditorDecorations  (line/char/empty/moved model decorations)
        ├─ DiffEditorViewZones    (alignment view zones; inline deleted-code zones)
        ├─ HideUnchangedRegionsFeature (collapsed-region widgets/view zones)
        ├─ OverviewRulerFeature   (combined two-lane ruler + viewport slider)
        ├─ DiffEditorGutter       (per-hunk toolbar, current hunk from cursor)
        ├─ MovedBlocksLinesFeature(SVG connectors + overlays + view zones)
        ├─ AccessibleDiffViewer   (alternative line review panel)
        └─ RevertButtonsFeature   (glyph-margin revert controls, writable only)
        │
        └─ two full CodeEditorWidgets (all editor contributions, options,
           find/hover/context menu/sticky scroll, view state)
```

Relevant upstream sources:

* orchestration: `vscode/src/vs/editor/browser/widget/diffEditor/diffEditorWidget.ts`
* options: `.../diffEditorOptions.ts`
* view model: `.../diffEditorViewModel.ts`
* full sub-editors: `.../components/diffEditorEditors.ts`
* view zones: `.../components/diffEditorViewZones/diffEditorViewZones.ts`
* decorations: `.../components/diffEditorDecorations.ts`
* gutter: `.../features/gutterFeature.ts`
* overview ruler: `.../features/overviewRulerFeature.ts`
* hide unchanged: `.../features/hideUnchangedRegionsFeature.ts`
* moved blocks: `.../features/movedBlocksLinesFeature.ts`
* accessible viewer: `.../components/accessibleDiffViewer.ts`
* sash: `.../components/diffEditorSash.ts`
* workbench pane: `vscode/src/vs/workbench/browser/parts/editor/textDiffEditor.ts`

### 2.2 Local composition

```text
original text buffer ─┐
                      ├─ splitOwnedLines (one allocation per line)
modified text buffer ─┘
        │
        ├─ DiffEditorViewModel.compute()   (synchronous, on the TUI thread)
        ├─ computeAlignedRows()            (arrays of display rows, fillers)
        ├─ buildDisplayText()              (full aligned text copy per side)
        └─ two read-only Editor/View instances over those text copies
              │
              ├─ DiffEditorDecorations (model decorations on the aligned text)
              └─ hand-painted one-cell gutter + mouse split drag
```

The concrete terminal view is injected by the composition root
(`EditorService`/`editorPane`), and snapshot diff opening now lives in
`EditorService.openSnapshotDiff`. The local pipeline replaces upstream's
**layout-time view zones** with **pre-materialized aligned text**. This is the
root of both the missing UI (unrelated features have nothing to attach to) and
several coordinate bugs (the view line no longer equals the model line).

### 2.3 File/feature map

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

| Upstream | Local | Status | Note |
|---|---|---|---|
| `diffEditorWidget.ts` | `diffEditorWidget.zig` | **Ad-hoc collapse** | Generic `DiffEditorWidget(View)` with the terminal view injected by the composition root; one widget still owns panes, decorations, gutter, input and layout. No `View`/view-part/feature lifecycle. |
| `diffEditorOptions.ts` | `diffEditorOptions.zig` | **Partial** | Small option subset; many upstream options are absent or ignored (§3.10). |
| `diffEditorViewModel.ts` | `diffEditorViewModel.zig` | **Partial** | Compute/state/normalize only. No `isDiffUpToDate`, async/cancellation, incremental edits, unchanged regions, moved comparison or serialization. |
| `diffEditorEditors.ts` | `diffEditorEditors.zig` | **Partial** | Pane-width math only. No full editor option sync or contributions. |
| `diffEditorViewZones/` | `diffEditorViewZones.zig` | **Terminal substitution** | Aligned rows instead of view zones; loses wrapping/inner-hunk/foreign-zone alignment and creates one row per filler. |
| `diffEditorDecorations.ts` | `diffEditorDecorations.zig` | **Partial** | Line/filler/char classes exist; indicators, margin classes, empty markers, current moved block and theme colors do not. |
| `gutterFeature.ts` | `gutterFeature.zig` + `paintGutter` | **Partial/ad-hoc** | Marker helpers only; no action toolbar, no cursor-driven current hunk, wrong coordinates. |
| `overviewRulerFeature.ts` | `overviewRulerFeature.zig` | **Partial** | Constants plus an unused `collect`; actual markers are per-side model decorations. No combined ruler/viewport slider. |
| `hideUnchangedRegionsFeature.ts` | folding ranges in widget | **Ad-hoc substitution** | No disclosure widgets, counts, reveal controls or breadcrumbs; folding breaks display-row coordinates (§5.3). |
| `movedBlocksLinesFeature.ts` | absent | **Missing** | Only block decorations; no connectors, overlays, active/hover state or moved-block view zones. |
| `revertButtonsFeature.ts` | absent | **Missing (read-only scope)** | Upstream also suppresses these for read-only diffs; local snapshots are always read-only. |
| `diffEditorSash.ts` | inline in `dispatchMouse` | **Partial** | Invisible one-cell drag; no reset, min-width policy, disabled state or boundary sash. |
| `accessibleDiffViewer.ts` | absent | **Missing** | No accessible review panel and no `onlyShowAccessibleDiffViewer`. |
| `commands.ts` / `diffEditor.contribution.ts` | `diffEditorCommands.zig` + `diffEditorCommandsService.zig` + `src/tui/workbench.zig` | **Partial** | Four commands only; no inline/whitespace/focus/open/collapse/accessible-viewer commands or title actions. |
| `textDiffEditor.ts` | `textDiffEditor.zig` | **Partial** | Read-only snapshots; `computeConfiguration` projects the option subset. No view-state save/restore, live option application, model reuse or diff-editor contributions. |

---

## 3. Missing UI elements

### 3.1 Complete visual-element checklist

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

| Element | Upstream | Local | Effect |
|---|---|---|---|
| Original + modified panes | yes | yes | Present. |
| Line numbers | yes | yes | Present for real rows; filler rows blank. |
| Changed-line backgrounds | yes | yes | `line-insert` / `line-delete` model decorations. |
| Changed-character backgrounds | yes | yes | `char-insert` / `char-delete`; terminal has no alpha. |
| Insert/delete line indicators (`+`/`-`) | yes (`renderIndicators`) | **no** | `lineDecorationsWidth` is forced to 0 and no `linesDecorationsClassName` is set. |
| Gutter tint / margin class | yes (`gutter-insert`/`gutter-delete`) | **no** | `marginClassName` is not set. |
| Center gutter separator | yes (sash/gutter area) | partial | One-cell `│`/`+`/`~`/`-`; no toolbar, hover or theme. |
| Per-hunk action toolbar | yes (`DiffEditorHunkToolbar`) | **no** | Read-only scope removes revert actions, but the toolbar/affordance is absent entirely. |
| Current hunk highlight follows cursor | yes | partial | Follows command index only; gutter uses wrong coordinates. |
| Split sash | yes | partial | Mouse drag works; no visible handle/reset/min-width/disabled state. |
| Combined two-lane overview ruler | yes (30 px strip) | **no** | Per-side scrollbar markers only; `collect` is unused. |
| Overview viewport slider / click-drag navigation | yes | **no** | No diff-specific overview hit testing. |
| Hide-unchanged-region disclosure widget | yes (`N hidden lines`, toggle, reveal top/bottom, breadcrumbs) | **no** | Generic folding only. |
| Collapse/show-all unchanged commands | yes | **no** | No commands or title actions. |
| Moved-block connector lines | yes (SVG) | **no** | Block decorations only. |
| Active moved-block highlight / compare overlay | yes | **no** | No hover/click/compare state. |
| Inline deleted-code injection (true inline view) | yes | **no** | Inline mode interleaves whole rows; no `before` deleted text. |
| Inline deleted-code margin actions | yes (copy line(s), revert) | **no** | No lightbulb/context actions; read-only removes revert but copy is still useful. |
| Inline overview-ruler markers | yes (through line decorations) | **no** | Inline decoration options have no overview-ruler entries. |
| Accessible diff viewer | yes | **no** | No panel, no command, no `onlyShowAccessibleDiffViewer`. |
| Find widget in either pane | yes (full sub-editor) | **no** | Diff tabs never create controllers; key path does not dispatch to editor. |
| Hover / diagnostics / code actions | yes (full sub-editor) | **no** | Same reason. |
| Context menu | yes | **no** | Diff mouse path has no context-menu branch. |
| Sticky scroll / word highlighter / suggest | yes (full sub-editor) | **no** | Controllers are not created for diff tabs. Bracket matching and the other `View`-level parts still run. |
| Diff editor title actions / toolbar | yes | **no** | No editor-title contribution for diff. |
| Diff code lens | optional upstream | **no** | Option not represented. |
| Word wrap (`diffEditor.wordWrap`) | yes | **no** | Option not represented; snapshots use the default wrap. |
| Theme-aware diff colors | yes | **partial** | Character and moved-border colors resolve through `themedColor`, but diff views never receive the palette and whole-line/filler/gutter colors stay hard-coded dark. |
| Live editor settings/options | yes (`updateOptions`) | **no** | Snapshot editors skip `applyEditorSettings`; diff options read only at create. |
| View state persistence | yes (`saveViewState`/`restoreViewState`) | **no** | Refresh/reopen recreates the widget and loses scroll/split/current change. |
| Editable modified side / revert | yes for writable workbench diffs | **not implemented** | Intentional read-only snapshot scope, not a terminal limitation. |

### 3.2 Keyboard/editor contribution routing (critical)

Local path:

* `src/tui/app.zig:836-838` sends every diff key to
  `Tab.handleDiffKey`.
* `src/vs/workbench/browser/parts/editor/editorPane.zig:503-506` calls
  `DiffView.handleKey`.
* `src/vs/workbench/browser/parts/editor/textDiffEditor.zig:312-314` calls
  `DiffEditorWidget.dispatchKey`.
* `src/vs/editor/browser/widget/diffEditor/diffEditorWidget.zig:700-703`
  forwards to `View.dispatchKey`.
* `src/tui/editorView.zig:895-901` only dispatches the event to the focused DOM
  element and returns false when there is none.

The editor's real key path lives in
`src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig:159-189`: it calls the hover/suggest/find
controllers, then `view.dispatchKey`, then `dispatch(editor, event, is_pasting)`.
Diff tabs never reach the last step, and because `ensureControllers` returns
early for diff tabs (`editorPane.zig:324-325`), none of the controllers exist.
The editor root also is not a focusable DOM node, so `View.dispatchKey` normally
has no focused element and returns false.

Effects:

* Arrow keys, PageUp/PageDown, Home/End, selection movement, folding keys and
  Ctrl+C are not handled by the snapshot editor.
* Ctrl+F (and all other editor commands) never reaches the editor command
  registry; there is no find widget anyway.
* Only workbench-level keys handled before the diff branch (`Alt+Down/Up`,
  Ctrl+W, group/tab shortcuts) and mouse input work.
* The test suite exercises `Alt+Down`/`Alt+Up` through `handleTabKey` and a
  code-editor command on the focused original pane
  (`src/tui/workbench.test.zig:8359-8379`), but it never sends a plain
  arrow/Ctrl+F key through the diff path, so this gap is not visible in CI.

Upstream diff panes are ordinary `CodeEditorWidget`s
(`diffEditorEditors.ts:64-65,103-139`), so every editor keybinding and
contribution applies automatically.

### 3.3 Width fallback and inline mode (critical)

* `src/vs/editor/browser/widget/diffEditor/diffEditorWidget.zig:481-483`
  defines side-by-side as `render_side_by_side and width >= minimum_side_by_side_width`.
* `:298` sets `inline_mode` once from `!render_side_by_side`; a width fallback
  does **not** enable inline mode.
* `:628-643` paints only the modified pane when `sideBySide()` is false.
* `minimum_side_by_side_width` defaults to 50 cells
  (`diffEditorOptions.zig:34-35`) and is not read from configuration.
* The upstream default is different: `useInlineViewWhenSpaceIsLimited: true`
  and `renderSideBySideInlineBreakpoint: 900` with automatic/temporary inline
  switching (`diffEditorOptions.ts:33-54`; layout at
  `diffEditorWidget.ts:157-181`).

Consequence: resizing a diff below 50 cells hides every deleted line and every
deletion background, and does not show the inline diff the user expects. The
README already documents the modified-only fallback, but this is a visible
feature loss, not just a layout choice.

The inline mode itself is also an approximation. `buildInlineDisplay`
(`diffEditorWidget.zig:72-163`) interleaves full deleted and inserted rows in one
editor. Upstream's default inline view inserts the deleted code through view
zones (`diffEditorViewZones.ts:190-286`) with its own deleted-code margin,
wrapping, indicators, copy/context actions and overview-ruler zones; the
optional true-inline view injects deleted text before the modified range
(`diffEditorDecorations.ts:61-84`). Local inline mode has none of those
affordances and, in addition, omits overview-ruler entries from its inline
decorations (`diffEditorWidget.zig:179-184,406-407`).

### 3.4 Indicators, gutter tint and empty ranges

* `diffEditorWidget.zig:357-358` calls `setLineDecorationsWidth(0)` on both
  snapshot editors.
* `DiffEditorDecorations.createWholeLine` (`components/diffEditorDecorations.zig:291-299`)
  sets only `className`/`isWholeLine`; it never sets
  `linesDecorationsClassName` or `marginClassName`.
* `render_indicators` is stored in the decoration config
  (`diffEditorWidget.zig:384-388`) but `buildOptions`
  (`components/diffEditorDecorations.zig:124-134`) never reads it.
* Upstream uses `diffLineAddDecorationBackgroundWithIndicator` /
  `...Delete...WithIndicator` and sets `lineDecorationsWidth: '2ch'`
  (`registrations.contribution.ts:29-56`;
  `diffEditorDecorations.ts:39-50`; `textDiffEditor.ts:318-324`).

Result: no `+`/`-` signs in the line-number area, no `gutter-insert` /
`gutter-delete` tint, and `diffEditor.renderIndicators` has no observable
effect.

The dedicated empty-range marker is never used: `Config.show_empty_decorations`
defaults to false (`diffEditorDecorations.zig:34-38`) and is never populated
from `diffEditor.experimental.showEmptyDecorations` (upstream defaults to true:
`vscode/src/vs/editor/common/config/diffEditor.ts:24-28`). Empty ranges
therefore fall back to a generic zero-length `char-insert`/`char-delete`
decoration instead of the upstream `diff-range-empty` marker.

### 3.5 Center gutter/toolbar and current hunk

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

`paintGutter` (`diffEditorWidget.zig:659-688`) paints one cell:

* it scans all mappings for every visible row;
* it uses `mapping.line_range_mapping.modified` (real model line numbers) and
  compares them to a **display row**;
* a pure deletion has an empty modified range, so it never matches and gets no
  marker at all;
* the "current" style is keyed off `current_change` (the last
  next/previous command), not the cursor position;
* only the glyph is painted; there is no gutter background, hover, action
  toolbar, click-to-focus or theme.

Upstream's gutter is a 35 px column with per-hunk toolbar items, current hunk
derived from the modified cursor, hover layouts and split-sash integration
(`gutterFeature.ts:35-260`). Even with a read-only diff (which removes revert
actions), the cursor-driven current-hunk feedback and gutter surface are still
upstream behavior.

The marker coordinate bug is detailed in §5.1.

### 3.6 Split sash

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

`dispatchMouse` (`diffEditorWidget.zig:707-749`) treats the one gutter cell as
the drag target and stores `split_ratio`. Missing compared with upstream
`DiffEditorSash` / `SashLayout`
(`components/diffEditorSash.ts:18-96`; used at `diffEditorWidget.ts:328-341`):

* no visible sash or hover/active affordance (only `.vertical` pointer shape);
* no double-click/reset;
* no upstream 100 px minimum editor width policy (local clamps the ratio only,
  `diffEditorOptions.zig:53-59`; drag clamps 0.2..0.8 at
  `diffEditorWidget.zig:723-727`, upstream validates 0.1..0.9);
* no disabled-state handling when `enableSplitViewResizing` is false (the drag
  flag is still set);
* no boundary sashes.

### 3.7 Overview ruler

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

Local behavior is per-side: whole-line decorations carry `overviewRuler`
entries (`diffEditorDecorations.zig:291-299`) and the normal editor scrollbar
paints them. `overviewRulerFeature.collect` exists but is only used by its unit
test (`features/overviewRulerFeature.zig:34-59,61-86`).

Upstream renders a dedicated 30 px strip outside the modified pane with two
lanes (removed/inserted), a viewport slider, and click/wheel delegation
(`overviewRulerFeature.ts:20-170`; layout in
`diffEditorWidget.ts:309-326`). Consequences:

* no combined two-lane diff overview;
* no viewport rectangle;
* no click/drag navigation on the overview;
* `diffEditor.renderOverviewRuler = false` removes decorations but the local
  view still reserves its normal two-cell scrollbar/overview column
  (`View.refresh`/`flush` always call `setScrollbarWidth(overviewRulerWidth(...))`
  in `src/tui/editorView.zig:1855-1858`), so the pane does not regain the space
  upstream does.

The file header documents the per-side choice as a terminal simplification. The
remaining gaps are that the combined interaction is absent and the option is not
a real layout toggle.

### 3.8 Moved blocks

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

Only model decorations exist:

* `DiffEditorDecorations.update` applies `movedOriginal` / `movedModified`
  block decorations (`components/diffEditorDecorations.zig:172-188`).
* The inline path adds similar block decorations
  (`diffEditorWidget.zig:851-902`).

Missing:

* connector lines between the original and modified blocks (upstream SVG in
  `movedBlocksLinesFeature.ts:31-220`);
* placeholder view zones/overlays at the moved ranges;
* active/hover moved-block state and the "compare moved code" interaction
  (`activeMovedText`, `movedTextToCompare`);
* active `currentMove` state: `editorView` can paint a themed
  `diffEditor.moveActive.border`/`diffEditor.move.border`, but no code ever
  appends `currentMove` to the moved block class;
* the side-by-side-only gating of `showMoves` (upstream
  `diffEditorOptions.ts:69`; local adds moved decorations in inline mode too,
  and its tests assert that).

In addition, the moved block ranges are applied with **real model line
numbers** instead of the aligned display rows used by the rest of the aligned
representation, so they can be misplaced after any filler row.

### 3.9 Hidden-unchanged regions

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

Local `hide_unchanged_regions` is implemented by adding collapsed user-defined
folding ranges to the aligned snapshot models
(`diffEditorWidget.zig:361-370,912-947`; inline variant `:766-809`). Upstream
creates:

* a 24 px collapsed-region widget per region with a disclosure toggle,
  "N hidden lines" label, breadcrumbs, reveal-top/bottom click/drag targets and
  `Show Unchanged Region` affordance
  (`hideUnchangedRegionsFeature.ts:279-345`);
* unchanged-line decorations and fold glyphs (`:190-235`);
* collapse-all/show-all commands and `allUnchangedRegionsShown` state;
* a dedicated unchanged-region model (`UnchangedRegion`, reveal preferences)
  whose hidden ranges are view-level, not model-level
  (`diffEditorViewModel.ts:458-636`).

Local consequences:

* the UI is a generic fold row; no hidden-line count, disclosure, drag reveal or
  breadcrumbs;
* no collapse-all/show-all commands;
* the region is a **model fold**, so it changes view-line numbering; the
  line-number map and navigation are not converted and become wrong after a
  fold (§5.3);
* the "whole file unchanged" special case is not handled; local can fold most
  of an identical file, while upstream suppresses unchanged-region widgets for
  that case (`hideUnchangedRegionsFeature.ts:95-101`).

### 3.10 Theme and live editor settings

`TextEditorConfiguration.applyToTab` returns immediately for diff tabs, apart
from the zen-mode line-number override, which touches only that option
(`src/vs/workbench/browser/parts/editor/textEditor.zig:140-160`).
`TerminalWorkbench.applyThemeToParts`
(`src/tui/workbenchWindow.zig:3527-3546`) and `refreshOpenViews` (`:3564-3570`)
skip diff-tab views. The snapshot editors are created once with default options
(`diffEditorWidget.zig:319-360`), and diff line/filler/gutter colors remain
hard-coded dark-theme constants (`src/tui/editorView.zig:293-302`;
`components/diffEditorDecorations.zig:40-47`). `editorView` does now route
`diffEditor.insertedTextBackground`/`removedTextBackground` and
`diffEditor.move*.border` through `themedColor` (`editorView.zig:2667-2670`,
`1661-1664`), but diff views never get the palette.

So a diff tab:

* keeps hard-coded dark diff backgrounds regardless of the active theme;
* does not get `editor.lineNumbers`, `editor.folding`,
  `editor.renderLineHighlight`, etc. when settings change;
* does not repaint on a theme change;
* does not react to any `diffEditor.*` option change until the diff is reopened
  or `Refresh Diff` recreates the widget.

The workbench projection in `textDiffEditor.computeConfiguration`
(`src/vs/workbench/browser/parts/editor/textDiffEditor.zig:27-80`) is also
reduced: `renderIndicators` is passed but unused, `renderOverviewRuler` only
removes model markers, and
`renderMarginRevertIcon`, `renderGutterMenu`, `diffWordWrap`, `diffCodeLens`,
`originalEditable`, `accessibilityVerbose`, `onlyShowAccessibleDiffViewer`,
`renderSideBySideInlineBreakpoint`, `useInlineViewWhenSpaceIsLimited`,
`compactMode`, `hideOriginalLineNumbers`, `experimental.showEmptyDecorations`
and `experimental.useTrueInlineView` are absent. The full default type exists at
`src/vs/editor/common/config/diffEditor.zig:24-55` but is not wired into the
widget.

`DiffEditorDecorations.setConfig` exists
(`components/diffEditorDecorations.zig:115-122`) but has no caller.

### 3.11 Commands, title actions and context menu

Only four diff commands are registered (`src/vs/workbench/browser/parts/editor/diffEditorCommands.zig:9-14`):

* `workbench.action.compareEditor.nextChange`
* `workbench.action.compareEditor.previousChange`
* `workbench.action.compareEditor.swapSides`
* `workbench.action.compareEditor.refreshDiff`

Missing from the upstream command set (`diffEditorCommands.ts:17-28,31-140`):

* toggle inline / side-by-side / automatic view mode;
* toggle ignore-trim-whitespace;
* focus primary/secondary/other side;
* open active diff side;
* collapse all / show all unchanged regions;
* accessible diff viewer next/previous;
* toggle show-moved-code-blocks;
* revert hunk/selection (not applicable while read-only, but also not exposed);
* diff code lens.

The terminal now has a Source Control `git.openFile` path that opens the
modified side through `open_active_diff`
(`src/tui/workbenchWindow.zig:793-800`), but there is no upstream
`workbench.action.compareEditor.openSide` command or diff title action wired to
it.

There are also no diff editor-title actions or context menu entries
(`diffEditor.contribution.ts:21-75`; title menu items for moved blocks and the
accessible viewer). The command palette therefore cannot reach many features,
and the tab/editor title exposes no diff action.

The next/previous behavior is also different: local cycles an index
(`diffEditorWidget.zig:548-566`), while upstream finds the next/previous change
relative to the modified cursor and plays accessibility signals
(`diffEditorWidget.ts:724-756`). Moving the cursor does not update the local
current change.

### 3.12 Swap, refresh and view state

`DiffEditorWidget.swapSides`
(`diffEditorWidget.zig:592-608`) swaps the editor/view pointers and widget
labels only. It does not:

* update `DiffView.model` labels, `DiffEditorInput` name/description or the tab
  title;
* swap the inline representation (it is a no-op in inline mode);
* recompute navigation maps: `revealChange` still uses
  `aligned.mappings[index].modified`, but after the swap that editor displays
  the original aligned side;
* preserve view state.

Upstream swap replaces the workbench input with the swapped untyped diff
(`diffEditorCommandsService.ts:179-220`), so title/identity/order change
together.

`DiffView.replace`
(`src/vs/workbench/browser/parts/editor/textDiffEditor.zig:274-293`) creates a
complete new widget before destroying the old one. It loses split ratio, scroll
position, cursor, current change and any view state, and re-runs the synchronous
diff and display-text construction. `EditorService.openSnapshotDiff` invokes it
for both `Refresh Diff` and re-opening an existing diff tab from SCM
(`src/vs/workbench/services/editor/browser/editorService.zig:120-129`).

Upstream restores diff view state through
`saveViewState`/`restoreViewState` and `TextDiffEditor.restoreTextDiffEditorViewState`
(`textDiffEditor.ts:135-159,193-210,423-447`).

### 3.13 Read-only snapshots (scope divergence, not a terminal limitation)

Both local snapshot editors are read-only
(`diffEditorWidget.zig:351-354`). Upstream's working-tree diff has an editable
modified side (subject to input readonly state) with revert buttons, code lens,
editing, undo and context actions. This is a deliberate scope decision already
documented in the README, but it explains why several upstream diff affordances
cannot simply be ported as-is. When scoping future work, distinguish:

* **terminal substitution** (one-cell gutter, no alpha, per-side overview);
* **read-only scope** (no revert/edit/discard);
* **unfinished port** (missing indicator/gutter/hide-unchanged/overview/
  accessible viewer/contributions/options/theme).

Only the third category is implementation debt rather than a documented scope
or terminal constraint.

---

## 4. Performance findings

No profiler was run. The findings below are confirmed code-path costs; the
reported "slow" behavior should be measured after the suggested instrumentation
to establish which term dominates on the user's files.

### 4.1 Cost model

| Phase | Local evidence | Cost | Upstream |
|---|---|---|---|
| Text acquisition | `openDiff` -> `resolveDiffTexts` -> `diffTextFor` -> `git.readRef`/`readWorkingFile` (`src/extensions/git/src/commands.zig:461-477`; `git.zig:534-562`) | Two sequential synchronous Git/file reads before the widget is created | Async editor input resolution |
| Diff computation | `DiffEditorWidget.create` calls `diff_model.compute()` synchronously (`diffEditorWidget.zig:276-284`) | Blocks the TUI thread up to `maxComputationTime` (default 5000 ms; `0` = infinite, `defaultLinesDiffComputer.zig:119-125`) | Worker + cancellation + progress + cache (`diffProviderFactoryService.ts:44-170`, `diffEditorWidget.ts:458-469`) |
| Text duplication | `splitOwnedLines` allocates every line (`:993-1000`), `buildDisplayText` copies the whole side (`:1008-1019`), then two editor models are created (`:319-345`) | At least 3 explicit copies per side plus the model/piece tree; per-line allocation overhead | Existing text models; view zones do not copy text |
| Alignment data | `computeAlignedRows` writes one entry per display row (`diffEditorViewZones.zig:75-188`) | O(total aligned lines), including N fillers for a whole-side change | One alignment/view zone per changed block/alignment (`diffEditorViewZones.ts:190-340`) |
| Filler decorations | One `diff-filler` decoration per filler row (`diffEditorDecorations.zig:233-246,191-197`) | O(N) model decorations for an untracked/deleted file; interval-tree memory | Filler is layout (view zone), not a model decoration |
| First render | `layout` + `selectInitialChange` refresh both views during `create` (`diffEditorWidget.zig:435-436,536-590`) | Two forced renders before the first workbench frame | Diff becomes visible after async diff; rendering is scheduled |
| Per-input refresh | `app.zig:959-967` calls `Tab.refresh` after every input batch; diff branch force-refreshes both panes (`editorPane.zig:363-366`); `View.refresh` invalidates then renders immediately (`editorView.zig:1477-1480`) | Two full editor renders per input batch, even for ignored keys/mouse motion | View render scheduling/coalescing |
| Per-frame gutter | `paintGutter` scans all mappings for each visible row (`diffEditorWidget.zig:669-687`) | O(visible rows × mappings) on every frame | Gutter items are laid out per hunk; current hunk found by cursor |
| Refresh/reopen | `DiffView.replace` rebuilds the entire widget (`textDiffEditor.zig:276-293`) | Recompute + re-allocate + re-decorate + lose state | Model swap/update and view-state restore |
| Theme/settings | Diff tabs are skipped (`src/vs/workbench/browser/parts/editor/textEditor.zig:140-160; src/tui/workbenchWindow.zig:3538-3545`) | Avoids work, but requires reopen/refresh to see changes | `updateOptions` and theme-driven repaint |

### 4.2 Blocking diff computation (P0)

`DiffView.create` calls `DiffEditorWidget.create`
(`textDiffEditor.zig:193-207`), which runs `compute()` synchronously before the
first frame. `maxComputationTime` is a UI freeze budget, not a background
budget:

* default `5000` ms (`diffEditorOptions.zig:26`);
* `0` selects `InfiniteTimeout`
  (`src/vs/editor/common/diff/defaultLinesDiffComputer/defaultLinesDiffComputer.zig:119-125`);
* `computeMoves` can add significant work when `diffEditor.experimental.showMoves`
  is enabled;
* there is no cancellation token or progress UI.

This is the most likely explanation for "opening a big diff hangs", and a
plausible explanation for general sluggishness on large files. The existing
`EditorWorkerService` (`src/vs/editor/browser/services/editorWorkerService.zig`)
already provides the native worker/request/reply pattern used by quick diff; the
diff widget does not use it.

Before `create` even runs, `openDiff`
(`src/extensions/git/src/commands.zig:461-477`) resolves both sides
synchronously through `resolveDiffTexts`/`readRef`
(`src/extensions/git/src/git.zig:539-562`; `git show --textconv`, capped by the
configured timeout) or `readWorkingFile`. That adds up to two blocking
Git/file operations on the same TUI-thread path. `readRefCached` exists but the
diff open path uses `readRef`; a `Refresh Diff` repeats the reads and the
computation.

### 4.3 Aligned-text/filler explosion (P0)

For a whole-file insertion (untracked file) or deletion, the shorter side is
materialized as N filler rows:

* `computeAlignedRows` stores N `null` entries in each side's display array;
* `buildDisplayText` emits N newline-separated blank lines;
* the original snapshot editor gets an N-line model;
* `DiffEditorDecorations` adds N `diff-filler` model decorations on the empty
  side;
* the line-number map is N entries.

Upstream keeps the original one-line model and adds one view zone with a pixel
height for the block. The local representation is therefore O(total aligned
display lines) instead of O(original model lines + alignments): the model,
line-number map and decoration set all grow with the number of inserted or
deleted lines. A 100k-line untracked file produces 100k original filler rows and
100k decorations; a 50 MB file (the configured `diffEditor.maxFileSize` limit)
can multiply into hundreds of MB and long open times.

### 4.4 Per-input double render (P1, likely visible while moving the mouse)

The TUI main loop calls `current.refresh()` after every input batch that reaches
the editor, including mouse motion (`src/tui/app.zig:959-967`). For diff tabs,
`Tab.refresh` calls
`original_view.refresh()` and `modified_view.refresh()`
(`editorPane.zig:363-366`). `View.refresh` performs `invalidate()` followed by an
immediate render (`editorView.zig:1477-1480`). Therefore every mouse-motion
batch and every keypress (including diff keys that are currently ignored)
forces two complete view renders. Combined with the gutter scan and decoration
overlays, this can dominate pointer/keyboard responsiveness on large diffs.

Upstream renders once per animation frame and only when the view is invalidated;
diff view zones and decorations are updated through observables rather than a
forced full repaint per input.

### 4.5 Gutter scan (P1, and coordinate bug)

`paintGutter` runs on every paint and scans `state.mappings` from the beginning
for every visible row. With H visible rows and M changes this is O(H × M). A
50-row viewport and 5,000 hunks means ~250,000 mapping checks per frame; 50,000
hunks means ~2.5 million. The scan also uses the wrong coordinate space (§5.1),
so optimizing it without fixing the mapping would preserve the bug.

Expected fix direction: build a per-display-row lookup once (or binary-search
aligned mapping ranges) and paint from the aligned mapping, not the raw diff.

### 4.6 Refresh/reopen cost (P1)

`DiffView.replace` (used by `Refresh Diff` and by re-opening the same SCM diff)
creates a new widget, which re-runs the synchronous diff and all allocation,
even when the text is unchanged. It also destroys the user's scroll/split/
current-change state. Upstream has a diff cache keyed by model versions
(`diffProviderFactoryService.ts:48-53,132-155`) and swaps/updates the model
rather than rebuilding the pane.

### 4.7 Initial forced render (P2)

`selectInitialChange` calls `refresh()` on both views during construction
(`diffEditorWidget.zig:536-590`), so the first frame work happens inside the
open call. This is useful for revealing the first change but can be folded into
the first scheduled frame; it is secondary to the synchronous diff computation.

### 4.8 Measurement plan

Before optimizing, instrument and measure these scenarios (the existing
`src/tui/benchmark.zig` / `zig build bench-open` pattern can host a diff
benchmark without changing the production path):

1. **Open latency / first frame**: 1k, 10k, 100k lines; identical, one hunk,
   many hunks, whole-file insert, whole-file delete; `maxComputationTime` 0,
   100, 5000; `showMoves` on/off. Split the measurement into Git/file
   acquisition, diff compute, display-text construction and editor creation.
2. **Scroll frame**: p50/p95 time for `Tab.paint` with 50 rows and 100/1k/10k
   changes; separate gutter time from view render time.
3. **Per-input cost**: time per mouse-move and per key event with a diff open;
   count `View.render_count` and `PerfCounters` for both panes.
4. **Memory**: peak bytes for the text copies, display texts, line arrays,
   maps, models and decoration counts (especially the empty-side filler case).
5. **Refresh**: open-to-refresh time with identical content.

Expected counters to add temporarily: compute ms, input line counts, aligned
display rows, decoration count, `paintGutter` iterations, per-view render
duration/count, RSS. These will show whether the blocking compute, the two
per-input renders, or the gutter scan dominates on the user's data.

---

## 5. Coordinate, navigation and state correctness

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

These are not merely cosmetic; they produce missing/misplaced UI and wrong
navigation in the current implementation.

### 5.1 Gutter uses real model lines as display rows

`paintGutter` (`diffEditorWidget.zig:669-687`):

```zig
const display_row = self.modified_editor.topViewLine() + row;
...
const start = mapping.line_range_mapping.modified.startLineNumber;
const end = mapping.line_range_mapping.modified.endLineNumberExclusive;
if (display_row < start or display_row >= end) continue;
```

`display_row` is an aligned **view/display** row. `mapping.line_range_mapping`
is the raw diff mapping with **real modified model line numbers**. They diverge
whenever an earlier changed block inserted a filler row on the modified side.

Examples:

* **Pure deletion**: original `a\nx\nb`, modified `a\nb`. The mapping's modified
  range is `[2,2)`, so `display_row < 2 or display_row >= 2` is always true; no
  `-` marker and no current-block highlight for the deletion.
* **Deletion before a later change**: a one-line filler shifts the later
  modified display row by one; its gutter marker is painted one row too high.
* **Original focus/scroll**: the gutter is based on
  `modified_editor.topViewLine()` even when the original pane is focused or
  scrolled independently.

The aligned `AlignedMapping.modified` range already contains the correct display
coordinates and should be the source for gutter painting. The test suite only
checks `gutterFeature` marker helpers, not rendered gutter rows, so these bugs
are uncovered.

### 5.2 Moved-block decorations use real model lines

`DiffEditorDecorations.update` applies moved block ranges from
`moved.lineRangeMapping.original` / `.modified` directly
(`components/diffEditorDecorations.zig:172-188`). The target text is the aligned
display text; after any filler, those real line numbers are not the display
rows. The test only asserts that a decoration with a `movedOriginal*` class
exists, not where it is (`src/vs/editor/test/browser/widget/diffEditorWidget.test.zig`).

### 5.3 Hide-unchanged folding breaks the display-row coordinate system

The snapshot editors are built with a full `line_number_map` of aligned rows
(`diffEditorWidget.zig:355-356`). `Editor.displayLineNumber` indexes that map
directly by the editor's **view line**
(`codeEditorWidgetTerminal.zig:2031-2038`), and the margin uses it for the
painted number (`margin.zig:348-354`). When a user-defined fold is collapsed,
the projected view-line count shrinks; all view lines after the fold shift, but
the map is still indexed by the unfolded display row. Line numbers after a
hidden region are therefore wrong.

The same mismatch affects:

* `paintGutter` (display row vs folded view row);
* `revealChange` (`setTopViewLine`/`setCursorPosition` use display rows, but the
  editor interprets them as folded view lines);
* `DiffEditorWidget.lineCount()` (returns the aligned line count, not the
  current view-line count);
* any status/cursor reporting that goes through the line-number map.

The inline hide-unchanged path has the same issue: it folds the interleaved
display rows and keeps `inline_display.line_numbers` indexed by unfolded rows
(`diffEditorWidget.zig:356,766-809`).

Upstream hidden areas are view-level and navigation uses model positions /
`revealRangeInCenter` (`diffEditorWidget.ts:724-727`), so its line numbers and
navigation remain correct.

### 5.4 Keyboard scroll does not synchronize panes

`dispatchKey` forwards only to the focused pane
(`diffEditorWidget.zig:700-703`). `syncScrollFromPane` is called from
`dispatchMouse` (`:751-756`) and `syncTopLines` from `layout` (`:493`), but no
keyboard path synchronizes the other pane. Once the key path is fixed, PageUp/
PageDown/arrow scrolling must also synchronize, or the two panes will drift and
the gutter (based on modified top) will point at unrelated rows.

Upstream synchronizes scroll through the view-zone manager's scroll observers
(`diffEditorViewZones.ts:378-430`).

### 5.5 Swap invalidates navigation and identity

See §3.12. In particular, after `swapSides`:

* `revealChange` uses the aligned **modified** display start, but
  `modified_editor` now displays the original aligned text;
* gutter mapping remains keyed to the old modified coordinates;
* the widget labels swap but `DiffView.model`/the diff input name and tab title
  do not;
* inline mode cannot swap at all.

### 5.6 Navigation is index-based, not cursor-based

`nextChange`/`previousChange` (`diffEditorWidget.zig:548-566`) operate on
`current_change`, initialized to 0 at open. Upstream uses the modified cursor
line and wraps only at the document end (`diffEditorWidget.ts:729-756`). If the
user clicks/moves the cursor in a diff and then presses next/previous, the local
result is relative to the last command, not the cursor. There is also no
accessibility signal for deleted/inserted/modified lines.

### 5.7 Resize fallback and state

* A resize below `minimum_side_by_side_width` changes the painted composition
  but not `inline_mode`; deleted content disappears (§3.3).
* `sideBySide()` can change while the original view is detached/mounted; the
  paint path handles a detached original by blitting, but the transition should
  be tested (no test covers cross-breakpoint resize).
* `Tab.syncDiffViews` updates the tab's cached modified editor/view after
  `replace`; the original view is not part of the cache and no user state is
  transferred.

### 5.8 Option-value divergences

* Local split ratio clamp: 0.2..0.8 (`diffEditorOptions.zig:53-59`,
  `diffEditorWidget.zig:723-727`); upstream validates 0.1..0.9
  (`diffEditorOptions.ts:205`).
* Local minimum side-by-side width: 50 cells, hard-coded
  (`diffEditorOptions.zig:34-35`); upstream uses a pixel breakpoint (default
  900) plus a 100 px minimum editor width
  (`diffEditorOptions.ts:33-54`; `diffEditorSash.ts:38-55`).
* `experimental.showMoves` is effective in inline mode locally; upstream
  derives `showMoves` as `experimental.showMoves && renderSideBySide`
  (`diffEditorOptions.ts:69`).
* `renderSideBySide` and other options are read only at create time, so a
  setting change does not update an open diff.
* `renderOverviewRuler` does not change the pane geometry, only the model
  marker decorations.

---

## 6. Test coverage gaps

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

There are 29 test declarations across the diff editor files and the workbench
diff-pane file (plus the separate workbench integration test), but they are
concentrated on model/decorations/alignment helpers. The diff widget/pane
tests now live at the upstream test paths, but their bodies are unchanged:

* `diffEditorViewModel.zig`: 3 tests (identical, insert/delete encoding, max-column
  normalization).
* `diffEditorViewZones.zig`: 5 tests (equal rows, insert/delete, top-of-file,
  line-number maps).
* `diffEditorDecorations.zig`: 2 tests (classes exist, detach).
* `src/vs/editor/test/browser/widget/diffEditorWidget.test.zig`: 12 tests
  (sizes, navigation index, read-only, split drag, wheel sync, moved
  decorations exist, hide folds, inline basics).
* `diffEditorEditors.zig`, `gutterFeature.zig`, `overviewRulerFeature.zig`,
  `diffEditorOptions.zig`: 5 helper-only tests.
* `src/vs/workbench/test/browser/parts/editor/textDiffEditor.test.zig`: 2 tests
  (input identity, replace).
* Workbench integration: one large SCM test that renders the diff frame and
  checks the labels/cursor, focus switching and a copy command, but not diff
  rows, gutter markers, theme or plain key dispatch.

The upstream `diffEditorWidget.test.ts` cases (compact disclosures, width-based
layout, `UnchangedRegion` behavior) are still not ported. Missing regression
coverage directly corresponding to the findings:

1. Pure deletion paints a `-` gutter marker at the aligned block start.
2. A change after an earlier filler paints its marker on the correct row.
3. Hide-unchanged collapsed: line numbers after the fold, next/previous and
   cursor row are correct.
4. Narrow width: deleted lines remain visible (inline fallback).
5. `renderIndicators` on/off changes line-number decorations and gutter tint.
6. Moved block decoration position equals the aligned display range.
7. Theme change repaints diff decorations; light/custom palette is used.
8. `diffEditor.*` and `editor.*` settings update an open diff.
9. Arrow/PageUp/PageDown/Ctrl+F in a diff reach the editor (keyboard routing).
10. `Refresh Diff` preserves split ratio/scroll/current change.
11. Swap updates title/identity and navigation targets.
12. Per-input refresh does not force two full renders when nothing changed.
13. A whole-file insertion does not create one decoration per filler row
    (performance regression test/benchmark).

The existing tests also assert only decoration **presence** in several places,
which is why misplaced moved blocks and missing/misplaced gutter markers pass.

---

## 7. Documentation drift

> Historical subsection: the current implementation supersedes the findings below. See the current-status table above and `docs/view-audit.md` §D.

The current docs overstate the port and/or contradict each other:

* `docs/terminal-ui.md:2050-2052` still says "no inline diff/hidden-unchanged/
  moved blocks/peek/multi-diff/accessible viewer", while the code has inline,
  hide-unchanged and moved-block *models* and the design notes describe them.
* `docs/view-audit.md:71` marks the diff editor **T** and says gutter/
  overview-ruler features are ported with "20 tests". The actual test count is
  29, and the view-level gutter/overview/accessible/contributions gaps in this
  audit are not represented.
* `docs/git-diff-plan.md:3-5` still lists inline/hide-unchanged/moved-block
  diff as follow-ups; its test plan at `:531-534` calls the upstream-path test
  file "adapted upstream assertions", although it only contains the earlier
  terminal tests.
* `docs/design.md` (Diff editor) describes aligned snapshots, moved block
  decorations,
  hide-unchanged folding and the 50-cell fallback, but does not call out the
  missing indicators, gutter controls, theme/settings behavior, keyboard
  routing, combined overview ruler, accessible viewer, moved-block connectors,
  or the coordinate bugs. It also says the original pane is "not
  keyboard-focusable"; the code has a mouse path that sets `focused`, while the
  missing piece is the editor key dispatch itself.

Recommendation: treat this audit as the current gap ledger, and update
`docs/design.md`, `docs/terminal-ui.md`, `docs/view-audit.md` and
`docs/git-diff-plan.md` as fixes land. Do not close the view-audit row as **T**
until the documented terminal substitutions are separated from the unfinished
port items listed in §3.13.

---

## 8. Prioritized remediation plan

The ordering below separates user-visible correctness from feature parity.

### P0 — responsiveness

1. **Move diff work off the TUI thread.** Reuse the existing
   `EditorWorkerService` request/reply path (as quick diff does) for the diff
   computation, return a versioned result to the widget, show a progress/message
   state after the upstream 1 s threshold, support cancellation and a result
   cache keyed by content/options. Also resolve the two snapshot texts through
   the existing async read path instead of synchronous `git show`/file reads.
   This removes the unbounded `maxComputationTime = 0` freeze and the two
   blocking Git processes.
2. **Remove the per-input double render for diff tabs.** `Tab.refresh` should
   invalidate, not force-render both panes; the frame should render once from
   the accumulated invalidation, like normal View scheduling.
3. **Replace O(rows × mappings) gutter painting** with a display-row lookup
   built from `aligned.mappings` (and fix the coordinate space at the same
   time). Add a benchmark with 1k/10k hunks.

### P0 — visible correctness

4. **Fix display-row/real-line mixing** in the gutter and moved-block
   decorations; use `AlignedMapping` display ranges consistently.
5. **Fix hide-unchanged coordinate handling** before adding controls: either
   keep hidden regions view-level (preferred, matching upstream) or convert
   line-number maps/navigation for the folded projection. Add line-number and
   navigation tests after collapsing.
6. **Make the narrow-width fallback use inline mode** (or otherwise preserve
   deletions). Honor `useInlineViewWhenSpaceIsLimited` /
   `renderSideBySideInlineBreakpoint` instead of the 50-cell modified-only
   fallback.
7. **Restore editor key routing** for diff panes: route through the editor
   command dispatcher (and then synchronize scroll after navigation), or
   instantiate the normal controllers for the modified pane. This is required
   before find/hover/context menu work.

### P1 — common UI parity

8. Add line indicators, margin classes and empty-range decorations; wire
   `renderIndicators`.
9. Apply the theme and live editor/diff options to diff panes; remove the
   hard-coded colors and skipped settings paths.
10. Make the gutter cursor-driven, theme-aware and interactive for the
    read-only actions that make sense (navigate/focus); add the sash affordance
    and min-width/reset behavior.
11. Add the hide-unchanged disclosure controls (count/toggle/reveal) once the
    coordinate model is correct.
12. Add the combined overview ruler (or explicitly finalize the per-side
    substitution) and stop reserving its width when disabled.
13. Add moved-block connectors and active/hover compare state; fix the
    side-by-side-only gating.
14. Wire the missing commands/title actions: toggle inline, toggle ignore
    whitespace, focus side, open active side, collapse/show unchanged,
    accessible viewer, swap. Make swap update title/identity and navigation.

### P2 — larger feature parity

15. Inline deleted-code view zones with margin actions/copy and overview
    markers; optional true-inline deleted text.
16. Accessible diff viewer and `onlyShowAccessibleDiffViewer`.
17. Find/hover/context menu/sticky scroll on diff panes (the full sub-editor
    contribution set).
18. View-state save/restore and session behavior; diff code lens; word-wrap
    option.
19. Port the upstream `diffEditorWidget.test.ts` scenarios and add paint-level
    regression tests/benchmarks.

A reasonable first milestone is items 1-7: it fixes the perceived slowness,
restores deletions at narrow widths, makes keyboard/mouse navigation usable and
prevents the current coordinate bugs from becoming entrenched in new UI work.

---

## Appendix A — local evidence index

| Concern | Local evidence |
|---|---|
| Text acquisition | `src/extensions/git/src/commands.zig:461-477`; `src/extensions/git/src/git.zig:539-552` |
| Synchronous create/compute | `diffEditorWidget.zig:276-284`; `textDiffEditor.zig:193-207,276-293` |
| Text duplication/filler rows | `diffEditorWidget.zig:264-345,993-1019`; `diffEditorViewZones.zig:75-188`; `diffEditorDecorations.zig:233-254` |
| One-cell gutter and scan | `diffEditorWidget.zig:659-688` |
| Wrong gutter coordinates | `diffEditorWidget.zig:669-687` vs `AlignedRows.mappings` at `diffEditorViewZones.zig:134-138` |
| Keyboard dead end | `editorPane.zig:503-506`; `textDiffEditor.zig:312-314`; `diffEditorWidget.zig:700-703`; `editorView.zig:895-901`; normal path `codeEditorWidgetTerminalInput.zig:159-189` |
| No controllers on diff tabs | `editorPane.zig:324-325` |
| Indicators disabled | `diffEditorWidget.zig:357-358`; `diffEditorDecorations.zig:124-134,291-299` |
| Hide-unchanged folding | `diffEditorWidget.zig:361-370,766-809,912-947` |
| Line-number map indexing | `diffEditorWidget.zig:355-356`; `codeEditorWidgetTerminal.zig:2031-2038`; `margin.zig:348-354` |
| Swap/refresh state | `diffEditorWidget.zig:592-608`; `textDiffEditor.zig:274-293` |
| Theme/settings skip | `src/vs/workbench/browser/parts/editor/textEditor.zig:140-160; src/tui/workbenchWindow.zig:3538-3545`; `src/tui/editorView.zig:293-302` |
| Options subset | `diffEditorOptions.zig:24-60`; `diffEditorWidget.zig:276-284,384-388`; `src/vs/workbench/browser/parts/editor/textDiffEditor.zig:27-80` |
| Commands | `src/vs/workbench/browser/parts/editor/diffEditorCommands.zig:9-14`; `src/tui/workbench.zig:1503-1526` |
| Read-only snapshot | `diffEditorWidget.zig:351-354` |
| Per-input diff refresh | `app.zig:959-967`; `editorPane.zig:363-366`; `editorView.zig:1477-1480` |

## Appendix B — upstream evidence index

| Concern | Upstream evidence |
|---|---|
| Composition/features | `diffEditorWidget.ts:114-118,309-417,426-473` |
| Full sub-editors/options | `diffEditorEditors.ts:64-139`; `diffEditorOptions.ts:33-100` |
| Worker/cache/progress | `diffProviderFactoryService.ts:44-170`; `diffEditorWidget.ts:458-469` |
| View zones / alignment | `diffEditorViewZones.ts:46-340` |
| Inline deleted code/margin | `diffEditorViewZones.ts:190-286`; `inlineDiffDeletedCodeMargin.ts:24-160` |
| Decorations/indicators | `diffEditorDecorations.ts:39-100`; `registrations.contribution.ts:29-56` |
| Gutter/toolbar/current hunk | `gutterFeature.ts:35-260` |
| Overview ruler | `overviewRulerFeature.ts:20-170` |
| Hide unchanged widgets | `hideUnchangedRegionsFeature.ts:95-101,279-345` |
| Moved blocks | `movedBlocksLinesFeature.ts:31-220` |
| Sash | `diffEditorSash.ts:18-96` |
| Accessible viewer | `accessibleDiffViewer.ts:63-120`; `diffEditorWidget.ts:401-417` |
| Commands/title actions | `diffEditorCommands.ts:17-140`; `diffEditor.contribution.ts:21-75` |
| Workbench view state/live options | `textDiffEditor.ts:126-159,193-210,318-324,423-447` |
| Defaults | `vscode/src/vs/editor/common/config/diffEditor.ts:6-41` |
| Upstream widget tests | `vscode/src/vs/editor/test/browser/widget/diffEditorWidget.test.ts` |
