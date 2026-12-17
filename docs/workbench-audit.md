# Workbench port audit

See the [contribution ownership audit](workbench-contribution-ownership.md)
for the per-feature comparison with the pinned VS Code registrations,
including startup phases, service and editor lifetimes, and disposal.

The reference is `vscode/src/vs/workbench/browser/workbench.ts` at
`e31c2e52`. The portable Zig Workbench occupies the corresponding path.
The [shell inventory](workbench-shell-inventory.md) tracks the remaining
desktop adapters, importers, tests and ownership gaps.

## Contract, workspace and retained-view review on 2026-12-18

Layout and the parts now receive `IConfigurationService` and
`WorkspaceContextService` separately when they bind settings. Resource
overrides, keyless reloads, single-folder workspace targets and Zen Mode
overrides flow through `getValueWithOverrides`; editor configuration,
breadcrumbs, diff options and the search query builder consume the
configuration interface. `layout.test.zig` checks workspace-root and
language overrides through the mock interface, and
`configurationService.test.zig` checks language overrides on open editors.

`TerminalWorkbench.replaceWorkspace` stages the new workspace, saves the old
view state before the swap, updates configuration before emitting the folder
event, and keeps the previous workspace alive through event delivery.
Search, Quick Access, Multi Diff file lists and the terminal root now react
through `onDidChangeWorkspaceFolders` subscribers instead of direct shell
calls. Even a same-folder replacement publishes an empty change set so
list-focused and search state reset consistently. A cancelled or failed
configuration replacement rolls back the workspace and its configuration and
leaves the terminal root, settings and mounted Search view untouched.
Multi-root additions, removals and empty-window transitions are covered in
the configuration, Quick Access and Multi Diff owner suites.

The extension adapter now uses the registered core editor commands for
`deleteLeft`, `deleteRight`, `type` and `default:type`, accepts both typed
and JSON location arguments, and runs the generic command branch once before
synchronizing the active document and selection. Focus returns to the active
pane after a cancelled close dialog or split removal, and closing a dirty
editor releases its working copy while the window remains open.

Retained editor layout keeps geometry updates on configuration and group
events while `EditorPart.beforePaint` prepares the mounted area before
presentation; idle frames emit no frame delta and inactive splits retain
their bounds and tab hit targets. Multi Diff scrollbar drags now capture the
window pointer, continue while the pointer is outside the pane, and release
cleanly on pointer up, capture loss or widget destruction. Clipped and
recycled rows remain owner-suite and mounted regressions, and inline deleted
ranges keep their diff-editor view-zone tests.

Launch operands are applied once after restoration (and skipped during
reload or pager launches) by `DesktopMain.openLaunchEditors`, including when
a session is restored for backup recovery. The PTY transport's idle named-pipe
deadline reschedules itself for 16 ms and cancels on detach, matching the
headless scheduling contract on every platform. Reader/writer cancellation,
wait-file exit status, shutdown vetoes and backup recovery retain their
existing lifecycle tests.

## Startup and input ownership on 2026-12-17

The [native host review](workbench-shell-inventory.md#native-host-requests)
traces focus, open, reload and shutdown. The terminal uses the desktop
`WorkbenchHostService` and calls the lifecycle service in process.
`NativeWindow` observes completion. Workspace switching still needs
the desktop to replace the workspace and update mounted views.

The extension adapter formerly selected a split direction, interpreted
tab numbers and ran movement and folding code outside the registry.
Following `MainThreadCommands.$executeCommand`, the generic branch
passes the original argument array into the registered command.
`editorCommands.ts` distinguishes the zero-based index parameter from
fixed one-based command suffixes. `FoldingAction.getLineNumbers`
distinguishes a missing selection list from an empty list. The Zig
handlers accept nonnegative integral line indices. Fold actions use
the model's batch operations on all selected starts. The terminal
retains its existing top-line preservation during folding. Upstream
also reveals the selection after running the action.

`ModalEditorPartImpl.enforceModalPartOptions` runs on editor count and
configuration changes. The terminal has one modal group, so the model
subscription receives the event that EditorService forwards upstream.
The modal releases both subscriptions before group removal or shutdown.

In the pinned `editorPart.ts`, grid operations size the groups before
the part announces an addition or move. The terminal previously relied
on a native listener and a layout callback in TransferHost. EditorPart
now assigns cell rectangles and lays out each group inside the grid
operation. The split test checks both widths immediately. Group actions,
editor opening, extension tab moves and keyboard navigation use those
bounds. File input deserialization requires no window dimensions.

ExtensionsViewPaneContainer in the pinned `extensionsViewlet.ts` receives
its workbench dependencies at construction. The terminal controller now
holds stable service references while the window finishes startup. The
factory reads them on first open. The editor service supplies the active
pane for applying the theme. Desktop callbacks for service lookup, editor
selection and status reporting have been removed.

The terminal-only hint uses an entry accessor from StatusbarService,
following `statusbarPart.ts`. The extension host, Git commands and merge
result borrow that service. Upstream's authentication and Git workflows
use richer dialogs and notification paths. The existing one-line terminal
feedback remains an adaptation.

TerminalGroupService in the pin opens the registered view and checks
the visible siblings before hiding it. The terminal adapter registers
one merged view in its own panel container and uses IViewsService for
show and hide. TerminalRenderer publishes a block caret relative to
the focused panel split or editor instance. The same inset geometry
used by PanelPart sizes the PTY. The desktop still supplies callbacks
for closing editor tabs, updating part focus and arranging the layout.
The asynchronous focus retry and movable terminal view remain open.

Search uses the descriptor and merged view from `search.contribution.ts`.
The terminal retains its activity alias and separate SearchWindow body.
A Search Editor query can create the workspace service without that
body. The window no longer blurs Search when switching to breadcrumbs,
editor, status bar or panel. Those transitions follow SidebarPart.
A single merged pane follows the effective expansion in
`ViewPaneContainer.updateViewHeaders` even when its stored state was
collapsed. Removal clears its focus before listeners detach.

In the pin, `MultiEditorTabsControl.computeTabLabels` retains labels
across redraws. The old terminal strip read input names and shortened
duplicate descriptions on every paint. The group title now owns the
strings. Membership, order, capability and label events release the
group labels. EditorPart supplies the validated format on options changes.
A window presentation request replaces the zero-delay scheduler in
`updateEditorLabel`. The next visible strip render computes missing
labels. Individual tab children still rebuild inside the retained strip.
`TerminalEditorInput._setupInstanceListeners` forwards title changes
to the editor label event. The terminal instance emits this event when
either computed string changes. Icon and primary status events from the
browser instance remain separate gaps.

### Tab selection and modal commands

The pin's `MultiEditorTabsControl` keeps `lastSingleSelectSelectedEditor`
on each strip. Minecode used one anchor on EditorDropTarget. Starting at
the middle tab, Shift-clicking the last, visiting a second split and
Shift-clicking the first selected all three. The expected range contains
only the first two. The mounted control now removes the contiguous
selection on the far side of the anchor as in `selectEditorsBetween`.
Each group title stores the anchor because the terminal shares its
listener object. The model's close event releases the input reference.
Tab presses and arrow keys use GroupActions without a drop-target or
window activation callback.

The built-in extension host also calls GroupActions for relative tab
switching. `OpenNextEditorInGroup` and `OpenPreviousEditorInGroup`
wrap within one group. The modal extensions' force-close is a product
command that skips dirty confirmation. It cancels sash and tab drags
and keeps the ordinary group removal and focus path.

### Pane construction and focus

At the pin, `AbstractTextCodeEditor.createEditorControl` in
`textCodeEditor.ts` and `TextDiffEditor.createEditorControl` in
`textDiffEditor.ts` instantiate the controls in their pane scopes.
`CodeEditorWidget` registers itself during construction and removes
itself on disposal. The terminal allocates the document and view before
attaching the services. The former desktop callback ignored a failed
editor registration. `CodeEditorServices.attach` now returns errors to
the opener and binds labels, dispatch and language configuration for
new and restored text editors and both diff sides. Split views share the
document and inherit the source's bindings.

`DiffEditorWidget._createDiffEditorContributions` reads registered
descriptors. The Zig workbench supplies the descriptors and breadcrumb
factory at composition. Both single comparisons and recycled Multi Diff
templates resolve actions and gutters from the same services. The
terminal still supplies the parent context for gutter menus and attaches
native input when an embedded widget is first bound. A separate scoped
DOM context per diff is still missing.

`Layout.focusPart` restores the active editor group. The terminal's
Activity Bar owns DOM focus independently of the last focused pane.
The Minecode F4 overlay used to consult the pane after blurring the
document. It now retains the layout part before opening and restores it
through the layout service. The Activity Bar focuses its first button.
Minecode has no upstream F4 overlay or corresponding stylesheet.

### Editor transfers and close requests

In the pin, `DropOverlay.handleDrop` moves or copies through the source
and target groups and focuses the target. The desktop used to forward
each of these calls, collapse the source and destroy a new group on
failure. EditorDropTarget now calls the groups and EditorPart directly.
Terminal moves share the controller that handles the tab menu. The UI
window supplies the pointer, document and frame request. Native tab and
breadcrumb controls clear hover when drag capture begins.

`EditorService.closeEditor` looks up the specified group and forwards
the editor and options. EditorOpening now performs that lookup for
both the service API and deleted-file handling. Missing groups or
tabs return without changing selection. The captured tab still closes
through the group's confirmation and disposal paths. The Zig test uses
an unrelated live input for the second close because a closed file
input may already have been freed.

In `textFileEditorModel.ts` the model registers its working copy during
construction. Minecode shares documents between panes and resolver
entries. Each holds a reference to the document's registration. The
editor service acquires and releases the pane references. Multi Diff
applies changes in reference counts after publishing new resources.
The resolver separately retains its own reference. On discard, the
tab control dismisses menus and clears hover, EditorOpening releases
the working copies and the group destroys the pane. History observes
the pane's disposal event while selection and content listeners are
still valid. Startup and configuration still involve desktop bindings.

The original copy failure path could release a shared document before
the new pane had acquired a reference. The registration now owns its
rollback inside `finishCopiedEditor`. The mounted group test injects
allocation failure after creating the view, before adding it to the
group. It checks the destination's model and tabs and the reference
count for the source document.

The pin's `EditorGroupView.doMoveOrCopyEditorAcrossGroups` fires
`onWillMoveEditor` on the source before opening the destination. A
desktop callback previously cleared drag state in its place, even on
replacement. The port emits the source group, input and target group
only for a cross-group move. EditorDropTarget subscribes for existing
and added groups and unsubscribes on removal and disposal. The
`editorGroupsService.test.zig` case checks both directions, copy and
same-group reorder, including membership at event time.

Group confirmations retain the part's close context through save or
veto. It checks group membership before accessing a captured pane.
EditorPart uses a narrow drop target interface to end capture before
closing or replacing a tab. EditorGroupView has no import of EditorPart.
The terminal controller resolves the source TerminalEditorInput when
copying, creates an independent instance and opens the destination.
The pinned `TerminalEditorInput.copy` supports a one-shot launch
configuration. The port uses the default profile and resolves the working
directory with the split terminal setting and source instance. The mounted copy test checks instance identity and
lifetime when closing the destination.

### Editor input label events

The pinned `common/editor/editorGroupModel.ts` forwards an input label
change as `EDITOR_LABEL`. Invalidating just the renamed tab misses sibling
descriptions when a duplicate appears or disappears. The group invalidation
above covers inactive inputs too. The following checks concern the label
producers. Paths are relative to `src/vs/workbench/` in the pin.

| Owner | Event contract and remaining differences |
|---|---|
| `common/editor/sideBySideEditorInput.ts` | Both children forward labels and capabilities. Dirty changes come from the primary. Disposing either closes the pair. The port rebuilds its owned display name before notifying observers and persists only explicit names. |
| `common/editor/diffEditorInput.ts` | The pin computes labels on construction. The port now separates short, medium and long descriptions and titles, shortens medium paths and respects explicit names. An explicit name suppresses automatic descriptions. The terminal swap action also renews labels and subscriptions in place. Forced binary reopening remains absent. |
| `contrib/searchEditor/browser/searchEditorInput.ts` and `searchEditor.ts` | Previously the label followed results. Configuration now changes after building a query and before starting it. The tab uses a trimmed query under 12 UTF-16 units or the first nine followed by three dots. A split surrogate becomes U+FFFD at the UTF-8 boundary. Backing search files, external configuration updates, workspace persistence and notebook search remain gaps. |
| `contrib/files/browser/editors/fileEditorInput.ts` and `common/editor/textResourceEditorInput.ts` | Local file labels derive from the document. A move replaces the input through EditorService. The pin restricts overrides on the default file scheme. Preferred URI and custom label updates are incomplete. Text resource renames suppress equal visible names and descriptions remain fixed at construction. |
| `contrib/webviewPanel/browser/webviewEditorInput.ts` | Setting a webview title emits a label event. Icon changes are missing. |
| `contrib/multiDiffEditor/browser/multiDiffEditorInput.ts` | The pin observes source labels and resources together. The port forwards resolved source names but suppresses resource refresh events when the formatted name is unchanged. |
| Extensions, image preview, preferences and untitled inputs | The mounted inputs use construction-time labels. Dynamic untitled names remain a gap. |

### Search result model binding

In the pin, `SearchResult.onModelAdded` subscribes to the model service
and `FileMatch.createMatches` looks up the live model. The terminal tree
uses those paths even when no editor has focus. A relative result keeps
its original path. Search resolves it lexically against the working
directory captured at window creation. Resolving the directory on
attachment suspended the Search open between mounting and focus. With
immediate typing after Alt+F the editor received the query. The installed
file-icon scenario exercises that ordering. Neither mounting nor result
delivery needs an extra filesystem lookup for relative identity.
A relative symlink and its resolved target can still differ. The open-buffer snapshot
and highlight adapters still walk groups.

`Layout.isVisible` reads the stored panel state before the terminal
composite opens. The terminal layout now reserves the restored panel's
height at that point. Waiting for an active composite could leave a
running shell accepting input with no rows on the second launch.

The theme controller now owns the glyph presenter and observes
`workbench.iconMode` on the stable configuration binding, including a
full workspace settings replacement. Product icon changes use the theme
service event. SCMContribution requests presentation after applying
configuration to its views. The desktop's duplicate settings listener
has been removed.

The pin’s `EditorPane` inherits `Themable` through `Composite` and
`Component`. Its `ViewModelImpl` emits a view theme change. The old
window applied colors to all tabs, freed the old palette and then
invalidated every ordinary editor again. Each pane now subscribes for
its own lifetime. The terminal view already schedules the flush when
it changes colors. A move within the window retains the subscription.
Changing a palette previously rebuilt the editor document. In the
pin, `View.onThemeChanged` updates the view context and editor class,
and `ViewLines.onThemeChanged` checks line options. The cell adapter
restyles the existing root and invalidates the resolved runs on a
palette event even when the color scheme stays the same. Layout changes
also keep the document. Moving a standalone editor to a new window
releases nodes from the old document, including embedded zone editors.
The palette event is synchronous so callbacks replace borrowed colors
before the controller frees the previous allocation. The controller updates the shared
editor sheets before publication. ContextMenuService applies the menu
defaults and the current icon presenter to visible popups. The window
binds and releases these subscriptions.

`EditorPart.registerListeners` observes file icons separately from
colors. Breadcrumbs and Quick Access rebuild their file presentation
through the same service event. The Graph binds at mount and releases
its listener on disposal. Upstream scopes the Graph reaction to visibility.
Here the mounted Graph can still receive icon changes while hidden.
The terminal materializes codicon labels as strings, so Problems,
notifications, Testing and language status observe the glyph presenter.

In `editorGroupFinder.ts`, SIDE_GROUP resolves relative to the active
group. The asynchronous open previously selected a neighbour and then
resolved the read again using the still-focused source. The request
now carries its preferred group to the common resolver. The service
tests check both the pending read and the final editors. The terminal
does not implement all locked-group and editor capability rules.

The old panel check conflated the Problems view and its filtered tree.
`MarkersTree.toggleVisibility` updates the tree key when markers or
filters change. `MarkersTable.toggleVisibility` only changes its own
container. The terminal's filter commands keep their palette entries
and use the public view visibility key.

The single-view panel factory adapts `ViewPaneContainer.createView`.
The instantiation service supplies dependencies on first reveal.
`CompositePart.dispose` clears registrations before releasing views.
A teardown test with an active themed preview exposed an invalid theme
read when shutdown followed the ordinary tab removal path. Shutdown
now disposes all owned panel bodies without a placeholder update.

As in `viewsService.ts`, the context key changes before the public
visibility event. The panel uses a single body for a merged view.
Shared containers forward expansion, focus and removal. The two focus
events use one typed Zig payload with the view ID and focus state.
Only a matching blur resets the key. The terminal still uses layout
aliases for Changes and Graph. Public events use the registered IDs.
`outputServices.ts` observes view visibility. The port uses the same
event on hide to notify extension clients of the hidden channel.

The root context service is available during `BlockRestore`. As in
`workbench.ts`, the workbench handler binds layout and working-copy keys
after editor factories start. The startup test resolves the service from
the factory and checks `mainEditorAreaVisible` on both sides of that step.

The five built-in panel registrations follow their contribution files.
`viewContainerModel.ts` orders visible removals, active changes and visible
additions. The Zig model rechecks visibility after synchronous listeners.
The two reentrant visibility cases in `viewContainerModel.test.ts` cover
showing and hiding during activation. `paneCompositeBar.ts` observes active
descriptors. The bar releases subscriptions before the models are freed.
The views service follows `viewsService.ts` by checking descriptor activity
before opening a single-view composite. The terminal still allows an
explicit composite open for an empty preview, uses the alias `terminal`,
and lacks debugger availability gating and cross-location view movement.

The pinned `PaneCompositePartService.openPaneComposite` forwards the
request to the registered part. The terminal now follows
`AbstractPaneCompositePart.doOpenPaneComposite` by revealing a hidden part
before mounting a body. During that reveal a nested synchronous restore
acknowledges the request and leaves the actual open to the outer call.
The browser returns a shared promise. ViewDescriptorService persists a
move after emitting the change. The terminal Move View menu and activity
drop handlers reveal the destination. A descriptor event alone leaves
focus unchanged.

The workbench follows `workbench.common.main.ts` and
`languageFeaturesService.ts` for delayed marker decoration and language
registry lifetime. `DocumentSymbolsOutline` receives the registry when
created and observes provider additions as in the pin. Activating an
extension no longer broadcasts an Outline creator change. Problems
acquires the same registry on mount. The compiled extension owner releases
providers after the editor controls and before root singleton disposal.
Models outside the resolver can still use explicit registration.
The terminal maps Markdown preview external URLs to the opener service
and leaves command links disabled.

The shared entry point follows `snippets.service.contribution.ts` for
delayed registration. The registry accepts users before creation, and
`SnippetsService` attaches its handler through the Restored barrier as in
`snippetsService.ts`. The native catalog supplements these live manifests
for packages outside the host. The local path of
`extensionResourceLoaderService.ts` delegates to the file service. The
terminal keeps completion items in a per-language arena and uses the
window's provider registry in place of the global slot in `suggest.ts`.

The window keybinding service follows `keybindingService.ts` for
subscription lifetime, lazy resolution and update notifications. The
terminal retains separate window and editor default tables. A widget
dispatch saves its target until the command returns. Both real and soft
dispatch resolve the original node through the port of `findContextAttr`.
`editorGroupWatermark.ts` subscribes while showing tips. The Zig watermark
now replaces its own shortcut rows on updates and disposes the listener
before releasing the group.

Following `searchView.ts`, Search scopes its keys to the mounted container
and lays out newly visible fields on replace toggle or height change.
`searchActionsNav.ts` and `searchWidget.ts` supply the command IDs and
registrations. The terminal keeps the alternate shortcuts described in
[usage](usage.md#settings-themes-and-keybindings). Full scoped parent
change propagation, the Search Editor query-details binding and the
browser's complete result command conditions remain open.

The clipboard and drop contributions follow `editor.all.ts` and
`clipboard.ts` for registration. `EditorFeatures` resolves services from the
window's instantiation service and subscribes to code and diff editor
creation. As in `copyPasteController.ts`, the control needs a model and
text focus. The port uses the editor's projected focus for either side
of a diff. The clipboard service retains line and multicursor metadata
within the window. `postEditWidget.ts` supplies the tracked range and
action list lifetime. The terminal has a one-cell button and a synthetic
drop source. Widget visibility context keys, their conditional bindings
and full Paste As selection semantics remain open.

Following `desktop.main.ts` and `workbench.ts`, user settings and native
listeners are available before Ready. Workbench instantiates the context
handler after the contribution and editor factory registries start.
The context factory returns the scoped service. Each menu observes its
own scope, including changes inherited by overlays. History resolves file,
workspace, storage and context services before the editor restoration
barrier opens. History listens to navigation scope and exclude changes
across profile replacements. Quick Open and Search use the query builder
for file exclusions and ignore settings. Their worker options still use a
single expression across workspace folders. Native editor opening and
focus callbacks remain in the desktop adapter.

Layout reads Zen Mode settings from the current workspace configuration
and applies tab and line-number overrides to the editor owners. Changes
to the activity bar, sidebar and panel reach those parts through their
own subscriptions before the grid consumes their size constraints.
The terminal adapts the active container and focus subset of
`platform/layout/browser/layoutService.ts` to one window.
PanelPart follows
`AbstractPaneCompositePart.createTitleArea` for the global toolbar and
attaches a view menu on first open. `EditorGroupView.createEditorActions`
requires an active pane. The Zig group keeps its menu while switching
controls, updates the diff context and disposes the menu when empty. Native listeners
are individually disposable, including when startup fails.

`ContextMenuHandler` in the pin registers blur and pointer listeners with
the menu. The cell popup uses window capture and a host focus subscription
for the same lifetime. Escape goes to a captured drag source unless a
dialog owns input. A plain pointer capture does not consume Escape.

`TerminalEditor._registerListeners` and `TerminalTabbedView` bind their
own instance elements. The Zig equivalent keeps VT encoding on the live
instance across moves and detaches the old editor listener on disposal.
For Markdown, the preview delegate handles the equivalents of webview
`openLink` and `didClick` messages. The terminal instance uses soft dispatch to reserve workbench
shortcuts. The document targets the focused control. The UI window
honors pointer capture before modal backdrop targeting and box hit testing. Mounted tabs and breadcrumbs own activation
and hover. A modal consumes backdrop and header gestures through its DOM
listeners. It releases pointer capture on release, blur or disposal.
The port re-exports command IDs from `editorCommands.zig` to keep the modal
independent of the concrete group actions that import EditorPart.

As in `AbstractPaneCompositePart.create`, the composite subtree owns
focus. The terminal uses a press listener to transfer part focus before
a child selects its field. TerminalTabbedView chooses the focus target
for its own tabs and panes. Sash and ViewPaneContainer own hover and
pointer feedback through window capture. The terminal retains immediate
sash highlighting. The delayed and linked hover behavior of
`Sash.onMouseEnter` remains open.

The terminal loop uses one presentation path. The editor's view-event
handlers determine when to render. Ordinary text editors handle pointer
events on the view root, as in `mouseHandler.ts`. The widget hit test uses
the retained container of the original target, corresponding to the
fingerprint path in `mouseTarget.ts`. Re-rendering on press can detach a
selectable hover row before the document performs its default action.
The group handles activation. Diff and Multi Diff listen on their
mounted nodes. Header buttons receive the window event directly.
As in `MouseHandler._createMouseTarget`, the editor uses the original
target with the last rendered geometry. The [pointer review](workbench-shell-inventory.md#group-pointer-and-tab-dispatch)
records the hover and selection regressions.
Settings handles unclaimed presses on its body. The search toolbar
preserves the explicit focus change in `SettingsEditor2.clearSearchResults`.
Other rows allow the browser's default blur and focus behavior. The main-thread editor listener
publishes a new selection before a following extension command. Desktop
input no longer drains the extension transport after a pointer sample.

The Quick Input controller follows `quickInputController.ts` in keeping its
listeners across shows. Document capture lets a window dialog or context
menu intercept input first. Input box mouse events continue to their DOM
target. As in `QuickInputController.focus`, showing the picker focuses
the query when enabled. The retained root stands in for list focus
otherwise. Escape before the first paint restores editor focus. As in
`QuickInputController.hide`, focus returns to a surviving invoker first.
When the invoker disappears, `Layout.focus` targets the maximized panel
or the active editor group.

The pinned `scm.setActiveProvider` command creates `RepositoryPicker`
through the instantiation service. The terminal previously used a command
bound to SCMContribution and borrowed provider strings until acceptance.
The picker now copies its displayed values, reads unhidden repositories
from ISCMViewService and checks the registration before pinning. Auto is
available even when no providers exist. The per-provider picker icons
remain open.

The native loop dispatches decoded input and drains its handlers before
releasing its suspend and error bindings. `ui.Window.requestPresentation`
coalesces requests from the input batch. `TerminalHostLoop.render` consumes
the request before painting so a hook can schedule another frame.

The local launcher follows `WindowsMainService.doResolveFilePath` by
parsing line and column before stat. It sends three file lists through
the in-process window request. `Layout.resolveEditorsToOpen` chooses a
complete merge, then a diff, then ordinary files. Minecode accepts a
comparison only with its exact operands and no folders. Reload reuses the
original storage identity and drops these lists. Streaming stdin goes to
the pager independently of this choice.

The four merge actions follow `mergeEditor/browser/commands/commands.ts`.
The terminal keeps the ordinary result editor and binds a merge session to
that pane. `MergeEditor.setInput` opens the result as text and resolves
`MergeEditorInput` against the same document before attaching listeners.
An input read failure leaves the tab available for retry. Closing it
disposes the model. Other tabs retain their normal bindings. The pinned
multi-pane view model, gutters and scroll synchronization remain open.

The equivalents of `EditorPart.notifyGroupIndexChange` and
`EditorGroupView.notifyIndexChanged` run on structural changes. A mounted
empty group receives focus even before the watermark has painted. The
terminal view uses the `ViewController.emitKeyDown` and `ViewUserInputEvents`
path from `textAreaEditContext.ts`. A borrowed key carries cancellation
back to the default handler. Redelivering a key value clears dispatch state.
The terminal has no browser text area or key-up event.

The built-in extension host shares a window registry with child hosts.
Disabling an extension detaches its handlers, including during delivery.
Raw extension keys and focus hints are Minecode-specific. The desktop
still chooses when to offer the active text pane to modal extensions.
Hover uses the resolver's chord result, but a separate pre-dispatch hook
still runs before modal keys. Pointer delivery now has one native boundary
for window gestures, document capture, the modal layer and hit testing.

## Service lifetimes on 2026-12-16

As in `abstractCodeEditorService.ts`, add and remove listeners see the updated
control list. EditorFeatures and PasteDropHost subscribe before attaching to
existing controls. The in-process JSON and Markdown clients use the model
stream and synchronization eligibility from `mainThreadDocumentsAndEditors.ts`.
They listen to each shared document's disposal and release subscriptions
before resolver shutdown. The desktop still supplies native client options.

After Workbench startup and NativeWindow construction, desktop composition
attaches JSON activation through the service accessor. It resolves the
window queue, file service, workspace and trust management. As in
`jsonClient.ts`, trust grants reconfigure validation. Selected terminal
roots have fixed trust. The worker completion requests presentation through
the queue's return value. The resolver, worker I/O and configuration
binding still cross the native boundary explicitly. The desktop entry
also composes Markdown activation, with `extension.shared.ts` owning
commands and provider lifetime. The preview still requests the client
through a window callback.

The JSON client now activates on a rich language request from a resolved
model, including a change of language without opening a tab. Each document
has its own language service. LanguageActivation observes creation and
removal and replays the initial request at model publication. This adapts
the shared upstream WorkbenchLanguageService for a compiled extension.
The extension host retains its separate document and activation ordering.

The disk provider now delivers Git restores through the same file service
as native writes. As in HistoryService.onDidFilesChange, history uses the
event's delete membership and case rules, including deleted parents.
EditorOpening still reloads clean inputs and preserves dirty content.
Internal move and delete operations keep their working copy subscriptions.

Search Editor focus follows `EditorGroupView.focus` and
`SearchEditor.focus`. The group used to pass focus to the text view
even for a pane whose query form had requested it. Opening from the
command picker left the form empty on immediate typing.
`Tab.focusEditor` now asks the header to restore the selected input
or results control. The mounted test sends each query character to
the window. The installed `search-editor.e2e` script exercises the
picker, a second query and opening the matching source.

Test Explorer opens leaves through `vscode.revealTest`. The pinned
`testing.contribution.ts` emits `L2:3`, which `opener.ts` reads as line
two, column one. The terminal preserves that result and tree focus.
The former sidebar fallback explicitly requested focus during deregistration.
That could re-enter the disposed breadcrumbs collection during shutdown.
Like `PaneCompositePart.registerListeners`, replacement now leaves focus alone.

Desktop composition registers Git Base and Git in manifest dependency
order. The built-in host activates them once. Git owns discovery, the
model, commands, provider and SCM selection listener. The native registration order and disabled state are
described in [design](design.md). Plain stdin and Git patch reconstruction
remain independent of extension activation.

SCMContribution observes SCMService additions and removals before first
open. It also attaches to providers present when the services bind. As in
`ViewsService.openView`, an active descriptor can open its composite
before there is a live body. `PaneCompositePart` reuses that body on later
opens and calls the factory again if a workspace change released it.
A new Changes pane can subscribe to a visible repository before the
debounced addition. If that repository closes before delivery, the
addition and removal cancel out in the public delta. The original
`SCMViewPane.attachRepositories` then left a button observer attached.
The pane also listens for service removal and releases any surviving
item before the provider is freed. The async discovery test opens the
view and unregisters the provider in that interval.

Native Git resolves ISCMService and IQuickDiffService through the container.
Its Repository owns the registrations, including input cleanup before
source control disposal, as in the compiled equivalent of MainThreadSCM. Each visible repository owns group subscriptions.
The inline slot reads the scoped menu as in `menus.ts` and forwards the
group to the registered action. The native Git provider uses the same
accept-command and observable button contracts as MainThreadSCM.
Changes and Graph use the layout service to restore editor focus. Graph
anchors its hover to the current sidebar bounds. Changes invokes the provider's resource command. Graph opens comparisons
through the editor service. The group renderer exposes one inline slot
and resource rows expose three. Selection forwarding covers one resource.

PaneCompositePart focuses mounted content on open. A left press gives
the target view focus before invoking its handler. Tree and list focus
events update the active view. The window resolver receives unconsumed
keys, including the editor-focus fallback for Escape. The integrated
terminal uses its mounted listener for shell keys and bracketed paste.

## Presentation ownership on 2026-12-17

The activity bar, sidebar, editor, panel and status bar each own their window
presentation callback. Layout provides the bounds and applies the main
background on theme changes. EditorPart mounts the active panes, then
EditorGroupView presents each visible title and pane. The modal group paints
last within the editor area. The sidebar and panel delegate to the registered
composite body, following `CompositePart.showComposite` and `layout`.
The terminal adapts the browser's content dimension to cell bounds and
reserves space for the terminal toolbar on the panel title row.

`AbstractPaneCompositePart.layoutEmptyMessage` in the pin tests whether
a composite is active. Minecode can have an active descriptor before
its body exists. The sidebar and panel used to ask the body to render
and treat its result as a visibility check. They now place the retained
message on layout and color changes. Body registration, removal,
activation and terminal attachment update it directly. The text for
an unavailable view differs from the browser's drag target prompt.

After arranging parts and sash endpoints, Layout publishes the main
container dimension, the active dimension and the container event,
in that order. ContextView renders on show and follows the container
event only while visible. The breadcrumb tree schedules a single update
for pending input or theme changes. Accessible View keeps its caption
mounted while the editor flushes. The single terminal container is
both main and active.

`NotificationsCenter.layout` and `NotificationsToasts.layout` follow the
main container. They share one terminal list. Model changes invalidate
its hit targets, while layout preserves keyboard action identity across
wrapped links. `NotificationTemplateRenderer.renderMessage` opens explicit
links with commands enabled. The Zig list delegates to the same opener
service as the editor. Focus returns through the active group. The
previous window callbacks stripped URI prefixes and bypassed the opener.

The same layout and reveal path supplies bounds to retained controls.
The Problems filter follows `FilterViewPane.layoutBody` and
`MarkersView.reInitialize` for positioning. `viewFilter.zig` mounts
the InputBox and listens for focus and blur. Its delayed input handler
adds the value to history and fires the filter event after 300 ms.
`MarkersView` applies options on that event, on filter changes and on
relevant `files.exclude` changes. The active-file projection listens to
the editor service. File actions and Problems use the primary original
URI from `EditorResourceAccessor`. Paint does not rebuild the table.
`MarkersFilters` owns the five toggle keys. `MarkersViewModel` publishes
mode changes before updating the mode key, so the old projection can save
selection before the new one mounts. The panel binds the initial tree
default before the first reveal. The terminal keeps the Escape hint
beside the More Filters dropdown when space permits. The scoped
`menu.view.filter` resolves a single navigation submenu. Its action
items follow the two groups in `markers.contribution.ts`. The terminal
uses one tab stop and activates the button on key-down or mouse-down.

The editor query uses the `SearchWidget.onDidHeightChange` and
`SearchEditor.reLayout` sequence for details. Its input and option changes
update mounted controls. The sidebar follows `SearchView.layoutBody`,
`onDidHeightChange` and `onReplaceToggled`. PaneCompositePart supplies
bounds and colors on placement. Toolbar styles and text follow the
control events directly. The sidebar result row templates still have
their own render signatures.

The composite bar subscribes to container activities through each
`ViewContainerActivityAction`. Removal disposes the action's listener.
The sidebar title gets its cell placement from `Part.layout` and listens to
color theme changes. In `abstractTree.ts`, `onDidChangeValue` publishes the
pattern before `applyPattern` refilters, moves focus and calls `render`.
The terminal forwards that sequence to the list title. It also renders the
focused match ordinal and a visible `/` query for type navigation. A repaint
alone used to pull match counts and mode from the tree. The regression
tests check the text before that repaint. The title still shares list focus.

`ActivityUpdater` starts at Restored and updates the Problems badge when
diagnostics change. The fixed Problems container displays separate error
and warning counts. The upstream browser uses a total and resolves the
container through the view descriptor service. General view relocation
and arbitrary user-defined badge formats remain open.

The terminal window no longer synchronizes the surface before every paint
and hit test. Resize and pointer changes go directly to the UI window.
Editor hit testing can still mount a changed pane before the next frame.
Per-part presentation may still visit unchanged groups and reconstruct tab
children. Those retained-view and event gaps remain open.

## Baseline at 47925902

| Measurement | Count |
| --- | ---: |
| Shell lines | 23,356 |
| Lines before the first test / remainder, including helpers | 15,703 / 7,653 |
| Workbench declaration, including closing brace | 12,402 |
| Workbench methods / file-scope functions including test helpers | 607 / 377 |
| Inline tests | 151 |
| Distinct files directly importing the shell | 18 |
| Files in src/vs directly importing src/tui | 12 |
| Zig layout / pinned layout.ts / pinned workbench.ts lines | 228 / 3,269 / 442 |

`zig build check-workbench` resolves relative Zig imports and rejects inline
tests and direct contribution imports from the portable Workbench. The former
native-window line-count ratchet has been retired; line counts are audit
measurements, not build limits. Each existing exception in `scripts/workbench-imports.txt` names both
ends of the edge. Delete an exception in the commit that removes its import.
The original test names and platform skip conditions are recorded by the baseline
commit. Preserve discovery through `src/tests.zig` when moving cases.

## Current architecture and milestone evidence

| Milestone | Local result |
| --- | --- |
| M0 containment | Baseline recorded; CI runs the import boundary. The initial size ratchet has since been retired. |
| M1 construction and tests | Single native constructor; editor restoration is staged at the editor service/part. All 151 baseline tests are retained (150 terminal integrations, one owner test). |
| M2 feature seams | Menus, themes/icons, extension adapters, sidebar descriptors, outline, Markdown, quick input and terminal contributions own their behavior. Native window callbacks furnish services and host I/O/focus. |
| M3 layout | `Layout` is 1,316 lines with registered parts, visibility, position/alignment, snap/Alt sash behavior, persistence, zen/centered mode, maximization and events. Browser-only geometry omissions are documented. |
| M4 older features and actions | The legacy command table/wrappers are replaced by Action2, MenuRegistry and owner services, with a command-palette fixture preserving the prior metadata. The shared registration lives in `workbench.common.main.zig`. |
| M5 composition | DesktopMain supplies typed services, Workbench starts the registries and builds the layout, then the returned instantiation service creates NativeWindow. The former IWorkbenchHost interface has been deleted. |
| M6 event flow and boundary | No state-scanning poll/tick methods in Workbench or TerminalWorkbench; the host dispatches readiness/completion events and deadlines. Direct contribution imports and inline tests in the portable Workbench are rejected. Both line-count caps are now retired. |

The desktop composition entry in `electron-browser/desktop.main.zig` and the generic test fixture are the allowed importers of
`browser/workbench.zig`. The portable-to-native import allowlist has no entries.
The detailed notes below distinguish the deliberately adapted browser boundaries
from portable feature behavior that still needs an upstream-faithful port.

Service instantiation now has the upstream descriptor and singleton
registration contracts in `platform/instantiation/common/descriptors.zig` and
`extensions.zig`: `SyncDescriptor`, `InstantiationType`, explicit dependency
declarations, `registerSingleton`, `getSingletonServiceDescriptors` and typed
`createInstance`. The singleton registry is owned by the composition root for
each window instead of a module-level array, so two windows get independent
service instances while a window's action and contribution share one. Eager
dependencies are constructed before the consumer. `IOutlineService`,
`OutlineModelService`,
`CodeLensCache`, `LanguageFeatureDebounceService`,
`TextResourceConfigurationService` and `GitService` register as delayed
singletons. Declared delayed dependencies and `getDelayed` queue one idle
task per service in the descriptor owner's scope. `DelayedService.listen`
records early event subscriptions in order. The returned subscription
can detach before or after construction. A concrete lookup cancels
pending work and constructs immediately. Disposal cancels idle tasks
and disconnects listeners before owned services are destroyed.

The nine navigation commands and Reopen Closed Editor now resolve the
history interface at invocation as in `editorActions.ts`. Global recents
are separate. `BaseOpenRecentAction` reads and removes entries through
`IWorkspacesService`. `ClearRecentFilesAction` captures both services
before the confirmation dialog and releases its callback state on close
or teardown. The two clear calls run in pinned order. Terminal storage
still uses a single list of local paths.

The desktop task service also has a delayed descriptor. The terminal
controller keeps its palette entries available before first use. Each
handler resolves the window instance. The extension adapter resolves it
when attaching task hooks. `TaskStatusBar` asks `ITaskService.getActiveTasks`
for the launch-ordered list on Changed and catches up with tasks already
running at Restored. A task enters the active map only after terminal
creation, equivalent to the terminal check in `terminalTaskSystem.ts`.
Selected workspace roots remain trusted. A mutable trust implementation
can notify `RunAutomaticTasks` when the workspace becomes trusted.

Owned descriptors and their clones copy the dependency array. The service
names and type names are static. A registration stack frame may disappear
before a deferred service is constructed.

The Zig reference replaces JavaScript property interception. A factory
that uses `accessor.get` still requests a concrete value. CodeLens injects
a reference and first reads the cache after the enabled and model size
checks in `_onModelChange`. The diff widget test uses the real cache
registration and checks the transition with both sides mounted.

The first Problems mount resolves the registered services through
`InstantiationService.invokeFunction`. Opening the panel directly follows
the same path. The mounted view opens markers through `IEditorService`,
watches the list focus and selection, and owns range highlights. The list
service reports focus changes without reapplying part focus on blur.
`markersViewState.State` owns view mode, filter state and memento persistence.

`MarkerViewModel` owns the model listener, provider request and action set.
`QuickFixAction.run` fires the row event. A terminal pick owns its labels
and detaches when the diagnostic is retired. Desktop shutdown still
explicitly releases provider resources before the extension host exits.
The full browser context menu and shared asynchronous apply path remain
open. The terminal still rebuilds row state across resources on refresh.

`ViewDescriptorService` saves registered sidebar models with storage IDs in
registry order. `ViewDescriptorsState` retains the workspace file format.
StickyScrollController owns its projected position, candidate count and
cancellable provider request. A changed document or provider detaches the
request. StickyScrollContext resolves the sticky and breadcrumb toggles
through the menu service. CommandRegistry.commandHost executes provider
commands.

The desktop launch path now lives in `src/vs/code/electron-main/app.zig` and
its `main.zig` entry wrapper; the executable installs logging through
`src/vs/platform/log/common/processLog.zig` and delegates through that entry
with an explicit terminal window launcher. `desktop.main.zig` owns the shared
`createWorkbench` construction/startup sequence, and
`workbench.desktop.main.zig` owns desktop-only action and keybinding
registrations. The window task queue, events, pointer capture and presentation
scheduler are UI-library contracts (`ui.window_queue`, `ui.Window`), and
`vs/base/common/windowDispatch.zig` only re-exports them for scheduler
adapters.

Final local validation: `zig build` and `zig build test install check-workbench
--summary all` pass (366/366 build steps, 3,415 tests passed, 20 skipped). All
151 baseline test names are present and registered. Changed Zig files pass
`zig fmt --check` and the complete diff against 47925902 passes
`git diff --check`. Remote CI has not been run for these local commits.

## Implemented since the baseline

Configuration reloads now compare the old and new scope contents and language
overrides before emitting changes, including removed settings. Profile and workspace changes retain the configuration service, its
registry and its listeners. The native watcher belongs to that service.
As in the pin's `onUserDataProfileChanged` and
`updateWorkspaceAndInitializeConfiguration`, complete reloads compare
the models and publish affected keys with the workspace target. Folder
observers see the updated values. Profile selection uses ordered settings
paths. Application, policy and remote layers are still missing.

DesktopMain now creates the workspace and loads settings before
constructing the portable workbench, matching the ordering in
`desktop.main.ts`. Consumers read initial values directly and subscribe
to the same service across profile and folder changes. The temporary
configuration proxy and its initial synthetic change have been removed. The SCM controller reads the count
badge configuration observable directly. Changes and Graph resolve
IConfigurationService on mount. The compact folder observable survives
unrelated configuration changes and is released with the view.
JSON preferences now use IPreferencesService, TextFileService and the
IEditorService resource-opening method. The Preferences contribution owns
the Action2 registrations. Command quick access uses the mounted FindController
to reveal a command ID in the textual keybindings editor. Panel and activity-bar
switch actions now use the shared SwitchCompositeViewAction and
IPaneCompositePartService. Layout owns hiding the active panel composite and
reopening the last/default panel, and persistence uses the last active ID even
while hidden. Native window callbacks mount views and route focus only.
The five existing view-container registrations now live at their contribution
paths; PaneCompositePartService populates the registered parts in the same
order. Problems commands resolve IViewsService and MarkersView owns
the focused-marker range highlighting rule.

The portable Workbench now owns its shutdown emitters, subscribes to the
host focus and dialog visibility events, and creates notifications before
attaching the workbench container. Git and notifications subscribe to the
same host focus event; storage flush saves profile/workspace state (including
`HistoryService`'s `history.entries`) on focus loss and shutdown. Search toolbar state updates on query and tree/result events,
not on frame painting. During extraction, the portable Workbench grew by 12
lines to restore missing upstream composition behavior and the native window
shrank by 14 lines.
Close All/Close Other Editors now use the AbstractCloseAllAction owner:
collect editors in reverse grid appearance, exclude sticky editors for command
operations, confirm all dirty editors together, retain cancel semantics and
record one closed-editor history batch. The terminal quit uses the same
confirmation flow while including sticky editors.
IEditorGroup now exposes sequential editor lookup and openEditor. The
navigation/close/reopen actions use their editor owners: Previous/Next Editor
cross group boundaries in grid order, and terminal-specific tab navigation
remains within the current group. Revert-and-Close uses the input revert
contract and the upstream failure fallback. EditorPart now owns the close,
empty-group collapse and mounted-editor lifecycle. IEditorService exposes the
actual onDidCloseEditor event; HistoryService records reopen information from
it (including the sequential model index), instead of a native window callback. Configuration now has a stable
IConfigurationService binding across native source replacements. The ported
ConfigAwareContextValuesContainer invalidates cached config.* keys on
configuration events, so Zen tab actions use upstream-style context expressions
and the layout action owner instead of native availability callbacks.
Editor status and hover action registrations are owned by the editor status
and hover contributions. Hover resolves the mounted ContentHoverController.
Diff commands use IDiffEditorCommandsService; Git-specific snapshot refresh
is resolved by the Git contribution.

TextEditorConfiguration and the workbench language service now subscribe directly to the configuration binding, applying resource/language overrides, file associations and temporary Zen line-number options at the owning controls. The per-document language service is a terminal adaptation; a shared global registry is still unported.

Layout now ports panel position (top/bottom/left/right), alignment (center/left/right/justify), axis-specific sash resizing and cached non-maximized width/height. Position and alignment are restored from workspace/profile state, and their events drive the actual context keys and actions. A horizontal non-center panel cannot maximize, matching upstream.

Layout now ports panel maximization through the editor-area visibility transition, remembers the last maximized state, honors workbench.panel.opensMaximized, restores the non-maximized size, and updates panelMaximized from visibility events. The new upstream panel action is included in the palette in addition to the original inventory.

The legacy CommandInfo table is gone from TerminalWorkbench. The startup registry now registers owner Action2 descriptors in the preserved palette order. The sidebar menu owner builds view visibility/move/overflow actions, uses the contributed pane secondary actions, and displays them through IContextMenuService; native code supplies anchors and theme.

Media preview reopening follows the upstream getEditors/replaceEditors resource-override path, preserving group, index, pinned/sticky state and the REPLACE close event. GitHub publish and task-process creation now reside in their extension/terminal owners; the GitHub CLI workflow remains a terminal adaptation.

Breadcrumb commands now resolve the active group widget and open its picker on Focus and Select. Explorer/SCM and Simple Browser actions are registered in their owners; group maximization and restore are EditorPart operations with the actual maximized-group event driving native layout.

IListService now registers Explorer, Search results, Outline, SCM changes/history, Multi Diff file list, Markers, Testing Explorer, Extensions, Quick Input and terminal tabs with real focus/disposal events. The `listFocus` context key follows the registered `ListFocus` handles rather than a sidebar heuristic, and list actions target the last focused widget, including while another view input has focus; the native pane focus boundary supplies the DOM-focus adaptation. Selection-change notifications and the `listHasSelectionOrFocus` context key are wired for every registered list owner with the current single-selection model. The list/tree settings schema is registered. Multiple-selection arrays/context keys, scoped per-widget context services, list find/type-navigation configuration and some richer upstream list operations and focus restoration remain unported.

Quick access opens active or side editor groups through IEditorService; the browser EditorOpening owns side-group resolution and model-sharing copies. The editorCommands port handles selected-tab move counts, positions, center and moving selections across groups.

Workbench.startup now initiates restore immediately after layout, deferring saved-layout application through a barrier until native profile/storage inputs and the host clock are ready. Layout.resetLayout belongs to its constructor. Directional navigation commands now use editor group and visible-neighbor part services, retaining original palette labels.

Layout now closes the active sidebar composite on hide, restores the last active/default/visible composite on show, and preserves upstream panel/editor focus preference. Sidebar visibility and focus commands resolve IWorkbenchLayoutService and IPaneCompositePartService.

EditorTabsControl now resolves EditorTitleContext through MenuRegistry/MenuService with a captured group and editor context, and owns overflow selection and disposal invalidation. The close, keep-open, pin/unpin and preferred-direction split actions use the group model; Pin means sticky, not merely non-preview. Terminal editor menu contributions have their own terminal owner. Group close actions confirm all target inputs before closing any; a veto keeps the full editor set, and sticky inputs are excluded for Close Others/Right/Saved/All. The resolver prompt, share and split/move submenus remain portable gaps.

The EditorTitle menu now supplies Markdown preview, Search Again and terminal
actions alongside the diff controls. The group overlays the pane, language,
custom editor, webview and resource scheme keys. The menu follows group and
language changes. Alternate actions receive the pointer modifiers on press.
The terminal pane supplies the profile dropdown for the registered primary
action. Profiles are read when the menu opens. The overflow menu still lacks
the per-group Reopen Editor With submenu from EditorGroupView.createEditorActions.

Layout restore now owns sidebar/panel container resolution and fallback, including the persisted sidebar ID. Native layout storage receives only allocator, I/O, workspace folders and Layout; reading JSON never opens a hidden pane.

Statusbar focus/navigation uses the upstream command IDs and `statusBarFocused` context key through IStatusbarService and the shared keybinding resolver. The terminal-only activation command and existing user-keybinding aliases remain available; the dedicated native dispatcher and fallback key scan were removed. StatusbarPart owns its context menu using configuration and layout service interfaces.

The remaining native menu-action context and dispatcher are removed. ActivityBarPart owns overflow selection through IPaneCompositePartService; TerminalActionServices owns terminal switch/profile/tab menus and their arguments. The Git extension supplies the grouped action-button secondary commands from postCommitCommands and SCMViewPane resolves the captured repository. The remaining terminal action host adapters are composed explicitly at the native boundary rather than through a generic host type.

The legacy CommandInfo table is deleted. Action2 registrations and extension commands now share CommandsRegistry for execution and insertion order, MenuRegistry for palette descriptors and context expressions, and a registration map only for disposal metadata. Markdown preview commands use owner Action2 registrations. Extension enablement is a parsed ContextKeyExpr rather than a separate callback filter. The conditional extension palette menu rows that were previously suppressed remain a documented port gap. The snapshot now also records the existing precondition of the hidden Hide Notification Toasts action, which the old metadata table lost; its palette visibility and all other rows are unchanged.

PanelPart now renders the upstream PanelTitle navigation actions through a live MenuService menu. Maximize/Restore visibility and tooltip follow the panel context events; the title toolbar reserves cells separately from the terminal contribution actions, and its hit regions are excluded from the layout sash.

The former terminalServices adapter has been removed. The extension host
uses typed controllers. WindowExtensionHost starts the managed host or
the catalog fallback, then cancels pending work when the window exits.
The desktop releases cached code actions before disposing the running host.
Git resolves workspace, editor, file, trust, host,
context and notification services through the registration accessor. The
window still provides launch-specific options, model access and callbacks.

OutlinePane follows active and mounted editor events, control changes and
outline creator registrations while its body is visible. The pane releases
its listeners on hide or disposal. DocumentSymbolsOutline handles live
markers and configuration changes for Outline and breadcrumbs. ViewContainerModel descriptor/collapse events and SidebarPart composite visibility drive ViewPaneContainer body visibility; the native render and input paths no longer synchronize the outline by reading editor state.

ViewPaneContainer emits title-area updates from its descriptor and pane events. SidebarPart collects the merged view toolbar and registered container overflow; Search owns its title updates on composite open. SCM registers its own overflow rather than the native window filtering feature-specific command IDs.

ViewsService resolves registered view IDs through the descriptor,
layout and pane-composite services. Shared panes use ViewPaneContainer.getView
and merged bodies use their view factory. The fixed Extensions header
provides the terminal container lookup. Graph and Changes retain stored
layout aliases while exposing their public IDs. A contributed container
can be hidden, mounted and removed without duplicating its model.
The auxiliary bar and alternate-window layout modes remain unported.

ExplorerViewPaneContainer creates its tree on reveal. Layout reserves
the sidebar independently. The Explorer model follows local path
components using the disk provider's casing policy. FilesFilter listens
for visible editor and configuration changes. An excluded file in a
background tab no longer keeps its parents in the filtered tree.
ExplorerView handles active-editor reveal through the editor service
and body visibility. The view reads the current theme on creation and
receives subsequent theme changes.

Shared Action2 and menu registration now lives in `workbench.common.main.zig`, the explicit Zig equivalent of upstream side-effect imports. The native window supplies only bound contribution instances and extension descriptors, preserving palette order. Existing tab rendering/hit tests (including the baseline close-button setting case) now run at `src/vs/workbench/test/browser/parts/editor/multiEditorTabsControl.test.zig` without exposing private implementation constants.

EditorFactoryRegistry now retains deferred serializer factories and starts after the Workbench contributions registry, before WorkbenchContextKeysHandler and rendering. Session restore prepares group identities/grid first, then materializes editor inputs after the registry has started. Native profile/session serializers are explicit borrowed factories. The integration test restores an image using a deferred serializer and checks that its factory sees LifecyclePhase.Ready. The five lines added to restore the upstream registry phase were matched by five lines removed from the native window.

Git's CommandContribution handles resource actions and discard confirmation
directly through the model and editor, configuration, dialog, layout and
status services. The disk provider supplies the listener for changes made
outside it. The Git command host callback table is gone. As in
`repository.ts` and `historyProvider.ts`, queued writes publish an
operation result before command completion. The history provider refreshes
its refs from that event. Status and ref reads can still block completion.

The Explorer, Outline and SCM contributions register view factories with ViewsRegistry. Each movable descriptor supplies an adapter for its possible destinations. ViewDescriptorService feeds them into the mounted models, delivers availability/deregistration events and restores default models for workspace state. ViewDescriptorService owns the SCM model. The SCM contribution supplies its factory and updates Graph availability. Open Editors, separate EmptyView, SCM Repositories and extension-generated containers remain portable gaps.

Layout receives the client dimensions at native creation and resize.
EditorPart listens for configuration replacements and settings changes.
Zen Mode applies disposable tab overrides. Mounted editor groups observe
the options event, while modal groups have a separate title policy.
Panel placement and instance changes resize terminals before paint.
Graph uses workspace storage for its view mode. Source Control mounts
both lists together on first open. Restored layouts and explicit opens
use the same factory. The descriptor model keeps saved view state even
while the composite is absent.

The original extraction measured 297 lines in the portable Workbench and
4,322 lines in the native window. Current counts and direct imports are in
the [shell inventory](workbench-shell-inventory.md). All 151 baseline
tests remain registered. Of those, 150 exercise the terminal host and one
exercises the tabs control at its owner path. The command-palette fixture
records the original 256 command IDs plus the newly ported notification commands with labels, categories and visibility for empty and
populated editor groups. The live palette reads CommandPalette menu contributions.
The line copy, move, sort, duplicate and indentation actions, comment, multicursor, bracket matching, smart selection, formatting, insert-final-newline, in-place replace and folding registrations now live in their editor contribution owners. They resolve the focused or active code editor through ICodeEditorService. The extraction preserves the pre-existing palette labels/categories and alias visibility; full upstream action metadata is still incomplete. A diff exposes its modified control as
the active editor and its focused side for commands.
Show All Commands resolves the quick input service through its Action2 handler.

* The upstream NotificationsModel and NotificationViewItem now own deduplication, normalized message content, progress, visibility and filter events, and status-message replacement. The portable tests run at their original owner path; Layout now honors zenMode.silentNotifications with the upstream exit-info ownership rule, and the notification parts react to position configuration changes. NotificationService owns source and global filters (using the storage service), prompt choices and status handles. The workbench registers its service interface; undo/redo warnings use it once the editor is mounted. NotificationsToasts now ports deferred creation, deduplication before the next frame, spam limiting, visibility, window-focus behavior and purge deadlines. The center, status, toast list and their commands are composed during workbench startup. Toast creation waits until Restored. The mounted list receives DOM input and paints through the window presentation hook. The extension message bridge now uses INotificationService for non-modal messages, with VS Code severity, source, action identities and deferred replies. DialogsModel and DialogService now own the portable confirmation/prompt queue, callback results and visibility events. BrowserDialogHandler adapts the queued item to the terminal widget; the contribution captures input and registers a modal overlay. Modal extension messages use the same service with the upstream cancel affordance, severity and choice ordering. The terminal widget accepts arbitrary choice counts and brings the focused button into view on narrow terminals. Dialog input, checkboxes and Markdown details are not ported.
* The Node extension-host adapter consumes the shared typed window services, editor service, view service, notification, terminal and configuration contracts. Only a Zig composition factory adapts the remaining cross-part host callbacks; the runtime no longer depends on Workbench or imports its shell. The shared preferred split direction and editor count now come from editor groups/editor services.
* Built-in extensions now consume explicit editor/command/status/quick-input services and typed callbacks for the remaining window actions; the built-in adapter no longer imports Workbench and delivers active text editor changes from mounted-pane events. Extension-host active-document mirrors follow editor/group events, and tab/selection/scroll changes are delivered on the window queue. The tab disposal event detaches listeners while the editor is alive. History listens to editor changes instead of mutating state on activeTab queries.
* Mounted controls handle tab, title and sash input. The desktop delivers decoded keys to the document. `ui.WindowQueue` delivers pointer reports. TerminalHost passes image capabilities and cell sizes to the image runtime. Subscribers update their own images without a host traversal of editor groups. EditorPart resolves the maximized group in its own viewAt geometry. TerminalTabbedView owns tab-list interaction, drag/reorder, pane focus, sash resizing, hover and hit decisions. TerminalActions builds the switch/profile/tab menus and picker; picker labels have their own lifetime rather than using breadcrumbs scratch storage. Cross-part transfer and PTY routing still cross the terminal host adapter.
* The portable IEditorService mounted-pane contract now exposes the active input/control and actual editor events. IQuickInputService exposes pick results and visibility events. Image zoom and zoom selection are registered as Action2 in mediaPreviewActions and resolve those services, not Workbench. Existing palette metadata remains unchanged; reopening an image as text still crosses the shell’s resource-opening path.
* The Changes and Graph view-mode, sort, refresh, reveal and reference-picker commands are Action2 contributions in their SCM view owners. ViewAction resolves them through IViewsService; existing terminal palette metadata and commands that operate on a registered hidden view are retained during extraction, pending full upstream metadata/visibility parity. The Graph owns its reference picker, copies provider IDs and labels and cancels it on disposal.
* Decoded editor key/command and contribution dispatch now lives in the terminal CodeEditorWidget input adapter. The TUI view exposes a narrow IEditorKeyTarget; the built-in extension adapter and editor pane no longer import the terminal host’s input dispatcher. Raw decoding and quit handling remain at the host boundary.
* DiffEditorWidget and the snapshot diff pane accept the editor view adapter as an explicit Zig type parameter; neither imports the terminal renderer. Their existing tests live at the owner test paths. Find, Suggest and Sticky Scroll tests also receive the real terminal View from the test root, retaining every assertion without importing src/tui. EditorPane now receives an explicit EditorViewFactory from the terminal composition root. IEditorView exposes the mounted control and view-model host with a borrowed lifetime; actual cell painting stays in src/tui/editorView.zig. Model-decoration writes no longer depend on a concrete view. The extension host and Vim/Helix integration suites are instantiated with the real native factory by src/tests.zig.
* SearchEditorInput now owns upstream getMatchRanges/setMatchRanges and the previous decoration IDs. Generated results apply one TextModel delta and the terminal paints the existing searchEditorFindMatch class. The search editor no longer imports the terminal view; the rerun regression checks the actual alpha and beta match ranges.
* Sticky scroll now owns its editor/view-model and controller adapter; the terminal view supplies only resolved colors, cell painting, focus and frame callbacks. Six terminal renderer integration cases (including ANSI syntax painting and scrollbar projection) moved unchanged from the editor/widget and theme-service source files into src/tui/editorView.test.zig. The reverse import allowlist shrinks by four.
* Focus is now delivered at active editor/group changes, quick input show/hide, explicit part focus, modal dialog transitions, search input focus changes, and terminal active-instance/tab-list focus events. EditorPart updates the editor views; TerminalInstance emits its PTY focus sequence. The host no longer calls a focus synchronization method before rendering. A regression opens and switches editors, quick input and the status bar without painting a frame.
* Git Model resolves working/index/commit snapshot resources and Repository chooses the original/modified refs for each SCM resource. EditorService now owns diff pane reuse and opening, including group activation, model registration and error cleanup. Regression coverage reopens the partially staged file from SCM and verifies the existing index-to-working diff is reused.
* Git CommandContribution owns stage/unstage (including renamed paths and unborn HEAD), resource/diff opening and the discard dialog result. It resolves the current repository after confirmation and reports changes to the disk provider. Graph uses ViewChanges and the history multi-diff resolver for commits. For files it opens a single provider revision or a pair through IEditorService. DiffEditorInput starts both model references before starting comparison and cancels pending references on replacement. The single-file discard/cancel, stage and unstage regression uses a temporary repository. Bulk clean, trash and checkout-conflict dialogs remain unported.
* The SCM contribution owns the SCM service, Changes and Graph views, and quick-diff storage, service and editor controller. The providers register through the SCM and Quick Diff services. The desktop still supplies view construction options. Native Git supplies checkout and sync commands, and SCMActiveRepositoryController consumes provider statusBarCommands. SCMService retains live provider references instead of stale copied metadata. MainThreadSCM receives input visibility, placeholder and branch actions from the extension. SCMContribution applies provider and configuration events to the views. The Git command contribution owns the existing smart-commit subset, commit validation, deduplicating selected paths and post-commit remote action ordering. Branch-protection prompts remain open. The SCMActiveRepositoryController now owns the count badge and listens directly to provider resource and configuration events. With one active repository, focused badge mode retains the count when the sidebar is hidden, matching the upstream active-repository selection rather than sidebar focus.
* Git discovery, CLI initialization, repository and Git-service delegate ownership now live in the native extension Model (extensions/git/src/model.zig); the single-root discovery behavior is preserved. Parent-repository consent, ignored/unsafe repository tracking and multiple open repositories remain unported.
* Markdown and image preview view controllers and their asynchronous rendering/image ownership now live in their contribution directories. The terminal host supplies the ui image runtime and cell geometry. These features no longer require editorPane to import src/tui.
* TextDiffEditor reads its diff configuration through IConfigurationService rather than the shell.
* Layout owns terminal grid geometry, part constraints, sidebar/panel sizing and the application of centered/maximized editor layout. The geometry adapter receives only the registered part instances and terminal dimensions. Sash nodes own pointer feedback and capture. EditorPart owns mounting and laying out visible editor panes on its surface.
* HistoryService owns active-editor subscriptions, pane selection/edit event recording, navigation restore suppression, back/forward and recently-closed editor batches. It opens resources through an explicit editor-service host adapter. The regression changes the active editor and edits it before drawing a frame, then verifies the inactive editor is detached.
* BreadcrumbsControlFactory now owns a persistent control for each editor group. The collection listens to group lifetimes, mounted active editor changes and breadcrumb configuration. Live models observe workspace folder changes and replace path elements without disposing their outline or group control. The collection owns file and outline picker selection, tree lifetime, scratch allocation, theme updates, workspace roots and the active group’s breadcrumb context keys. The bar and picker take DOM focus. The window keybinding service resolves the registered bar commands and picker chord continuations. ContextView binds the picker’s pointer and focus listeners until hide. Moving to another control dismisses the picker without taking its focus. Painting only reads the existing controls. The regression verifies same-control identity and new model resource before rendering, as well as inactive-group persistence.
* EditorDropTarget owns the drag session, preview overlay, transfer validation, drag image and hover deadlines. The mounted tab control owns range selection. Drops use the existing group transfer bindings and the terminal controller's panel actions.
* Dialogs capture window events and the keybinding service observes bubbling keydowns. Editor and panel tab drags use the UI queue's pointer capture. The editor container handles sequential focus after keydown. Composite panes still use local pointer coordinates.
* All 19 terminal command IDs now register through TerminalActions Action2 and explicit terminal service/view dependencies. Their existing palette order, label, category and native availability semantics are retained. TerminalContextKeys binds terminal counts, editor location, panel visibility and split state directly to instance/group and editor/view events. The palette snapshot now includes Action2 context expressions, including 22 previously unrecorded conditions. All 272 IDs, order, labels, categories and visibility were compared unchanged. The terminal split and move regressions check availability changes before rendering.
* TerminalEditorService opens terminal inputs in the chosen editor group. TerminalService owns side-by-side placement, error-safe instance transfers between panel and editor, and selected-tab split/join/kill operations. TerminalActions resolves native menu IDs and rename-picker lifetimes; the shell supplies cell layout, focus and panel visibility.
* EditorGroupView owns dirty-close detection, duplicate-group checks, reveal and save/revert veto decisions through EditorInput and the file dialog service. The window-close action uses the same file confirmation, reveals the first dirty editor per group, and saves/reverts before disposing the groups. The async custom-close callback, autosave confirmation buckets and progress service remain unported.
* EditorGroupView owns persistent editor copying and opening the destination before closing the source for cross-group moves. The terminal controller creates independent terminal sessions. The tab control and editor service detach registrations, and the desktop supplies native focus.
* EditorPart owns the group grid layout, maximized geometry and group chrome settings. Each EditorGroupView updates breadcrumb visibility with its active pane.
* Creating and moving groups now use Action2 through IEditorGroupsService, with the upstream directional fallback and focus-preserving behavior when creating an empty group from a sidebar. Focus Status Bar resolves IWorkbenchLayoutService.focusPart.
* Centered layout, group cycling and resetting group sizes use Action2 and their layout/editor-group services.
* Directional editor-group commands ask EditorPart for the most recently active group
  sharing the requested grid edge. Wrapping preserves the row or column span.
  The nine group focus actions resolve IEditorGroupsService and focus the returned
  group. EditorPart emits its focus event after updating the active group.
* Search progress wakes the window and dispatches a batch to the sidebar or Search Editor that requested it. Debouncing uses an explicit deadline. New file matches prefer the live text model to raw search results; undisposed zero-match files remain bound so edits can restore matches. Edits to a bound model schedule its FileMatch update after 250 ms. Go to File updates the active picker when its worker finishes ranking, and uses deadlines for its progress bar. Git Repository subscribes directly to working-tree and metadata file events, scheduling status refresh itself. Each Quick Diff model schedules its own computation and receives worker replies through the window. Workspace watcher batches, settings reloads and completed Explorer listings wake the window. Folding schedules each editor’s update; tokenization workers deliver results to the window, and fallback tokenizers schedule model-specific idle work. Bracket queries build the AST as upstream does. Markdown preview timers and asynchronous renders also have window callbacks. The shell has no `poll*` or `tick*` methods; drag hover/overlay animation also runs only on registered window deadlines. Hover, word highlight, sticky scroll, in-place replace, outline-model and quick-suggest timers are registered with the window queue rather than scanned in the application loop. Deferred suggestion providers deliver completion callbacks on the window thread and cancel them when their session closes. Word highlighting listens to real model content, model cursor position and editor focus events; view-only projection/attachment events do not masquerade as cursor moves. Find uses the model content and explicit cursor events and a 100 ms update-decorations scheduler. EditorGroupView handles EDITOR_DIRTY to pin previews before the next frame instead of scanning dirty state. EditorStatus subscribes to the active code editor’s cursor, model content, options, language and encoding events; MediaPreviewStatus subscribes to active preview metadata and zoom changes. Search result events update the terminal-specific activity badge. The host no longer refreshes status or search badge state on every frame. Suggest listens to public cursor-selection, model-content, language, focus and type events, with the same quick-trigger deadline queue; OvertypingCapturer listens to onWillType. No Tab.onEditorChanged or contribution scan remains in the application loop.
* Twenty Search commands are registered as Action2 contributions by the search action
  modules. Find and result navigation open Search by view ID. Toggles and toolbar
  actions use the active view through IViewsService. The palette keeps its
  existing command IDs, labels and visibility.
* WorkbenchThemeService owns theme registry initialization, configured color-theme fallback loading, async cancellation, and the upstream configuration listener. It installs customizations before the color-theme event; the host only consumes the resolved theme for terminal palettes and syntax. UserKeybindingsLoader owns the profile resource watcher, upstream 50 ms reload schedule, raw-keybinding change detection, snapshot lifetime and async completion. The host consumes its onDidChange event instead of reloading keybindings on unrelated settings changes. File opens, external reloads, image decodes, theme loads and keybindings loads wake the window on completion. Closing an owner cancels its future and retracts its queued callback.
* TextFileService reads and decodes editor inputs for synchronous opens, interactive opens
  and watcher reloads. A missing input opens empty. A missing watched file reports a
  failed reload and preserves the open model. Closing or superseding a request cancels
  its read before releasing the path.
* Fresh and restored windows supply their initial service collection and call startup
  explicitly. Startup returns the instantiation service. The terminal opens command-line
  files after startup. Startup resolves
  the lifecycle service and signals Ready before initializing layout and starting
  the contribution registries. The editor part
  constructs group views from the registered group models. Each group restores
  its panes in model order and selects its active input. Restored inputs
  participate in the same active-editor events as newly opened inputs. Sessions
  save the active group ID and recent activation order. Closing the active
  group selects the previously active group. EditorPart saves and restores the
  SerializableGrid, including nested splits, proportions and the maximized leaf.
* Sidebar position updates the rail, sidebar, editor and panel rectangles together. The sash uses SplitView snapping on the side of the pointer where the sidebar sits.
* SCMHistoryViewPane creates the Graph hover when a row is hovered and disposes it when the hover clears.
* QuickDiffWorkbenchController follows mounted editor and configuration changes. Closing or hiding a file removes its model listeners and gutter decorations.
* MarkersView owns the Problems rows, cell rendering and input. The panel
  forwards its content rectangle and keeps focus when a selection previews a marker.
* Find reads the computed editor options on creation and on configuration changes.
  Find settings and language overrides apply before the next frame.
* MultiEditorTabsControl builds labels from the group model and resolves file icons
  through the theme service. Duplicate tabs use the pinned shortest distinguishing
  path algorithm.
* The native window supplies its parent document and terminal cell surface. Startup mounts the main container under that parent and disposal removes just the workbench subtree.
* Startup creates the activity bar, sidebar, editor, panel and status bar containers
  through their registered Parts in pinned source order before laying out the grid. EditorPart creates the grid
  container and EditorGroupView mounts its pane and watermark. All registered
  parts share the window document and terminal surface.
* The workbench options accept extra stylesheet class IDs and a layout reset.
  A reset skips stored profile sizes and workspace layout state.
* EditorService owns the shared sync/async text-editor opening path and the existing-file/image input lookup. TextFileService owns canonical path identity; the created editor, FileEditorInput and pane transfer ownership once. HistoryService merges stored and already-open files in MRU order. The terminal
  persists the legacy navigation and closed-editor records on shutdown.
* The layout service registers live parts and emits visibility, zen-mode and
  centering events. Layout owns zen entry, configuration changes and exit. The
  zen action and exit binding resolve the layout service. Layout restores
  workspace zen mode, editor centering and visibility, and profile part sizes. Centering considers the number of columns, the maximized
  group and the capabilities of visible editors. Stacked groups share one
  column. Layout registers group listeners before contributions start and installs the
  active editor listener after groups restore. Workbench context keys subscribe to layout and working-copy events.
* The service collection and instantiation service support explicit lazy
  factories. Layout signals readiness after restoring part state and signals full
  restoration after editor groups finish. Workbench races full restoration against
  two seconds, then schedules Eventually after 2.5 seconds and a window idle
  callback capped at another 2.5 seconds. The terminal host supplies monotonic
  time and idle opportunities. Contributions observe lifecycle phases and session saving runs
  on the workbench will-shutdown event. The workbench forwards did-shutdown after
  persistence. The native host releases the window after event dispatch returns. Document symbols use one shared outline-model service.
* The inline completion session attaches the active editor to provider RPC.
  InlineCompletionsController owns request deadlines, editor listeners and
  context updates. Editor commands resolve Tab and Escape for visible results.
* The Vim and Helix status entries capture prompt input after Quick Input.
  The status bar mounts the field before paint. An entry removes its
  document listeners when disposed. The picker resolves configured Quit
  during capture. The desktop no longer branches on prompt or picker
  visibility. The compiled extension host observes active editor changes
  and detaches both key and mouse listeners when the editor closes or
  the host shuts down. WindowKeybindings registers once per window and
  invalidates its resolver on changes to user keybindings.
* The main-thread message adapter receives notification and dialog service interfaces; the native prompt queue replaces the previous modal quick picker.
* Task providers, authentication account choices, file-icon theme data and
  sidebar moves have service owners. Simple Browser uses its bundled command
  handler and launches Lynx in a terminal editor. The bundled references view
  uses the extension command API to query reference and implementation providers
  and the window API to reveal a result.
* TerminalSuggestAddon requests completions through ITerminalCompletionService.
  The RPC reply wakes the terminal view directly. The terminal host currently
  supports explicit requests to the bundled terminal-suggest provider and
  appending a suffix at the prompt cursor.
* The Vim and Helix runtimes register their commands and persist user settings through
  the built-in extension API. Each owns the key handlers for its activation.
* The tunnel view owns the two Ports palette actions. The compiled-in extension
  registers its private local provider with the workspace API and uses the
  window terminal API.
* ContextMenuService owns the terminal popup, input capture and hide-before-action
  ordering. Outline, SCM Changes and SCM History resolve their registered actions
  through MenuService with pane-scoped context keys. StatusbarPart builds actions
  for the clicked entry.
* The SCM changes and history panes read settings through IConfigurationService.
  Configuration change events apply settings to open panes, including edits
  made through the configuration API. The graph restores its workspace view mode
  before applying the configured default.
* POSIX process exit wakes the terminal host. TerminalInstance flushes its final
  output and emits onExit before the panel or editor removes the instance.
  Pending writes resume on writable descriptor events.
* The terminal host owns its input buffer, descriptor waits, resize handling
  and frame composition. It paints parts, active editor panes, terminal overlays, group and part borders, sashes, emits image
  and ANSI updates, and positions the hardware cursor. Breadcrumb and outline updates request a frame from their
  model listeners. Contribution actions and menus are registered through the
  platform registries; only the native service bindings and cross-part
  window adapters remain in the composition root. The native CLI schedules
  OS readiness, deadlines and startup wiring.

The startup sequence below describes the pinned target. The composition port,
notification center and toasts, full layout restoration and event-driven
background services are implemented in part; see the current scope described above.

## Terminal boundaries and remaining portable gaps

The pinned Workbench's DOM grid uses pixel dimensions, auxiliary windows,
floating panels and traffic-light title controls. The single terminal window
uses cell geometry and cannot provide those browser/window APIs. Browser font
metrics and macOS font smoothing belong to the browser renderer, while the
terminal supplies cell width. ARIA live regions and accessible view require
browser accessibility infrastructure; browser text selection and IME are
replaced by the terminal input boundary. Notification model, center, toast,
status and action handling are retained. The JavaScript global rejection/error
handler and performance marks do not have a browser window or promise runtime
in Zig; native errors propagate through typed errors and logging. The terminal
contribution renderers provide their own code-block and hover delegates rather
than installing browser DOM delegates at Workbench startup.

The original Workbench-state polls have been removed. Remaining methods with a
`poll` name in the owner modules are adapters to a posted worker completion or
a deadline (Explorer listing, Markdown rendering/top-line throttling,
TextMate worker replies, experimental-settings scheduler tests), not scans
from Workbench or the terminal frame loop. The input loop waits for fd/handle
readiness and dispatches registered deadlines or completion events.

Other portable feature gaps are called out in the individual owner notes
above. They are not treated as browser-only omissions or as completed ports;
the Workbench composition split does not claim to implement every VS Code
contribution. Native composition still supplies the explicit service factories,
terminal view factories, profile/workspace setup and cross-part focus/I/O
callbacks.

## Implementation owners

| Current responsibility | Pinned owner or terminal adaptation |
| --- | --- |
| Startup, registries, context keys, listeners, part creation, notifications, restore | workbench.ts in declaration and invocation order |
| Part visibility, dimensions, zen/centered layout, persistence | Layout, Part and IWorkbenchLayoutService. Grid and SplitView own sash behavior |
| Group/session reconstruction | EditorPart, EditorGroupView and editor group model. The session file transports the storage memento |
| Menus, command metadata and keybindings | Contribution actions, Action2, MenuRegistry and MenuService. Terminal popup painting and pointer input use ui |
| File icons | Theme service and fileIconThemeData. Seti associations belong to the theme and Nerd Font translation belongs to terminal rendering |
| Task, authentication, message and completion RPC | Main-thread customers call their corresponding services |
| References, port forwarding and Simple Browser commands | Extension command handlers and extension API |
| Sidebar view moves | View descriptor service, ViewPaneContainer and SidebarPart |
| Symbol picker, breadcrumbs and outline | Shared editor OutlineModelService. DocumentSymbolsOutline creates outlines for OutlineService |
| Markdown preview open, follow and reveal | markdown-language-features preview manager, editor groups and webview inputs. Terminal rendering and image protocols adapt the view |
| Quick access | Quick input service and individual providers |
| Terminal, SCM, Git and search | Terminal actions/service/views, SCM views, Git provider and search actions/views |
| Editor status, markers and breadcrumbs | Statusbar and editor parts, markers contribution, outline service |
| Configuration, keybindings, history and file operations | Corresponding services, text file and working copy models |
| Input, terminal capabilities, OS readiness and deadlines | Terminal host. Worker completion must wake the host while idle |
| Tests | Upstream owner paths and terminal host integration tests |

Upstream startup registers the layout service and sets Ready, initializes layout, starts
both registries, installs context keys and listeners, renders parts, creates
the workbench layout, lays it out and starts restoration. After layout readiness,
Restored races editor restoration against two seconds. Eventually uses the
delayed idle callback. The terminal host supplies time and readiness events.

The pinned layout tests exercise floating-panel CSS gap offsets and DOM sash
endpoints. The terminal uses whole-cell geometry without floating browser
panels or CSS pixel offsets. The owner layout tests exercise the corresponding
immediate panel-position/alignment boundary updates for normal and compact
activity rails, and host tests cover snapping, Alt-drag, visibility and size
restoration.

* Layout exposes the registered part containers and cell sizes through IWorkbenchLayoutService. Editor resize Action2 handlers use the upstream active-group-first rule, falling back to the outer editor part only in unchanged dimensions. Sash and terminal panel resize commands use the same layout service.

* Outline focus and ViewTitle commands are Action2 contributions in outlineActions, resolving the typed pane via IViewsService. The pane publishes title-action changes from its setters rather than commands updating the window toolbar. The previous terminal palette visibility is retained.

* The Markdown preview manager lives at the pinned extension previewManager owner path. It registers the existing commands and owns dynamic preview reveal/reuse, source navigation, refresh, configuration updates and the active editor subscription. The native editor pane remains the preview store/render boundary. Locked previews and webview restoration remain unported.

* EditorPart owns copying, merging, splitting and disposing groups using the existing EditorGroupView transfer contracts. EditorActions owns 29 split, duplicate, close/join and move/copy-to-group Action2 registrations with the original palette metadata. The group releases discarded panes. The terminal controller and drop target supply terminal creation and drag cancellation. Native focus still enters the desktop. The native transfer contract is still a subset of the full IEditorGroupsService.

* SymbolNavigationAction owns provider results, cancellation, reference picks and Action2 registrations in goToCommands. An inlay hint can anchor provider work to another model without moving the source cursor. Each code editor lazily creates its own ReferencesController. Preview text still comes from the current model. Full reference trees and alternative-command handling remain open. GotoSymbolQuickAccessProvider owns its outline subscription and result labels. It follows IEditorService changes, reads the modified control in a diff, excludes composite editors and resolves the outline model service on demand. Extension requests use registered hover, outline and navigation commands.

* SettingsEditor2 and MultiDiffEditor publish active-pane state into the terminal command scope. EditorGroupView observes active and visible editor changes. The terminal retains cross-group comparison visibility and permits retained Git snapshot sides to swap. The pinned editorGroupView.ts uses per-group visibility and checks file providers and writability for swap. DiffEditorWidget binds its model URIs and moved-text selection independently of gutter menus. ListService exposes tree state from the focused registration. WorkbenchContextKeysHandler now selects the focused or active code editor on document focus and editor-service events. The widget reports language, model, read-only and configuration changes. EditorStatus listens to the pane control and follows the widget across model changes, releasing document encoding listeners before detachment.

* EditorGroupView and EditorTabsControl read the primary resource via EditorResourceAccessor. Static group providers supply the active custom editor ID. Image preview inputs expose their compatible view type and a file-backed Markdown preview exposes its type on the retained pane. The dynamic side preview is a webview. Full custom editor models, capability events and dynamic provider registration are still open.

* Quick input owns its provider keys. BreadcrumbsControl, StatusbarPart, EditorPart and ModalEditorPart own their focus keys. The terminal controller updates focus for the instance that receives input. PaneCompositePart publishes the active ID, contribution visibility and focus, and ListService applies the focused widget's scope. The window supplies native focus transitions and presentation requests.

* LinkDetector resolves IOpenerService at command execution. OpenerService decodes command arguments only for callers that opt in. It extracts selection fragments for ICodeEditorService and sends supported external URLs to the native worker. Markdown supplies its own open-column preference. Deferred resource opens from hover widgets still use EditorOpening.OpenerAdapter.

* EditorService owns the native editor-opening adapter, including synchronous and asynchronous text/image opening, pending read cancellation, external-change reload completion, and preview replacement cleanup. Image inputs now have one ownership-transfer path. The file-system change event reaches the service directly; the window only supplies status, view setup, reveal and focus hooks.

* SearchViewTerminal owns the native Search view/service lifetime and document queries. SearchEditorFactory in searchEditor.contribution creates and navigates Search Editor inputs and registers the two palette actions; ReplaceService owns the native open/closed file edit adapter. The window supplies only editor focus/configuration/layout hooks. The closed-file adapter still uses the terminal byte-offset path rather than the full upstream bulk-edit service.

* The Git extension owns command registrations, remote publish picker identity and labels, and resolving snapshot diff contents (including unsaved working editors). SCMContribution owns its registered view container and model; SidebarPart owns view-container mounting and unmounting. The workbench supplies the native editor and SCM selection callbacks.

* The portable Workbench owns Layout, InstantiationService, the upstream startup/registry/context/listener/part order, the notification controller and restore deadlines at the pinned upstream path. The native window in src/tui supplies explicit service instances and window lifecycle/focus callbacks.

* The portable Workbench now lives at the pinned browser/workbench.zig path and owns Layout, the service-instantiation lifecycle, registered part creation, notification handlers and restoration deadlines. TerminalWorkbench is the native window adapter, and TerminalHostLoop owns fd/input readiness and frame delivery. Generic integration suites receive the window type at the test root. Remaining native feature wiring is still debt, not part of the faithful portable Workbench.

* WorkbenchContextKeysHandler owns the window context key handles. The native focus, active editor, layout, activity and quick-input events refresh their state; editor language/read-only and Search result focus use their own change events. The input dispatcher no longer refreshes context by scanning state before every global key.

* CodeEditorWidget exposes the native equivalent of upstream getContribution by registered contribution ID. Find, Sticky Scroll and WordHighlighter register/unregister their mounted controllers and own their Action2 commands. File Save/Revert use EditorInput and the editor groups service; Go to File uses IQuickInputService. All existing palette entries retain their original visibility and labels.

### Status bar entry commands and presentation

The pinned `statusbarItem.ts` dispatches ordinary commands and arguments in
`StatusbarEntryItem.executeCommand` and reports failures to the notification
service. The old desktop executor dropped string arguments and could only
report errors on an active tab. The item now uses the same command DTO and
registry binding as providers. `ManageExtensionAction.run` supplies the
extension identifier as the first argument. This does not register a missing
`_extensions.manage` command. The terminal still uses a plain hover label
and does not implement the browser's sticky, focusable tooltip.

In `statusbarPart.ts`, entry accessors update their items, visibility events
update compact entries and workbench state changes update styles.
`statusbarModel.ts` moves focus to the destination label. The terminal
previously checked a hash of two revisions and frame inputs. Relative
navigation could move focus without changing either revision, leaving
the underline on the previous entry. Accessors, layout, visibility, focus,
hover, style and workspace changes now schedule one presentation callback.
The part removes that callback before painting and detaches pending work
and subscriptions on disposal. A mounted modal editing input keeps its own
paint hook while it borrows the entry. An update still rebuilds the flex
row. Per-item DOM retention across updates remains a difference from the pin.

### Theme construction and consumers

The constructor in `services/themes/browser/workbenchThemeService.ts`
receives language and configuration services, registers theme listeners
and uses extension registries. In Minecode the first divergence was
`Controller.ensureThemeService` calling the desktop window to prepare the
registry and attach consumers. Preferences imports
`settingsEditorColorRegistry.ts` through its editors upstream. Minecode's
shared contribution entry now supplies that registration for each window's
color registry. The controller binds theme extension points and the language
catalog during creation. A failed catalog subscription now fails construction
and releases the service. Sidebar and panel bindings are installed alongside
other window listeners before startup. Search and Multi Diff borrow the
current file icon theme for the service's lifetime.

The controller uses the UI window to request presentation after publishing
palette and icon changes. Theme creation attaches the configuration service
directly, as do the Git model, terminal controller and breadcrumb collection.
Syntax colors, the terminal color scheme and
cell-based icon selection remain terminal adaptations. This does not provide
a browser stylesheet or OS color scheme integration.

### Configuration before the first editor

The pinned `DesktopMain.initServices` awaits `createWorkspaceService`,
including `workspaceService.initialize(workspace)`, before starting the
workbench. Minecode skipped the initial binding for a window with no
settings paths. The first editor could then publish all defaults from
inside its own configuration callback. Desktop startup now delivers the
configuration before Ready. Initial settings reach theme creation, the Git
model, the terminal controller and the breadcrumb collection during
construction; there is no separate desktop binding pass. Migrations bind at
construction and start at their registered Eventually phase. Opening an
editor, starting language features,
opening Search Editor and showing a theme picker no longer trigger that
initial binding.

`DesktopMain.createWorkspaceService` owns construction and watcher
startup. The registry stays with the configuration service across
workspace and profile changes. Cached preferences and extension point
handlers release their references before service disposal. Minecode still
constructs the workspace context separately and supplies the stable settings
service directly to consumers constructed with the workbench.

In the pin, `MainThreadConfiguration` gets the initial data and
subsequent snapshots through `IConfigurationService.getConfigurationData`.
The compiled and Node hosts now share that service. The Node adapter takes
context keys directly. Its extension point batch invokes the no-argument
`reloadConfiguration` overload. The port reloads local scopes synchronously.
Remote settings and target-specific reloads remain outside this path.

* `MultiDiffEditor.createEditor` reads the current variant before creating
  the widget. The pinned `observableWorkbenchMultiDiffEditorVariant` uses
  the registered `noCards` default. Minecode fell back to `cards` before
  settings were available. Publishing defaults changed the variant during
  `DiffEditorItemTemplate.createBinding`. `MultiDiffEditorWidget.setVariant`
  destroys the old implementation, leaving the original editor invalid.
  The F4 fold-glyph regression crashed at the next access to its document.
  The settings observable and schema now use the same default. An explicit
  variant change still replaces the widget.
* `ShowMultipleEditorTabsAction` in `browser/actions/layoutActions.ts`
  excludes the already active mode. The default in
  `browser/workbench.contribution.ts` is `multiple`. Only the empty-window
  availability bit changed in the palette capture. The action's metadata
  and its availability after opening an editor stayed the same.
* With defaults loaded, a Problems view with no workspace folders uses
  the global `files.exclude` expression, following
  `MarkersView.getFilesExcludeExpressions`. Each filter owns the compiled
  exclusions and the arena containing its text, sources and patterns.
