# Workbench contribution ownership

## Current implementation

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
[startup comparison](workbench-audit.md#configuration-before-the-first-editor)
and the [mounted profile tests](../src/vs/workbench/services/configuration/test/browser/configurationService.test.zig).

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

The [shell inventory](workbench-shell-inventory.md) records remaining
window bindings, including editor attachment and launch-time activation.

### Remaining gaps

The original inventory counts upstream source sites, including unimplemented
features and alternative platforms. Examples of missing owners include
notebook startup, the output contribution, search editor restoration,
snippet code actions and tab completion. The local task system has no
terminal reconnection or remote readiness barrier. Selected workspace
roots are still implicitly trusted. Restricted mode and its trust transitions
remain unported. The [design notes](design.md#workbench) describe the
terminal adaptations.

## Original audit at `b8b0b5baa`

The rest of this document and both CSV inventories describe the checkout
**before these changes**. The findings, directory counts and source line
references below are historical. To inspect an old local path, use
`git show b8b0b5baa:<path>` from the repository root.

Minecode source at `b8b0b5baa` compared with
[VS Code 1.147.0](../vscode/src/vs/workbench/contrib) at
`e31c2e52f563620846caab877103f630ea361b9c`. This extends the
[workbench shell audit](workbench-audit.md) and the
[editor contribution audit](editor-contribution-ownership.md).

**The port still gives the terminal window responsibility for starting and
stopping portable features.** Quick Diff is the only workbench contribution
in this subtree whose instance the workbench registry creates and disposes.
One visible consequence is that Running Tasks never attaches its status
listener. Automatic tasks also have two owners with separate dispatch rules.

## Original scope and evidence

* The [local file inventory](workbench-contribution-files.csv) covers all 239
  production Zig files across 35 directories. For each file it shows the
  upstream path match, direct importers and every import site outside its
  feature directory. Another 62 test files, two test helpers and eight media
  fixtures are outside the production counts.
* The [registration inventory](workbench-contribution-registrations.csv)
  identifies all 420 upstream calls to `registerWorkbenchContribution` or
  `registerWorkbenchContribution2` by source, line, constructor, ID expression,
  activation and enclosing condition or function. Paths in both inventories
  are relative to the respective `src/vs/workbench/contrib/` unless they
  begin with `src/`. Counts include platform variants and guarded calls.
  Each figure counts source sites, so an individual window can activate fewer.
* Minecode and VS Code share 33 directory names. The other two local features
  are `hints` and `vim`. Of 104 upstream directories, 71 have no local
  counterpart and account for 256 calls. The 33 shared directories account
  for 164 calls. The breakdown below applies to **those 164 sites**.

| Upstream activation | Sites | Registry owns instance | Window callback at same phase | Window callback at another phase | No dedicated registry entry |
| --- | ---: | ---: | ---: | ---: | ---: |
| BlockStartup | 26 | 0 | 0 | 0 | 26 |
| BlockRestore | 24 | 0 | 0 | 0 | 24 |
| AfterRestored including legacy Restored | 74 | 1 | 2 | 0 | 71 |
| Eventually | 40 | 0 | 0 | 1 | 39 |
| **Total** | **164** | **1** | **2** | **1** | **160** |

The last column combines responsibilities implemented under other owners
and features without a port. For instance, Bulk Edit already installs a
preview handler, while Notebook only supplies extension metadata. Of those
160 sites, the inventory names eight alternative or skipped creation paths
and marks the other 152 as having no dedicated registry entry. A callback
at the right phase still leaves the instance and disposal outside the
registry.

## Original findings in priority order

### 1. Task status misses startup and automatic tasks have two owners

**Running Tasks.** VS Code [registers TaskStatusBarContributions at Restored](../vscode/src/vs/workbench/contrib/tasks/browser/task.contribution.ts#L164).
Its [listener](../vscode/src/vs/workbench/contrib/tasks/browser/task.contribution.ts#L76)
updates `status.runningTasks` on task state changes. Minecode has a
[TaskStatusBar listener](../src/vs/workbench/contrib/tasks/browser/task.contribution.zig#L24),
but window construction skips its only installation site.

1. [TerminalWorkbench.init](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L780) clears the
   task service and status pointers, then [initializes shell models](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L808).
2. [initShellModels](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2008) calls
   [initStatusHint](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2131). The Problems
   status is created. The Running Tasks branch requires a non-null service.
3. [Task service initialization](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L1165)
   follows that branch. No later call installs the status listener.

Register the status owner at Restored and dispose its subscription before
the task service. Cover first start, a second task, termination and the last
task ending. Check the upstream `Changed` event and build progress semantics
when porting the listener. The existing Zig listener handles start, end and
termination.

**Automatic tasks.** [VS Code registers RunAutomaticTasks](../vscode/src/vs/workbench/contrib/tasks/browser/task.contribution.ts#L50)
at `Eventually`. [Its constructor and `_tryRunTasks`](../vscode/src/vs/workbench/contrib/tasks/browser/runAutomaticTasks.ts#L27)
handle task reconnection, workspace trust changes, explicit user settings,
a single `_hasRunTasks` guard, task-system readiness, disposal and a bounded
wait for late task configuration. Permission handling belongs to that owner.

1. Minecode's [initTaskService](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L3596)
   immediately calls [AbstractTaskService.runAutomaticTasks](../src/vs/workbench/contrib/tasks/browser/abstractTaskService.zig#L1465).
   The [configuration binding](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L897) has no
   service yet. [getValue](../src/vs/workbench/services/configuration/browser/configurationService.zig#L1078)
   returns null, so this initial attempt exits before setting
   `automatic_tasks_started`. The [allow command and picker](../src/vs/workbench/contrib/tasks/browser/abstractTaskService.zig#L803)
   can enter the method later, when configuration is available. The service
   skips hidden tasks and guards repeat calls.
2. A separate [AfterRestored registration](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L920)
   calls [runAutomaticTaskGroup](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L3175).
   The window independently reads the setting and task configuration,
   checks raw `runOptions.runOn` and calls `runTask`. This path bypasses the
   service guard and has no equivalent hidden-task check. Both paths assume
   a trusted workspace.

The
[existing service test](../src/vs/workbench/contrib/tasks/test/browser/abstractTaskService.test.zig#L614)
repeats the service method. It never enters the window callback.

**Reproduction at `b8b0b5baa`.** A temporary integration test used
[TestWindow.initWithOptions](../src/vs/workbench/test/browser/workbenchTestServices.zig#L18)
with one workspace folder, one `folderOpen` shell task in `.minecode/tasks.json`
and `task.allowAutomaticTasks` set to `on` in a temporary settings file.
After startup it bound the settings, retained the task service's workspace
and installed a recording terminal launcher that returned null. The service
configuration callback returned `on` for the automatic task setting.

| Checkpoint | Observation |
| --- | --- |
| After window startup | The task service existed and `automatic_tasks_started` was false. |
| After advancing through Restored and Eventually | Problems status existed, `task_status` was null, the launcher had received one request and the flag was still false. |
| After explicitly invoking `service.runAutomaticTasks()` | The launcher had received two requests in total and the flag was true. |

Ordinary startup produced one request. The second required a separate
service invocation. The launcher started no process, so there was no
running task to trigger the already-running check. The probe was removed
after the audit to avoid locking the incorrect behavior into the suite.

Port the single `RunAutomaticTasks` owner and its event dependencies. Exercise
both early and late configuration with a recording task service through real
workbench startup. Verify reconnect, trust changes, explicit opt-out, one
dispatch per eligible task and shutdown while waiting. Remove both startup
shortcuts when the owner takes over.

### 2. Shared registration and the phase scheduler are incomplete

[WorkbenchContributionsRegistry](../vscode/src/vs/workbench/common/contributions.ts#L171)
records IDs, constructors, lifecycle phases, lazy lookups and editor-pane
triggers. [doInstantiateByPhase](../vscode/src/vs/workbench/common/contributions.ts#L296)
runs Starting and Ready synchronously. Restored and Eventually run in idle
slices with 500 ms and 3,000 ms forced timeouts respectively. Eventually waits
for restored contributions to finish. Creation through the instantiation
service isolates failures, remembers instances by ID and collects disposables
until shutdown.

[WorkbenchContributions](../src/vs/workbench/common/contributions.zig#L34)
already supports phase mapping, late registration, shutdown cancellation and
disposal of instances returned by `registerInstance`. Its entries hold a
context and callback or factory. It lacks IDs, lookup, lazy and editor-pane
triggers. The [phase continuation](../src/vs/workbench/common/contributions.zig#L110)
drains all matching entries inline and returns the first error after the
loop. The [window's Eventually timer](../src/vs/workbench/browser/workbench.zig#L272)
controls the lifecycle transition. It supplies no idle budget for creating
contributions. Across the full pin, three sites use editor-pane activation
and one uses lazy activation, all outside the shared directories.

[Workbench.startWorkbench](../src/vs/workbench/browser/workbench.zig#L102)
starts the registry. [Shared composition](../src/vs/workbench/workbench.common.main.zig#L16)
registers only [QuickDiffWorkbenchController](../src/vs/workbench/contrib/scm/browser/quickDiff.contribution.zig#L20).
Its factory starts the controller and returns a disposer. The
[shutdown regression](../src/tui/workbench.test.zig#L21287) checks that it
is released while the decorated editor is still alive.

The [window](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L919) supplies the other three
callbacks. The fourth callback there is configuration migration, registered
[elsewhere upstream](../vscode/src/vs/workbench/browser/workbench.contribution.ts#L27)
and excluded from the subtree totals.

| Feature | Upstream owner and trigger | Current lifetime in Minecode |
| --- | --- | --- |
| File watching | [WorkspaceWatcher, AfterRestored](../vscode/src/vs/workbench/contrib/files/browser/files.contribution.ts#L116) | The [window](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L3194) calls `ensureWorkspaceWatcher`, also called on workspace and settings-path changes. The watcher manages subscriptions. The window holds the watcher and [tears it down](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2650). |
| Word wrap context | [EditorWordWrapContextKeyTracker, AfterRestored](../vscode/src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.ts#L314) | The [tracker](../src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.zig#L331) listens to editor, model and configuration events. The window [starts it](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L3199), [explicitly refreshes it](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L5770) and [deinitializes it](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2562). |
| Automatic tasks | `RunAutomaticTasks`, Eventually | The window calls the service during setup and runs its own AfterRestored callback as described above. |

### 3. Existing implementations bypass their upstream activation points

These concrete examples are part of the 160 sites without a dedicated
registry entry. Existing manual cleanup matters when transferring ownership.
Keep each registration, listener and disposer together so two owners never
release the same object.

| Upstream registration | Creation or activation in Minecode | Current cleanup or consequence |
| --- | --- | --- |
| [BulkEditPreviewContribution, BlockRestore](../vscode/src/vs/workbench/contrib/bulkEdit/browser/preview/bulkEdit.contribution.ts#L322) | [registerNativeServices](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L1834) constructs the contribution with its pane and installs the preview handler. | [deinitBulkEditPreview](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2135) owns both. Separate handler lifetime from pane mounting. |
| [LanguageStatusContribution, AfterRestored](../vscode/src/vs/workbench/contrib/languageStatus/browser/languageStatus.contribution.ts#L11) | [Native service registration](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L1760) creates the status contribution alongside its service. | [Window teardown](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2524) releases the status contribution. Its listeners can start before restore. |
| [DocumentSymbolsOutlineCreator, Eventually](../vscode/src/vs/workbench/contrib/codeEditor/browser/outline/documentSymbolsOutline.ts#L446) | [enableLanguageFeatures](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L4197) constructs and registers the creator. | [Window teardown](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2586) unregisters it. Its availability follows language setup. |
| [ScmMultiDiffSourceResolverContribution, BlockStartup](../vscode/src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.contribution.ts#L51) | [initShellModels](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L1991) constructs it beside the source resolver service. | [Shell teardown](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2185) disposes it. Registration depends on shell setup order. |
| [SCMActiveRepositoryController, Restored](../vscode/src/vs/workbench/contrib/scm/browser/scm.contribution.ts#L148) | [SCMContribution](../src/vs/workbench/contrib/scm/browser/scm.contribution.zig#L180) creates it with provider views. | [detachProvider](../src/vs/workbench/contrib/scm/browser/scm.contribution.zig#L345) destroys it. Provider churn can recreate a workbench-level controller. |
| [WorkspaceTrustRequestHandler, BlockRestore](../vscode/src/vs/workbench/contrib/workspace/browser/workspace.contribution.ts#L723) | [ResourceTrustRequests](../src/vs/workbench/api/browser/mainThreadWorkspace.zig#L98) holds a [prompt helper](../src/vs/workbench/contrib/workspace/browser/workspace.contribution.zig#L7). | The extension API owns outstanding replies. A prompt helper covers only part of the upstream workbench request listener. |
| [Problems status, Restored](../vscode/src/vs/workbench/contrib/markers/browser/markers.contribution.ts#L692) | [initStatusHint](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2122) creates the Problems status before the task service exists. | [deinitShellModels](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2164) releases it. The adjacent task status branch is skipped as described in finding 1. |

### 4. Editor contributions depend on host attachment

The shared directories contain 21 TypeScript calls named
`registerEditorContribution`. One is a [notebook registry forwarding
call](../vscode/src/vs/workbench/contrib/notebook/browser/notebookEditorExtensions.ts#L28).
The other 20 describe ordinary code-editor contributions. They have a
different lifetime from the 164 workbench registrations.

[attachCodeEditorContributions](../src/vs/workbench/workbench.common.main.zig#L78)
attaches three objects directly. [Initial setup](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L1274)
and [copied panes](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L5535) invoke the helper
and suppress errors. If an earlier attach fails, subsequent calls in the
helper are skipped. Creation depends on which host path constructed an editor.

| Owner upstream | Minecode implementation | Required boundary |
| --- | --- | --- |
| [ToggleWordWrapController, Eager](../vscode/src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.ts#L316) | [attach](../src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.zig#L164) explicitly registers an owned instance. | Register the eager descriptor when the workbench supplies the editor's services. Keep the workbench context tracker separate. |
| [SettingsEditorContribution, AfterFirstRender](../vscode/src/vs/workbench/contrib/preferences/browser/preferences.contribution.ts#L1523) | [attach](../src/vs/workbench/contrib/preferences/browser/preferences.contribution.zig#L241) creates a renderer and subscriptions immediately. | Let the editor instantiate the descriptor at the upstream phase and dispose it with the editor. |
| [QuickDiffEditorController, AfterFirstRender](../vscode/src/vs/workbench/contrib/scm/browser/quickDiff.contribution.ts#L33) | A [decorator entry](../src/vs/workbench/contrib/scm/browser/quickDiffDecorator.zig#L498) creates the controller and [destroys it](../src/vs/workbench/contrib/scm/browser/quickDiffDecorator.zig#L607). The [editor registration](../src/vs/workbench/contrib/scm/browser/quickDiffWidget.zig#L482) borrows the pointer. | Have the editor own the controller. Attach the current model and peek widget independently of controller lifetime. |
| [ToggleColumnSelectionAction.run](../vscode/src/vs/workbench/contrib/codeEditor/browser/toggleColumnSelection.ts#L39) | [ModeChange](../src/vs/workbench/contrib/codeEditor/browser/toggleColumnSelection.zig#L56) adds a persistent editor contribution. The action returns early when it cannot find it. | Keep the pending configuration operation with the action invocation and recheck the active editor after the update. No upstream descriptor exists for `ModeChange`. |

The two diff-editor registrations are closer to the pin.
[Shared composition](../src/vs/workbench/workbench.common.main.zig#L73)
passes `DiffEditorHelperContribution` and `DiffToggleWordWrapController`
descriptors to the diff widget. Preserve that per-widget owner. Add
workbench code-editor descriptors alongside the editor's existing
[descriptor setup](../src/vs/editor/editor.all.zig#L48), with dependencies
flowing from workbench to editor. Cover fresh, restored, split, diff and
detached editors, including disposal before first render.

### 5. Terminal suggestions share an adapter lifetime

VS Code [registers the delayed completion service](../vscode/src/vs/workbench/contrib/terminalContrib/suggest/browser/terminal.suggest.contribution.ts#L44)
and [registers TerminalSuggestContribution](../vscode/src/vs/workbench/contrib/terminalContrib/suggest/browser/terminal.suggest.contribution.ts#L277)
separately. Each [TerminalInstance](../vscode/src/vs/workbench/contrib/terminal/browser/terminalInstance.ts#L660)
creates its own contributions through the scoped instantiation service.

Minecode's [extension-host adapter](../src/vs/workbench/api/browser/extensionHostAdapter.zig#L196)
owns one completion session and one optional addon. It
[creates](../src/vs/workbench/api/browser/extensionHostAdapter.zig#L823) and
[disposes](../src/vs/workbench/api/browser/extensionHostAdapter.zig#L919)
them with the adapter. [TerminalSuggestAddon](../src/vs/workbench/contrib/terminalContrib/suggest/browser/terminalSuggestAddon.zig#L23)
stores a terminal ID, line and request state. Switching terminals shares this
state, and terminal close and adapter teardown are different events. Port
the terminal contribution registry and per-instance lifecycle. Retain the
extension adapter as the provider bridge. Verify two simultaneous terminals,
closure during a request and late provider replies. These scenarios still
need runtime verification.

### 6. Source placement can obscure the active owner

* [FileEditorInput](../src/vs/workbench/contrib/files/browser/editors/fileEditorInput.zig)
  has the expected upstream path, but no direct production importer in the
  scanned graph. [EditorService](../src/vs/workbench/services/editor/browser/editorService.zig#L10),
  [editorPane](../src/vs/workbench/browser/parts/editor/editorPane.zig#L23)
  and the [terminal serializer](../src/vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig#L17)
  use `common/editor/fileEditorInput.zig`.
  Consolidate the runtime implementation at the upstream owner, preserving
  shared documents, dirty state, backup restoration and serialization.
* All 14 local Markdown files lack an exact path match under the upstream
  workbench contribution. [Link updates](../src/extensions/markdown-language-features/src/languageFeatures/linkUpdater.zig)
  and [scroll synchronization](../src/extensions/markdown-language-features/preview-src/scroll-sync.zig)
  trace back to the [built-in extension](../vscode/extensions/markdown-language-features).
  Separate extension policy, workbench integration and terminal rendering.
* The remaining seven files without a direct production importer include
  four Search type re-exports, two terminal modules selected by
  [build.zig](../build.zig#L634) and
  [smartSnippetInserter](../src/vs/workbench/contrib/preferences/common/smartSnippetInserter.zig)
  imported by the [workbench tests](../src/workbench_tests.zig#L185).
  An empty import list alone is insufficient evidence to delete a file.

## Original directory review

The table covers **every local directory**. The Files column counts local
production Zig files. WB, Editor and Services count the pinned workbench registrations,
ordinary code-editor registrations and `registerSingleton` calls respectively.
A dash identifies a Minecode-only directory. The services column measures
upstream registration sites, including environment variants. A service
contract, action, view descriptor or pane factory has its own owner and
cannot satisfy a workbench lifecycle registration by itself.

| Directory | Files | WB | Editor | Services | Current owner and gap |
| --- | ---: | ---: | ---: | ---: | --- |
| [accessibility](../src/vs/workbench/contrib/accessibility) | 4 | 10 | 0 | 2 | The window owns `AccessibleViewService`. Shared code registers help implementations and actions. Help, dimming, signals and status have separate upstream contributions. |
| [authentication](../src/vs/workbench/contrib/authentication) | 2 | 2 | 0 | 0 | The extension feature table describes providers and `mainThreadAuthentication` uses account actions. The authentication and usage listeners have separate upstream owners. |
| [bulkEdit](../src/vs/workbench/contrib/bulkEdit) | 8 | 1 | 0 | 1 | The window supplies the service and constructs the preview pane and handler together. Move the handler to BlockRestore. |
| [codeEditor](../src/vs/workbench/contrib/codeEditor) | 9 | 9 | 9 | 0 | Shared actions and two diff descriptors coexist with manual editor attachment. The outline creator and word wrap tracker have separate workbench phases. |
| [customEditor](../src/vs/workbench/contrib/customEditor) | 1 | 2 | 0 | 1 | `extensionPoint` supplies feature metadata. Editor resolution, working-copy handling and the delayed custom editor service are distinct upstream contracts. |
| [debug](../src/vs/workbench/contrib/debug) | 5 | 12 | 3 | 3 | Debug service, session and REPL code back the registered container. The upstream status, progress, lifecycle and per-editor controllers need independent registration. |
| [extensions](../src/vs/workbench/contrib/extensions) | 14 | 20 | 0 | 4 | The shared registry contains the container and views. The window supplies the editor factory and workbench service. View registration alone cannot start activation, dependency or enablement listeners. Keep the intentional [Open VSX provider](extension-gallery-plan.md). |
| [files](../src/vs/workbench/contrib/files) | 12 | 7 | 0 | 1 | The Explorer container and views use shared registries. The watcher belongs to the window. File input has two implementations. Save errors, dirty indicators and working copies need their own owners. |
| [git](../src/vs/workbench/contrib/git) | 2 | 0 | 0 | 1 | The built-in Git extension imports workbench Git types. The [delayed IGitService registration](../vscode/src/vs/workbench/contrib/git/browser/git.contributions.ts#L10) has no corresponding production `GitService.init` call in the scan. |
| [hints](../src/vs/workbench/contrib/hints) | 1 | – | – | – | [Focus hints](../src/vs/workbench/contrib/hints/browser/focusHints.zig) are a local input feature used by the terminal app and window. Track this separately from upstream workbench coverage. |
| [languageStatus](../src/vs/workbench/contrib/languageStatus) | 1 | 1 | 0 | 0 | The service is registered, but the status contribution starts in native service setup. Its independent trigger is AfterRestored. |
| [localization](../src/vs/workbench/contrib/localization) | 1 | 2 | 0 | 0 | The manifest feature table describes localizations. VS Code has distinct web and native activation paths. |
| `markdown` | 14 | 0 | 0 | 0 | The preview adapter connects the workbench and built-in extension. Portable preview and language-feature modules are mixed with terminal rendering here. |
| [markers](../src/vs/workbench/contrib/markers) | 5 | 4 | 0 | 0 | Shared configuration and Problems container registration exist. The window builds status entries and connects markers. Activity, decorations and status have separate upstream owners. |
| [mediaPreview](../src/vs/workbench/contrib/mediaPreview) | 10 | 4 | 0 | 0 | The window registers an image pane and uses local image decoding. The editor resolver, migration, active image key and status are separate upstream contributions. |
| [mergeEditor](../src/vs/workbench/contrib/mergeEditor) | 9 | 2 | 0 | 0 | [The app](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/app.zig#L734) owns the CLI merge session, result editor connection and [key routing](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/app.zig#L1454). Open handling and resolution belong to editor contributions. |
| [multiDiffEditor](../src/vs/workbench/contrib/multiDiffEditor) | 12 | 2 | 0 | 1 | Pane and accessibility descriptors exist. Shell setup creates the SCM source resolver. The editor resolver and the source resolver each have a startup owner. |
| [notebook](../src/vs/workbench/contrib/notebook) | 1 | 25 | 1 | 16 | Only the notebook and renderer feature tables are present. The upstream notebook editor, providers, execution and lifecycle are separate. The generic notebook registration helper is excluded from Editor. |
| [outline](../src/vs/workbench/contrib/outline) | 4 | 0 | 0 | 0 | Shared registration adds the Outline view. The window owns the pane. The symbol creator belongs to `codeEditor` and runs Eventually upstream. |
| [output](../src/vs/workbench/contrib/output) | 4 | 1 | 0 | 1 | The window owns `OutputService`. Shared code registers the panel and actions. The upstream `OutputContribution` is a separate owner. |
| [preferences](../src/vs/workbench/contrib/preferences) | 16 | 4 | 2 | 1 | The window registers the settings editor factory. Manual attachment creates the settings renderer. Upstream preferences actions, title, keyboard layout and editor controllers have separate triggers. |
| [quickaccess](../src/vs/workbench/contrib/quickaccess) | 2 | 0 | 0 | 0 | [QuickAccessService](../src/vs/workbench/contrib/quickaccess/browser/quickAccess.zig#L265) constructs and registers providers alongside the picker. Separate [provider declarations](../vscode/src/vs/workbench/contrib/quickaccess/browser/quickAccess.contribution.ts#L23) from picker and host lifetimes. |
| [remote](../src/vs/workbench/contrib/remote) | 1 | 18 | 0 | 0 | The window [builds TunnelView](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2371) for port actions. Restoration, forwarding, connection and remote status listeners are separate upstream workbench contributions. |
| [scm](../src/vs/workbench/contrib/scm) | 16 | 5 | 1 | 4 | Quick Diff uses the workbench registry, while its editor controller is borrowed. The active repository controller starts and stops with provider views. Services and provider registration have separate lifetimes. |
| [search](../src/vs/workbench/contrib/search) | 25 | 2 | 0 | 4 | Shared code registers Search and its actions. `searchViewTerminal` adapts the view. Model types are grouped in `searchTreeCommon`. Replace preview and chat context have distinct registrations. |
| [searchEditor](../src/vs/workbench/contrib/searchEditor) | 5 | 2 | 0 | 0 | [registerPane](../src/vs/workbench/contrib/searchEditor/browser/searchEditor.contribution.zig#L26) supplies editor creation. Editor resolution and working-copy handling need independent contributions. |
| [snippets](../src/vs/workbench/contrib/snippets) | 1 | 1 | 1 | 1 | The window [creates the completion provider](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L867) and [registers it](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L4191) with language features. Upstream separates the snippets service, code actions and eager Tab completion controller. |
| [tasks](../src/vs/workbench/contrib/tasks) | 9 | 5 | 0 | 2 | The window and task service select folder-open tasks independently. The task status listener misses initialization. Upstream registration and restart participation are separate. |
| [terminal](../src/vs/workbench/contrib/terminal) | 23 | 5 | 0 | 14 | The panel descriptor and actions use shared registration. The window [lazily constructs the service](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L3543) and links native PTY support. Keep PTY and VT adapters separate from backend selection, services and restart handling. |
| [terminalContrib](../src/vs/workbench/contrib/terminalContrib) | 2 | 8 | 0 | 6 | The adapter owns one completion session and addon. The per-terminal suggest registration is separate from the eight workbench sites for other terminal features. |
| [testing](../src/vs/workbench/contrib/testing) | 16 | 5 | 3 | 9 | [TestingContribution](../src/vs/workbench/contrib/testing/browser/testing.contribution.zig#L47) groups the explorer, results and subscriptions. The [window creates it](https://github.com/chendesheng/minecode/blob/b8b0b5baa4266fb513787557289a172663e56b4c/src/tui/workbenchWindow.zig#L2004). Output peek, progress, content and editor decorations have distinct upstream lifetimes. |
| [themes](../src/vs/workbench/contrib/themes) | 1 | 0 | 0 | 0 | Theme action descriptors enter shared action registration through native bindings. Keep the theme service and the action's temporary picker state separate. |
| [vim](../src/vs/workbench/contrib/vim) | 1 | – | – | – | [List navigation defaults](../src/vs/workbench/contrib/vim/browser/vimListKeybindings.zig) enter desktop keybindings. These are an intentional VSCodeVim-style addition outside core VS Code. |
| [webviewPanel](../src/vs/workbench/contrib/webviewPanel) | 1 | 1 | 0 | 1 | Markdown consumes `WebviewInput`. Upstream [registers panel startup, serialization and the service](../vscode/src/vs/workbench/contrib/webviewPanel/browser/webviewPanel.contribution.ts#L77) separately. |
| [workspace](../src/vs/workbench/contrib/workspace) | 1 | 4 | 0 | 0 | The extension API owns resource trust dialogs. The workbench request handler, context keys, UX and telemetry have separate upstream registrations. |
| **Total** | **239** | **164** | **20** | **73** | |

## Original port order and verification

1. Complete the shared registry contract first. Port the
   [upstream registry cases](../vscode/src/vs/workbench/test/browser/contributions.test.ts#L76)
   for lookup before startup, lazy identity, failed constructors, phases
   already reached, phases reached later and editor panes created before
   or after startup. Verify idle budgeting, Restored before Eventually,
   failure isolation, late registration and shutdown with pending callbacks.
2. Register task status at Restored and verify it observes task changes.
   Move automatic tasks to a single Eventually contribution with the service
   and event prerequisites described above. Then transfer watcher and tracker
   ownership to registered factories. Keep native file watching, focus
   delivery and timers as host capabilities. Extend the existing
   [watcher](../src/tui/workbench.test.zig#L6797),
   [startup](../src/tui/workbench.test.zig#L13156),
   [word wrap](../src/tui/workbench.test.zig#L19640) and
   [Quick Diff](../src/tui/workbench.test.zig#L21287) cases to assert
   one active owner across replacement and zero live listeners on shutdown.
3. Migrate the concrete owners in finding 3 by phase. Retain shared
   [configuration, view, menu and action registration](../src/vs/workbench/workbench.common.main.zig).
   Verify the service collection supplies dependencies before creation and
   remains alive through disposal. Cover shutdown before restore as well as
   fully restored windows.
4. Migrate editor and terminal descriptors through their own registries.
   Consolidate file input and move extension-owned Markdown code with its
   callers and tests. Keep each ownership transfer independently testable.

## How the snapshot was checked

The upstream count uses TypeScript call expressions, excluding commented
code, paths containing a `test` directory and `*.test.ts`. It includes 125
legacy calls and 295 calls to the newer API. In shared directories there
are 73 legacy calls and 91 newer ones. The same scan counted 73 singleton
registration sites and 20 ordinary editor registrations in those directories.
The review follows selected service, editor, view and command paths to
explain ownership. It does not establish parity for every command, option,
provider, platform variant or individual method.

The local scan uses Git-tracked files under `src`. It excludes test
directories, `*.test.zig`, `tests.zig` and `*_tests.zig` from production
imports. It resolves literal relative `@import("…zig")` paths, counts
distinct importing files and records cross-directory call sites. Compile-time
imports, module names, build roots and re-exports make this a static dependency
map. It cannot establish runtime reachability or lifetime on its own.

Of 239 files, 200 match a TypeScript path and seven match the `*_css.zig`
convention. The remaining 32 include relocated portable code, terminal
adapters and local additions. The graph has no direct production imports
from these contributions into `src/tui`. In the reverse direction, 83 files
have a direct importer in `src/tui` and 18 have only TUI importers. Those
edges guided the review of constructors, callbacks and cleanup. An adapter
can legitimately import a portable feature to supply a host capability.
