# Workbench ownership and port notes

The reference is `vscode/src/vs/workbench/browser/workbench.ts` at
`e31c2e52`. The portable Zig Workbench occupies the corresponding path. This
is the single ledger for workbench contribution ownership, production file
ownership, implementation notes and remaining portable gaps. See
[design](design.md#workbench) and [terminal UI](terminal-ui.md) for the
architecture and terminal adaptations, and the [view audit](view-audit.md) for
per-view fidelity.

## Contribution ownership

[Shared composition](../src/vs/workbench/workbench.common.main.zig) registers
15 workbench contributions per window. The
[registry](../src/vs/workbench/common/contributions.zig) owns their instances,
isolates constructor failures and cancels pending activation at shutdown.
It supports lazy lookup by ID and activation on editor pane creation.
The [registry tests](../src/vs/workbench/test/browser/contributions.test.zig)
cover phases reached before and after startup, late registration, instance
identity, failed constructors, existing and future panes and early shutdown.

| Activation | Owners |
| --- | --- |
| BlockStartup | SCM multi-diff source resolver |
| BlockRestore | Workspace trust request handler and bulk edit preview handler |
| AfterRestored | Word wrap context keys, workspace watcher, language status, Problems status and activity, Running Tasks, media preview status, active image context key, Quick Diff and active SCM repository |
| Eventually | Document symbols outline creator and automatic tasks |

The merge navigation and toggle commands are Action2 registrations.
They resolve the active pane and use its MergeEditor session. Quick Access
uses the window keybinding registry for opening shortcuts and owns input
while visible. Neither change adds a lifecycle contribution to this table.

The other changes follow the lifetime of each feature.

* [Running Tasks](../src/vs/workbench/contrib/tasks/browser/task.contribution.zig)
  observes the task system's `Changed` event. Build progress ends when the
  last matching build becomes inactive or terminates.
  [RunAutomaticTasks](../src/vs/workbench/contrib/tasks/browser/runAutomaticTasks.zig)
  handles folder-open tasks, permission and a single retry for late task
  configuration. The task service owns the configuration event.
* Each code editor owns its word wrap, settings and Quick Diff controllers.
  Editor groups publish active pane changes after mounting the control.
  The workbench Quick Diff controller borrows the editor controller.
* The [terminal registry](../src/vs/workbench/contrib/terminal/browser/terminalExtensions.zig)
  creates a [suggest contribution](../src/vs/workbench/contrib/terminalContrib/suggest/browser/terminal.suggest.contribution.zig)
  per terminal. The extension host supplies the completion provider. Closing
  a terminal or removing the provider detaches outstanding requests.
* The [file input factory](../src/vs/workbench/contrib/files/browser/files.contribution.zig)
  creates the [shared document input](../src/vs/workbench/contrib/files/browser/editors/fileEditorInput.zig).
  The [Markdown extension](../src/extensions/markdown-language-features/src/extension.shared.zig)
  owns language features and preview code. The
  [Mermaid extension](../src/extensions/mermaid-markdown-features/preview-src/markdown/index.zig)
  supplies its renderer.
* The [snippets service](../src/vs/workbench/contrib/snippets/browser/snippetsService.zig)
  consumes manifest updates at Restored or on first lookup after that phase.
  [Desktop composition](../src/vs/workbench/workbench.desktop.main.zig)
  registers the local extension resource loader. EditorFeatures registers
  snippet completion before word suggestions and removes the registration
  before the service is disposed.
  [Commands](../src/vs/workbench/contrib/quickaccess/browser/quickAccess.contribution.zig)
  and [Search](../src/vs/workbench/contrib/search/browser/searchQuickAccess.contribution.zig)
  register Quick Access descriptors. The controller constructs providers on
  first use. Workspace symbol registration works before the first search.
* The [test service](../src/vs/workbench/contrib/testing/common/testServiceImpl.zig)
  owns the provider count, capabilities and refresh state. The
  [test result service](../src/vs/workbench/contrib/testing/common/testResultService.zig)
  publishes running and result keys even when no view is mounted. The
  [Git service](../src/vs/workbench/contrib/git/browser/git.contributions.zig)
  is a delayed singleton in the window service collection.

[Workbench integration tests](../src/tui/workbench.test.zig) cover task
permissions and startup, build progress, watcher identity, shared trust
requests, terminal closure during completion and Quick Diff shutdown.
The [task system test](../src/vs/workbench/contrib/tasks/test/browser/terminalTaskSystem.integration.test.zig)
also checks Running Tasks through the terminal event path.

### Service and view lifetimes

[DesktopMain.initServices](../src/vs/workbench/electron-browser/desktop.main.zig)
initializes configuration for an empty workspace as well as for a selected
profile. The first editor cannot trigger initial settings delivery in the
middle of mounting a Multi Diff widget. Search Editor, language activation
and theme pickers use the existing service. See the
[design notes](design.md#workbench) and the
[mounted profile tests](../src/vs/workbench/services/configuration/test/browser/configurationService.test.zig).

[EditorFeatures](../src/vs/editor/editor.all.zig) owns shared provider
registrations, markers and semantic tokens. The
[Git extension](../src/extensions/git/src/main.zig) resolves its services
at registration. Neither changes the phase counts above.

[ExplorerViewPaneContainer](../src/vs/workbench/contrib/files/browser/explorerViewlet.zig)
owns the Explorer model, view and pane descriptors. It resolves the
tree when the descriptor becomes visible and replaces its roots on
workspace changes. Extensions installs a factory on its registered
composite. A successful open retains the lists and search header.
ViewsService resolves the current pane through its descriptor. A
contributed container borrows its model from ViewDescriptorService
until deregistration.
[OutlineView](../src/vs/workbench/contrib/outline/browser/outlinePane.zig)
creates its pane lazily. SidebarPart and PanelPart register their containers
with [PaneCompositePart](../src/vs/workbench/browser/parts/paneCompositePart.zig).
Hiding a composite detaches its subtree and keeps the view's listeners and
selection alive. The terminal surface has an explicit unmount hook.

Debug Console, Output and Refactor Preview use the single-view factory
in PaneCompositePart. It creates the view through the instantiation
service on first reveal. The preview contribution is already listening
for edits at BlockRestore and listens for completion during each session.
[ViewsService](../src/vs/workbench/services/views/browser/viewsService.zig)
publishes visibility and focus changes from those bodies and from
[ViewPaneContainer](../src/vs/workbench/browser/parts/views/viewPaneContainer.zig).
The Output service follows the view event across panel switches. The
window still supplies the Output path opener and concrete service storage.

The Search contribution registers `workbench.view.search` in the
terminal's `search` container. Its first mount creates the form, result
model and list registration. Search Editor can start the shared
workspace search service without a sidebar view. A workspace change
releases that service and view. The active composite can mount a new
view even when its container survives the change.

## Production ownership

Paths are relative to `src/vs/workbench/`.

| File | Responsibility | Remaining work |
| --- | --- | --- |
| `browser/workbench.zig` | Strict instantiation, registry startup, context-key handler, lifecycle listeners, part construction, notifications, layout and restore | Separate the cell geometry and editor listener dependencies still reached through Layout |
| `electron-browser/desktop.main.zig` | DesktopMain.open, launch setup, restore and reload, initial editor requests | Workspace replacement and launch operand application now expire once; remaining setup is native composition |
| `electron-browser/window.zig` | NativeWindow shutdown subscription and editor wait lifetime | Bind remaining native lifecycle hooks through services |
| `electron-browser/terminalHost.zig` | Readiness, decoded input, suspend, resize, presentation and image reports | Keep terminal report normalization at the boundary |
| `electron-browser/terminalWorkbench.zig` | Concrete storage, service and context bindings, part wiring and feature adapters | Workspace reactions now use subscribers; provider setup and remaining feature callbacks stay at the composition boundary |

The production import graph has no `src/tui/` exceptions. The earlier
`terminalServices.zig` adapter and `browser/workbenchHost.zig` have been
removed. TerminalWorkbench imports DesktopMain for the portable Workbench
and options types. DesktopMain constructs the workbench. Only DesktopMain
imports TerminalHost in production.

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

Other portable feature gaps are called out in the owner notes below. They are not treated as browser-only omissions or as completed ports;
the Workbench composition split does not claim to implement every VS Code
contribution. Native composition still supplies the explicit service factories,
terminal view factories, profile/workspace setup and cross-part focus/I/O
callbacks.

### Upstream coverage and missing owners

The original inventory counts upstream source sites, including unimplemented
features and alternative platforms. Examples of missing owners include
notebook startup, search editor restoration, snippet code actions and tab
completion. The local task system has no terminal
reconnection or remote readiness barrier. Selected workspace roots are still
implicitly trusted. Restricted mode and its trust transitions remain
unported. The [design notes](design.md#workbench) describe the terminal
adaptations.

### Extracted shell follow-ups

These ownership gaps remain after the shell extraction:

- `browser/workbench.zig` still reaches `Layout` for cell geometry and editor
  listener dependencies; `electron-browser/window.zig` still binds native
  lifecycle hooks outside services; and `electron-browser/terminalWorkbench.zig`
  retains concrete storage, service and context bindings, provider setup and
  feature callbacks at the composition boundary.
- Closing editor tabs, updating part focus and arranging layout still receive
  desktop callbacks. Search retains its local activity alias and separate
  SearchWindow body.
- The terminal panel's asynchronous focus retry and movable terminal view
  remain open. Reconnecting a running terminal across reload is still open.
- The terminal shares one editor focus event where upstream distinguishes
  widget and text focus.
- Individual tab children still rebuild inside the retained strip.
- The extension host still needs concrete task attachment and cancellation
  hooks, and a launch adapter still opens a terminal profile in an editor.

### Owner-note follow-ups

- Editor inputs: Search Editor backing files, external configuration updates,
  workspace persistence and notebook search; preferred URI/custom label updates
  for text inputs; dynamic untitled names; webview title icon changes; and
  forced binary reopening.
- Editor groups and actions: resolver prompt, share and split/move submenus;
  the per-group Reopen Editor With submenu; conditional extension-palette rows;
  full upstream action metadata; asynchronous custom-close callbacks, autosave
  confirmation buckets and the progress service; and the native transfer
  contract that remains a subset of the full `IEditorGroupsService`.
- Lists, views and menus: multiple-selection arrays/context keys, scoped
  per-widget context services, list find/type-navigation configuration, richer
  list operations and focus restoration; Open Editors, separate EmptyView, SCM
  Repositories and extension-generated containers; general view relocation and
  arbitrary user-defined badge formats; auxiliary bar and alternate-window
  layout modes.
- Search and editing actions: complete Search result command conditions, full
  Paste As selection semantics, and multi-folder search worker options that
  still use a single exclusion expression.
- SCM and Git: branch-protection prompts; bulk clean, trash and
  checkout-conflict dialogs; parent-repository consent, ignored/unsafe
  repository tracking and multiple open repositories; status/ref reads that
  can still block completion.
- Dialogs and notifications: dialog input, checkboxes and Markdown details.
- Configuration and languages: application, policy and remote configuration
  layers; remote settings and target-specific reloads; a shared global
  language registry beyond the per-document service.
- Other feature owners: locked Markdown previews and webview restoration; full
  custom editor models, capability events and dynamic provider registration;
  full reference trees and alternative-command handling; deferred hover
  resource opens that still use `EditorOpening.OpenerAdapter`; and the
  closed-file Search Editor replacement adapter that still uses the terminal
  byte-offset path instead of the upstream bulk-edit path.
- Extensions and status: the missing `_extensions.manage` command, a plain
  hover label instead of the browser's sticky focusable tooltip, and remaining
  terminal action host adapters at the native boundary.
