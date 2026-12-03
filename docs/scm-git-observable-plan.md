# SCM and Git observable adoption plan

**Status:** implemented on `git-observable-plan`, rebased onto `origin/main`
`15ad8233`; see [Implementation record](#11-implementation-record).
**Date:** 2026-12-03
**Upstream:** VS Code 1.147.0, `vscode/` pinned at `e31c2e52f563620846caab877103f630ea361b9c`
**Predecessor:** [VS Code observable library port plan](vscode-observable-port-plan.md)

The observable library and the merge editor migration are complete; the
predecessor plan deferred the Git and Source Control adoption to separate work.
This document is that follow-up. It is a state-ownership migration: no new
user-facing feature is added, and the terminal views, commands and events keep
their behavior. Quick Diff remains on its upstream-shaped event path; the
observable parts of its controller have no terminal consumer (see the
implementation record).

## 1. Goal

Make the already-ported Git and Source Control features consume the ported
observable graph where the pinned upstream does. Replace the current
plain-field plus manual-recomputation shortcuts with the upstream owners,
transactions and derived values, using
[`mergeEditorModel.zig`](../src/vs/workbench/contrib/mergeEditor/browser/model/mergeEditorModel.zig)
and
[`textModelDiffs.zig`](../src/vs/workbench/contrib/mergeEditor/browser/model/textModelDiffs.zig)
as the proven Zig consumer pattern.

Success criteria:

- `IGitRepository.state` is the upstream observable, updated with structural
  equality. A status completion publishes the repository state and the SCM
  provider projections from one window task and one transaction.
- SCM provider properties that the port implements and that are `IObservable`
  upstream are observables in both provider adapters (the native Git
  repository and `MainThreadSCM`), and the workbench derives the badge, status
  bar, context keys and Graph availability from them. `actionButton`,
  `artifactProvider` and `commitTemplate` are not produced by the port yet and
  remain documented gaps rather than being faked.
- `SCMViewService.activeRepository` is the upstream derived graph
  (`observableFromEventOpts`, `derivedObservableWithCache`,
  `latestChangedValue`, `derivedOpts`), not a manually updated field plus an
  event.
- No render-time scans, polling ticks, revision counters or parallel state
  caches are introduced. Reactions own their subscriptions and dispose them
  with their owner.
- Existing SCM/Git behavior and `src/tui/workbench.test.zig` integration tests
  keep passing; upstream observable tests are ported or explicitly adapted.

## 2. Scope

### 2.1 In scope

- The Git workbench service and repository state
  ([`contrib/git`](../vscode/src/vs/workbench/contrib/git)).
- The SCM service, provider, view service, history provider, activity
  controller, Changes view and Graph view
  ([`contrib/scm`](../vscode/src/vs/workbench/contrib/scm)).
- The extension-host SCM bridge
  ([`mainThreadSCM.zig`](../src/vs/workbench/api/browser/mainThreadSCM.zig)),
  which is a second `ISCMProvider` implementation and therefore must publish
  the same contract.
- The SCM multi-diff source resolver and the Quick Diff controller where they
  consume the migrated state.
- The platform `observableConfigValue` utility used by those features.

### 2.2 Non-goals

- Rewriting the portable observable library. Its facade already exports every
  upstream API this plan needs.
- Moving observable state into the Git extension's status/operation logic.
  Upstream `extensions/git/src` is event-based. The native terminal
  `Repository` is the replacement for both the extension-facing SCM API and
  the workbench `MainThreadSCMProvider`, so it does own and publish the
  provider observables; see §10.
- Porting features that do not exist in the terminal: the SCM Repositories
  view, working sets, artifacts, the repository picker, multi-line commit
  input, input validation/history and the browser title service. Their
  observables stay unported until the owning feature is.
- The diff editor and the multi-diff editor migrations. They are separate,
  large observable adoptions; see §8.
- Converting resource groups/resources, input events, focus events or visible
  repository events to observables. Upstream keeps those as events.

## 3. Current state

The observable library is ported under
[`src/vs/base/common/observable.zig`](../src/vs/base/common/observable.zig)
and `observableInternal/`, with upstream tests for the core, transactions,
`runOnChange`, promises, debounce/throttle and the debugger RPC. The merge
editor model is the only production consumer: `TextModelDiffs` publishes its
state and diff observables, `MergeEditorModel` derives mappings, per-range
state and conflict counters, and the model disposes reactions before the
observables they reference. The merge editor view itself is still unported,
but its model is the reference for ownership.

The Git/SCM tree still uses the pre-observable shortcuts:

| Area | Upstream observable surface | Port today |
| --- | --- | --- |
| Git repository state | `IGitRepository.state: ISettableObservable<GitRepositoryState>` with `structuralEquals` ([upstream](../vscode/src/vs/workbench/contrib/git/browser/gitService.ts)) | Plain `state` value plus a `changeEvent` emitter; the Git tests are its only consumers ([port](../src/vs/workbench/contrib/git/browser/gitService.zig)) |
| SCM provider | `count`, `contextValue`, `activeRepositoryName`, `commitTemplate`, `artifactProvider`, `historyProvider`, `actionButton`, `statusBarCommands` observables ([upstream](../vscode/src/vs/workbench/contrib/scm/common/scm.ts), populated by [MainThreadSCMProvider](../vscode/src/vs/workbench/api/browser/mainThreadSCM.ts)) | Only `count`, `contextValue`, `activeRepositoryName` and `statusBarCommands` exist, as plain fields (the native provider never produces `activeRepositoryName`); the native provider also has a plain `history_provider` pointer. `commitTemplate`, `actionButton` and `artifactProvider` are not produced; there is a generic `on_did_change` event ([port](../src/vs/workbench/contrib/scm/common/scm.zig), [bridge](../src/vs/workbench/api/browser/mainThreadSCM.zig)) |
| SCM history provider | `historyItemRef`, `historyItemRemoteRef`, `historyItemBaseRef`, `historyItemRefChanges` observables ([upstream](../vscode/src/vs/workbench/contrib/scm/common/history.ts)) | Plain refs plus a delta emitter. The native Git provider implements the portable history provider; the extension bridge only caches raw history JSON and has no history-provider adapter ([port](../src/vs/workbench/contrib/scm/common/history.zig), [native provider](../src/extensions/git/src/historyProvider.zig), [bridge](../src/vs/workbench/api/browser/mainThreadSCM.zig)) |
| SCM view service | `activeRepository` derived from focus, active editor and a pinned observable; config observables; `didFinishLoadingRepositories` ([upstream](../vscode/src/vs/workbench/contrib/scm/browser/scmViewService.ts)) | `latest_repository`, `focused_repository`, `pinned_repository` and `active_repository` fields recomputed in `updateActiveRepository`, then a change event ([port](../src/vs/workbench/contrib/scm/browser/scmViewService.zig)) |
| Activity/status/context keys | Derived visible repositories, history ref name, count badge, status bar and context-key autoruns ([upstream](../vscode/src/vs/workbench/contrib/scm/browser/activity.ts)) | Full recomputation on resource/active/repository/config events ([port](../src/vs/workbench/contrib/scm/browser/activity.zig)) |
| Changes view and graph | Config observables and `runOnChange`/`autorun` in the view models ([upstream](../vscode/src/vs/workbench/contrib/scm/browser/scmViewPane.ts), [graph](../vscode/src/vs/workbench/contrib/scm/browser/scmHistoryViewPane.ts)) | Views receive pushed state through `SCMContribution.applyProviderState`; the Graph reloads through a host callback ([port](../src/vs/workbench/contrib/scm/browser/scm.contribution.zig), [graph pane](../src/vs/workbench/contrib/scm/browser/scmHistoryViewPane.zig)) |
| Multi-diff resolver | History-item source waits for `repository.provider.historyProvider`; the group source uses event-backed resource observables ([upstream](../vscode/src/vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.ts)) | History-item source resolves once on the generic provider-change event; the group source is already live through repository/resource events ([port](../src/vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig)) |
| SCM service | `runOnChange(provider.historyProvider)` maintains `scm.historyProviderCount`; `scm.providerCount` on add/remove ([upstream](../vscode/src/vs/workbench/contrib/scm/common/scmService.ts)) | Counts and context keys are not ported ([port](../src/vs/workbench/contrib/scm/common/scmService.zig)) |

Several file headers still describe the pre-observable shortcuts:
[`scm.zig`](../src/vs/workbench/contrib/scm/common/scm.zig) and
[`gitService.zig`](../src/vs/workbench/contrib/git/common/gitService.zig) say
the observable system is not ported, while
[`scmViewService.zig`](../src/vs/workbench/contrib/scm/browser/scmViewService.zig),
[`activity.zig`](../src/vs/workbench/contrib/scm/browser/activity.zig) and
[`history.zig`](../src/vs/workbench/contrib/scm/common/history.zig) say events
replace upstream observables. Those comments are updated as each owner
migrates; they are not a design constraint.

## 4. Upstream model

### 4.1 Git repository state

[`GitRepository`](../vscode/src/vs/workbench/contrib/git/browser/gitService.ts)
creates `state` with `observableValueOpts({ owner: this, equalsFn:
structuralEquals }, initialState)`, and `updateState` calls `set(state,
undefined)`. There is no separate change event. `mainThreadGitExtensionService`
uses `waitForState(repository.state, state => state.HEAD !== undefined)` when a
repository is opened. Consumers either read the observable in a reaction or
call `.get()` in imperative code.

The Git extension remains event-based: `Repository.status()` builds the
resource groups, updates the source-control count and commit template, then
fires `onDidChangeStatus`. The workbench `MainThreadGitExtensionService` turns
that report into `updateState`; `MainThreadSCMProvider` turns the SCM API
updates into provider observables. The terminal has no Git extension-host
actor (the generic `MainThreadSCM` bridge exists only for extension SCM
providers), so the native
[`Repository`](../src/extensions/git/src/repository.zig) performs both roles:
it must publish `GitRepositoryState` and the same provider observables that
`MainThreadSCMProvider` publishes.

### 4.2 SCM provider observables

`MainThreadSCMProvider` owns one `ObservableValue` per upstream provider
observable. `$updateSourceControl(features)` merges the feature patch and sets
only the fields present in it:

- `commitTemplate` and `actionButton` first,
- `contextValue`, `activeRepositoryName`, `count`, `statusBarCommands`,
- `quickDiff`/secondary and `artifactProvider`/`historyProvider` lifecycle.

The native terminal provider already computes `count`, status-bar commands and
the branch/action-button projection in `rebuild`; it keeps doing so, but stores
the results in observables and publishes them in the same transaction as the
state. The upstream `commitTemplate` producer (`getInputTemplate`) is not
ported; the port updates the input placeholder directly, so `commitTemplate`
stays a documented gap for now.

The generic provider `on_did_change` event in the port is a terminal
projection, not upstream API. Per-property observables replace it where
upstream has an observable. It remains only for terminal-only projection fields
(`detail`, input visibility/placeholder, the terminal action-button
projection) until those are folded into the portable contract.

### 4.3 SCM view service

`SCMViewService` derives the active repository from the upstream inputs:

- `_focusedRepositoryObs`: `observableFromEventOpts` over
  `onDidFocusRepository`, always unequal so every focus event is delivered.
- `_activeEditorObs` and `_activeEditorRepositoryObs`: event-backed active
  editor, then a cached derived repository. Upstream returns
  `Object.create(repository)` so returning to the same repository still counts
  as a change for the next input.
- `_activeRepositoryPinnedObs`: a settable observable.
- `_activeRepositoryObs = latestChangedValue([activeEditorRepository,
  focusedRepository])`, and `activeRepository = derivedOpts` with equality on
  repository id plus `pinned`.

Focus, pin and editor changes only write their own input. Selection mode and
configuration are `observableConfigValue`s; `runOnChange(selectionModeConfig)`
adjusts the visible set; an `autorun` writes the selection-mode context key.
`onDidChangeRepositories`, `onDidChangeVisibleRepositories` and
`onDidFocusRepository` remain events. `didFinishLoadingRepositories` is an
observable used by the Repositories view, which is not ported here.

### 4.4 Activity, status bar and context keys

`SCMActiveRepositoryController` derives the visible repositories from the view
service and service events, derives the active history ref name from
`activeRepository -> historyProvider -> historyItemRef`, and derives the count
badge from `scm.countBadge`, the active/visible repositories and each
provider's `count` observable (falling back to the resource count). Three
autoruns publish the activity badge, the status-bar entries and the
`scmActiveRepositoryName`/`scmActiveRepositoryBranchName` context keys. The
terminal activity service replaces a badge by id, so the badge autorun keeps a
stable id and removes it at zero; the status entry uses its existing
`EntryAccessor.update`/`dispose` lifetime, and context keys are plain setters.

The terminal has no title service, so title variables are not ported. The
status bar currently uses one terminal status entry; that remains a documented
terminal projection until the multi-entry status-bar contract is needed.

### 4.5 History provider and graph

The history provider exposes the current, remote and base refs plus the ref
delta as observables. The Graph pane derives the selected repository from the
view service (active repository, then the first repository), resolves the
history provider, and uses `runOnChange` for ref changes, incoming/outgoing
config, filters and view mode. Loading-more and outdated state are
`ObservableValue`s read by the row painter, not one-shot callbacks. The Graph
does not get pushed a provider or a "refs changed" callback by the workbench
contribution.

### 4.6 What stays event-based

`onDidAddRepository`/`onDidRemoveRepository`, visible-repository changes,
resource-group and resource changes, SCM input changes, focus changes, Quick
Diff model changes and the Git status timer keep their event contracts. The
observable migration must not duplicate those events as observable signals
unless an upstream observable already exists for the same transition.

## 5. Zig adaptation rules

### 5.1 Interfaces expose handles, owners hold values

Add observable handles to the portable interfaces:

```zig
pub const ISCMProvider = struct {
    // ...
    // Observable properties the port already produces.
    count: ?Observable(?usize) = null,
    context_value: Observable(?[]const u8),
    active_repository_name: Observable(?[]const u8),
    status_bar_commands: Observable([]const Command),
    history_provider: Observable(?*ISCMHistoryProvider),
    // Add commit_template/action_button/artifact_provider handles when their
    // producers are ported; do not add an observable without an owner.
};
```

The concrete provider owns the `ObservableValue` and returns
`value.observable()`. Optional handles represent "provider does not supply this
property" without inventing a sentinel observable. Every implementation
(`Repository` in `extensions/git/src/repository.zig` and `Provider` in
`mainThreadSCM.zig`) updates them; every consumer reads them through an
`IReader` or via `.get()` in imperative code.

Interfaces that currently carry plain data change at compile time. Migrate the
adapter and its consumers together; do not keep both a plain field and an
observable with independent update paths. A temporary accessor may read the
observable, but the plain field is removed in the same change.

### 5.2 Value ownership and generations

Zig observables own their `T`; JavaScript relies on garbage collection.
`ObservableValue` has a `dispose_value` callback, and `observableFromEvent`
disposes the previous value before notifying. Feature code must therefore
distinguish borrowed from owned values.

- `GitRepositoryState` is large and published atomically. Store a pointer to a
  heap `StateSlot` whose arena owns every string in the state. The observable's
  equality dereferences both slots and compares
  `GitRepositoryState.eql`. When a value is replaced, the disposer appends the
  old slot to the repository's retired list instead of freeing it immediately;
  the next publication (or `destroy`) frees it. This is the merge editor
  generation pattern: reactions from the replacing transaction have detached
  before the slot is reclaimed.
- Provider metadata is small and per-field. `count`, `contextValue`,
  `activeRepositoryName`, status-bar commands and history refs each own their
  strings/arrays; the `dispose_value` callback frees them when the field is
  replaced or the provider is destroyed. (`commitTemplate` joins this list if
  its producer is ported.) Do not point these values into the
  `mainThreadSCM` features arena unless the arena is retained for the same
  lifetime.
- Slice values need content equality, not the default `strictEquals` (which
  compares a slice's pointer and length). Use `std.mem.eql` for strings and a
  structural comparer for command/ref arrays; the native history provider's
  existing `refsEqual` helper is the starting point. Otherwise an update that
  allocates equal strings re-notifies every observer and defeats upstream's
  equal-value suppression.
- Equality suppression happens before the observable takes ownership. When a
  new string/array is equal to the current value, `set` returns without
  calling `dispose_value`; the caller still owns and must free the newly built
  value. Build-provider-fields helpers should return an owned value and the
  publication helper frees it when the set is suppressed.
- Borrowed pointer values have an external owner. `historyProvider` is owned by
  the SCM provider (as today) and repositories are owned by the SCM service;
  their observables do not dispose the pointee. Clear or replace the
  observable before the owner destroys the object, and make sure no queued
  reaction can run against the destroyed object.
- Config observables use owned copies for string values or typed enums/booleans
  instead of returning a slice borrowed from configuration storage.
- `ObservableValue` values that contain pointers must never outlive the owner
  of the pointee. A derived value that caches such a value must either clone it
  or be destroyed before its source's owner.
- Destroy order is reactions, then derived values, then source observables,
  then the owning service's arena/storage. The merge editor's `deinit` and the
  provider/`SCMContribution` teardown are the template.

### 5.3 Transactions and publication order

A Git status completion must expose one consistent snapshot:

1. The status worker returns on the window queue; the window task owns the
   result.
2. Open one transaction. Set `GitRepository.state`; an untracked `.get()` in
   the same window task sees the new value, while reactions wait for the
   commit.
3. Rebuild the resource groups from the new state. This is ordinary memory
   work, not an observable publication, and it must not fire events yet.
4. Set the provider observables (`count`, `statusBarCommands`,
   `activeRepositoryName`, `historyProvider`/refs as applicable) in the same
   transaction.
5. Close the transaction, then fire resource-group/resource change events and
   `onDidRunGitStatus`. A reaction therefore sees the new state and the new
   projections together, and an event subscriber sees the committed graph.
6. `SCMViewService`, `activity` and the Graph pane react through their own
   reactions; the native provider does not call `view.refresh()`.

`transaction(...)` always creates a transaction, so it does not join an active
one; `globalTransaction(...)` does. Give `GitRepository.updateState` an
optional `?ITransaction` (or an internal `publishState(tx)` used by
`publishStatus`) so the state set and the provider projections share one
commit. Direct callers may pass `null` and get their own transaction. Do not
use a module-global transaction handle to fake nesting.

### 5.4 Reader discipline

- Reactions use `reader.read(T, observable)`. Imperative code (status job,
  command handlers, view layout) uses `.get()`.
- Never store an `IReader`, an `ITransaction` or a borrowed observable value
  outside the callback that received it.
- Never touch the observable graph on a worker thread. `windowDispatch`
  delivers worker results to the window, which publishes them.
- Use `autorun` for persistent state and one-shot side effects that must also
  run for the current value (badge, status bar, context keys, Graph provider
  selection). `runOnChange` only invokes its callback after a change; it skips
  the initial value, so a consumer that needs the current value must read it
  once or use an `autorun`. Use `autorunWithStore`/`reader.store` for per-run
  disposables.

### 5.5 Host boundary

`src/vs/` must not import `src/tui/`. The TUI currently reacts to
`onActiveScmRepositoryChanged` in
[`workbenchWindow.zig`](../src/tui/workbenchWindow.zig) and to a
`history_refs_changed` host callback. After the migration:

- `SCMContribution` registers an `autorun(activeRepository)` (immediate and on
  change) and updates the graph and view state, then calls an optional host
  callback for the terminal active-repository integration. The callback is a
  narrow host capability, not a service locator.
- The Graph pane subscribes to the history provider observables itself; the
  `history_refs_changed` host callback and `Host.history_refs_changed` are
  removed.
- If a terminal repaint still needs an event, the contribution or view
  exposes a port-only change signal derived from the observable. It is
  documented as a host adapter, not added to the portable `ISCMViewService`
  contract.

### 5.6 Configuration observables

Port [`platformObservableUtils.ts`](../vscode/src/vs/platform/observable/common/platformObservableUtils.ts)
as the new `src/vs/platform/observable/common/platformObservableUtils.zig`:

- `observableConfigValue` uses `observableFromEventOpts`,
  `configurationService.onDidChangeConfiguration` and
  `affectsConfiguration(key)` for the getter and filtering. Because the Zig
  configuration service returns JSON values, provide typed variants for
  `bool`, integer and enum settings. Prefer those typed values; the SCM
  settings in scope are enums/booleans. A string-valued observable needs an
  owned value whose suppressed-equality duplicate is still freed, so do not
  add one unless a consumer needs it.
- Add `bindContextKey` only when a context key needs an observable-driven
  writer; otherwise `autorun` plus `IContextKey.set` is enough.
- Configuration changes must not require a `setConfiguration` push. The
  existing `SCMContribution.setConfiguration`/Graph `setConfig` path becomes
  unnecessary for the settings that migrate.

## 6. Migration phases

Each phase is independently reviewable and leaves the tree building and
behaving as before. Suggested commits follow the repository's Conventional
Commits style (`refactor(scm): ...`, `test(scm): ...`).

### Phase 0 — configuration observables and prerequisites

Files:

- new `src/vs/platform/observable/common/platformObservableUtils.zig`
- new test under `src/vs/platform/observable/test/common/`, registered in
  `src/tests.zig`
- no feature changes

Work:

- Implement the typed `observableConfigValue` and its disposal behavior.
- Confirm the facade exports used by this plan:
  `ObservableValue`, `observableValueOpts`, `derived`, `derivedOpts`,
  `derivedObservableWithCache`, `latestChangedValue`, `observableFromEvent`,
  `observableFromEventOpts`, `autorun`, `runOnChange`, `waitForState` and
  `transaction`. `DisposableStore` stays in
  [`lifecycle.zig`](../src/vs/base/common/lifecycle.zig) and is imported
  directly.
- Add a unit test that changes a setting, observes a re-run, verifies an
  unrelated key does not re-run, and verifies disposal unsubscribes.

Acceptance: `observableConfigValue(bool)` and enum variants work with the real
`ConfigurationService`; no data is borrowed past a configuration change. String
support stays unimplemented until a consumer needs it for the ownership reason
above.

### Phase 1 — Git repository state

Files:

- [`contrib/git/common/gitService.zig`](../src/vs/workbench/contrib/git/common/gitService.zig)
- [`contrib/git/browser/gitService.zig`](../src/vs/workbench/contrib/git/browser/gitService.zig)
- [`extensions/git/src/repository.zig`](../src/extensions/git/src/repository.zig),
  [`historyProvider.zig`](../src/extensions/git/src/historyProvider.zig),
  [`commands.zig`](../src/extensions/git/src/commands.zig),
  [`model.zig`](../src/extensions/git/src/model.zig)
- [`contrib/git/test/common/gitService.test.zig`](../src/vs/workbench/contrib/git/test/common/gitService.test.zig)

Work:

- Replace `IGitRepository.state()` plus `changeEvent()` with a state
  observable and `updateState`. `updateState` deep-copies the incoming state
  into a new `StateSlot`, publishes it in the supplied transaction (or its
  own transaction when none is supplied), and retires the old slot. A
  structurally equal state is a no-op, matching upstream `structuralEquals`.
- Update every `stateRef()` caller. Imperative code (status, commands,
  history refs, submodule checks) uses `.get()`; reactions use
  `reader.read(...)`.
- Remove the now-unused `change` emitter from `GitRepository` and the
  interface after confirming there is no subscriber. Port the state test to
  read through the observable; keep the equality/no-op assertions.
- Do not change the status timer, worker dispatch, cancellation or the
  resource-group rebuild in this phase. They continue to drive
  `updateState`.

Acceptance: opening/refreshing a repository publishes one state change per
status completion; an equal state does not notify; the TUI Git/SCM integration
tests pass; `zig build test` leak checks do not report the old generation.

### Phase 2 — SCM provider and history contracts

Files:

- [`scm/common/scm.zig`](../src/vs/workbench/contrib/scm/common/scm.zig)
- [`scm/common/history.zig`](../src/vs/workbench/contrib/scm/common/history.zig)
- [`scm/common/scmService.zig`](../src/vs/workbench/contrib/scm/common/scmService.zig)
- [`api/browser/mainThreadSCM.zig`](../src/vs/workbench/api/browser/mainThreadSCM.zig)
- [`extensions/git/src/repository.zig`](../src/extensions/git/src/repository.zig)
- [`extensions/git/src/historyProvider.zig`](../src/extensions/git/src/historyProvider.zig)
- consumers: [`scm.contribution.zig`](../src/vs/workbench/contrib/scm/browser/scm.contribution.zig),
  [`scmViewPane.zig`](../src/vs/workbench/contrib/scm/browser/scmViewPane.zig),
  [`scmHistoryViewPane.zig`](../src/vs/workbench/contrib/scm/browser/scmHistoryViewPane.zig),
  [`scmMultiDiffSourceResolver.zig`](../src/vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig)

Work:

1. Add the observable handles from §5.1 to `ISCMProvider` and
   `ISCMHistoryProvider`. Keep the terminal-only projection fields for now and
   document that they are not upstream API.
2. Native `Repository` owns provider observables. Move the state publication
   into `publishStatus` (or pass its transaction to `updateState`) so the state
   and projections commit together. `rebuild` computes the count, status-bar
   commands and branch action as today; count and the status-bar commands
   become owned observables while the branch-action terminal projection stays
   a plain field for now. `publishStatus` then fires the resource events. Set
   `activeRepositoryName` for worktrees from the active root basename as
   upstream does; non-worktrees leave it undefined and fall back to `name`.
   Do not invent a `commitTemplate` producer: upstream `getInputTemplate` is
   not ported, so that handle stays deferred with a header note.
3. `MainThreadSCM.Provider` owns the same observables. `update` merges the
   feature patch as upstream: only present fields are set. The features JSON
   arena stays for raw metadata; observable values own their strings. The
   bridge currently has no `ISCMHistoryProvider`; port
   `MainThreadSCMHistoryProvider` (ref observables plus the provide/resolve
   RPC methods) if extension SCM history is required, otherwise record
   extension-provider history as a gap and keep the native Git history
   provider as the only observable source for the Graph. Do not invent
   history data from the cached JSON.
4. `GitHistoryProvider` publishes `historyItemRef`,
   `historyItemRemoteRef`, `historyItemBaseRef` and
   `historyItemRefChanges` observables. Fix the ordering while migrating: the
   current port fires the delta before `setCurrentRefs`, so delta subscribers
   still see the old current ref; upstream publishes the current refs first.
   Publish the refs and the delta in one transaction so a subscriber observes
   the new refs, and keep the delta arrays alive for the reaction lifetime.
   The ref observables own their values; `historyItemRefChanges` owns its
   cloned delta arrays until the next delta is published.
5. Bind `scm.providerCount`/`scm.historyProviderCount` where upstream does.
   The terminal `SCMService` is constructed before the lazy context-key
   service exists, so do not add a constructor argument that is unavailable at
   init. Either pass a lazy context-key accessor (the host's existing
   `ensureContextKeys` path) into `SCMContribution` and bind once when it
   becomes available, or defer these two keys with the unported Repositories
   view and use `runOnChange(provider.historyProvider)` for the history count
   once the accessor exists, setting the current count once when the key is
   bound. Test the construction order.
6. Replace `SCMContribution.applyProviderState` pushes with targeted
   `autorun`/`runOnChange` registrations: history provider to the Graph,
   count/status-bar/active-repository-name to the views and activity, and the
   terminal-only projection event for input/action fields. Bindings that need
   the current value (Graph provider, active repository, host callback) must
   deliver it on their first run; `runOnChange` alone skips it.
7. `ScmMultiDiffSourceResolver` reacts to the history-provider observable
   instead of the generic provider-change event. The terminal resolver's
   `resolve_diff_source` is synchronous, so use an `autorun` that resolves
   immediately and on later provider changes (or call the resolve function
   once before subscribing). Only move the resolver to the asynchronous
   `waitForState` path if its contract becomes asynchronous. Do not spin or
   poll for the provider.

Acceptance: both provider adapters pass the same contract test for the
properties they expose; an extension SCM provider update and a native Git
status update produce the same observable sequence for the shared fields;
history ref changes reach the Graph without the host callback; no generic
provider event is needed for an upstream observable field; opening a Graph or
history multi-diff for an already-existing provider publishes its items without
waiting for a later change.

### Phase 3 — SCM view service derived graph

Files:

- [`scm/common/scm.zig`](../src/vs/workbench/contrib/scm/common/scm.zig)
- [`scm/browser/scmViewService.zig`](../src/vs/workbench/contrib/scm/browser/scmViewService.zig)
- [`scm/browser/scm.contribution.zig`](../src/vs/workbench/contrib/scm/browser/scm.contribution.zig)
- [`api/browser/mainThreadSCM.zig`](../src/vs/workbench/api/browser/mainThreadSCM.zig)
- [`src/tui/workbenchWindow.zig`](../src/tui/workbenchWindow.zig)
- [`src/tui/workbench.test.zig`](../src/tui/workbench.test.zig)

Work:

- Replace the `latest_repository`/`active_repository` fields and
  `updateActiveRepository` with the upstream graph: focus event observable,
  active-editor event observable, cached active-editor repository, pinned
  observable, `latestChangedValue`, and the `derivedOpts` active repository.
  `derivedOpts` takes the `equality` option; compare repository id and
  `pinned`.
- The Zig active-editor repository derivation must force a change when the
  same repository becomes active again, mirroring upstream's
  `Object.create(repository)`. `derivedObservableWithCache` exposes no
  equality option, so wrap the cached value in a generation/token. If a
  separate `derivedOpts` is used instead, its context must retain the last
  repository so an editor that is not a repository keeps the previous value,
  and the comparator must always report a change. Do not rely on pointer
  identity.
- `focus`/`pinActiveRepository` only write their inputs (`onDidFocusRepository`,
  the pinned observable). The service no longer computes the active value
  itself.
- Expose `activeRepository` as an observable on `ISCMViewService`; keep
  `focusedRepository`/`onDidFocusRepository` and the repository events.
- Add the config observables used by ported features (`scm.repositories
  .selectionMode` only if the selection-mode behavior is present; otherwise
  keep it as a documented gap). Do not add configuration fields that have no
  consumer in the terminal.
- The terminal view service has no visible-repository set, repository
  ordering or selection mode (those are separate unported work). Do not
  invent a visible list: the migration keeps "visible" collapsed to every
  non-hidden registered repository, and §7 tests that collapse explicitly.
- Graph availability follows the `scm.historyProviderCount` context key
  (Phase 2) or a derived count reaction. Keep `setViewAvailable("graph", ...)`
  fed from that reaction, not from a manual scan in `applyProviderState`.
- Update `mainThreadSCM` test doubles and the TUI host to the observable
  contract. The host callback is driven by an `autorun(activeRepository)` in
  `SCMContribution` (it runs once immediately); a bare `runOnChange` would
  skip the already-active repository.

Acceptance: the existing TUI precedence test (real editor, focus, pin, remove)
passes with the derived graph; focusing the same repository twice still moves
the "latest changed" precedence as upstream; same-transaction focus/editor
updates resolve deterministically; disposal leaves no observers.

### Phase 4 — activity, status bar and context keys

Files:

- [`scm/browser/activity.zig`](../src/vs/workbench/contrib/scm/browser/activity.zig)
- [`scm/browser/scm.contribution.zig`](../src/vs/workbench/contrib/scm/browser/scm.contribution.zig)
- new test `src/vs/workbench/contrib/scm/test/browser/activity.test.zig`

Work:

- Port the upstream derived graph: the visible-repository observable derives
  from service add/remove events and, for now, means every non-hidden
  registered repository (the terminal has no visible set); active
  history-ref-name derivation; count-badge config observable; count-badge
  repository list and total count.
- Register three autoruns (they run once immediately): activity badge, status
  bar, and the `scmActiveRepositoryName`/`scmActiveRepositoryBranchName`
  context keys. The terminal activity service replaces a badge by id and
  removes it at zero, so the badge autorun keeps a stable id instead of a
  `reader.store` disposable; status entries use their accessor
  `update`/`dispose` lifetime.
- Preserve the terminal status-bar projection (one entry) and the `scm.countBadge`
  values `all`/`focused`/`off`, including the provider-count fallback to the
  resource count.
- Remove the manual configuration listener and the full
  `updateActivityCountBadge`/`updateStatusBar` recomputation.
- Port the upstream `activity.test.ts` case for
  `activeRepositoryName` override to the terminal test path, plus a test that
  a same-value set does not re-publish and that config changes rerun the
  derivation.

Acceptance: the badge and status entry update exactly once per relevant
transaction; context keys reflect `provider.activeRepositoryName` falling back
to `provider.name`; the terminal integration test's `activity.count`
assertions still pass.

### Phase 5 — Graph, multi-diff resolver and Quick Diff controller

Files:

- [`scm/browser/scmHistoryViewPane.zig`](../src/vs/workbench/contrib/scm/browser/scmHistoryViewPane.zig)
- [`scm/browser/scm.contribution.zig`](../src/vs/workbench/contrib/scm/browser/scm.contribution.zig)
- [`multiDiffEditor/browser/scmMultiDiffSourceResolver.zig`](../src/vs/workbench/contrib/multiDiffEditor/browser/scmMultiDiffSourceResolver.zig)
- [`scm/browser/quickDiffDecorator.zig`](../src/vs/workbench/contrib/scm/browser/quickDiffDecorator.zig)

Work:

- Graph: derive the selected repository from the active repository (then the
  first registered repository, since there is no visible list yet); resolve
  the history provider from its observable with an initial run; use
  a `runOnChange` reaction over `historyItemRefChanges`; use `runOnChange` for
  incoming/outgoing config, filter and view-mode; keep `loadingMore`/`outdated`
  as observable values that the row painter reads. Remove the host
  `history_refs_changed` callback and `setProvider` pushes.
- Resolver: react to the history-provider observable for the history-item
  source instead of the generic provider-change event; keep the
  resource/group events for the list source. Because the terminal
  `resolve_diff_source` is synchronous, use an `autorun` that resolves
  immediately (existing provider) and on later provider changes; a bare
  `runOnChange` would skip the common existing-provider case and publish no
  items. Reserve the asynchronous `waitForState` path for a future async
  resolver contract. Resolve live resources with `observableFromEvent` only if
  the terminal multi-diff already refreshes live; otherwise document the
  existing resolve-once behavior as the remaining gap.
- Quick Diff: keep the event-based workbench controller. The terminal has no
  global `quickDiffDecorationCount` context key or provider-visibility menu
  consumer for upstream's `activeEditor`/`quickDiffProviders` observables, so
  adding those observables would be unobserved plumbing. Visible-editor
  attachment and configuration events match upstream's attachment path. The
  per-model debounce and worker replies remain event/deadline driven; upstream
  `quickDiffModel.ts` is also event-based for these triggers. Do not convert it
  to a revision counter. This is recorded as a deviation in the implementation
  record.
- Config: replace the Graph's `setConfig` push and the Changes view's
  `scm.compactFolders` read with `observableConfigValue`; apply the current
  value immediately and use `autorun`/`runOnChange` for later changes. The
  Changes view's tree compression reads the observable in its `updateOptions`
  reaction, matching upstream. Quick Diff configuration stays event-based
  because upstream does.

Acceptance: external ref changes while the graph is scrolled set `outdated`
without a reload; explicit refresh reloads; changing
`scm.graph.showIncomingChanges`/`showOutgoingChanges` re-renders without a
manual `setConfiguration`; Quick Diff decorations detach when the editor
closes; no reaction accesses a destroyed provider.

### Phase 6 — stale shortcuts and documentation

- Remove the plain provider/view-service fields and the events that have no
  remaining consumer.
- Update the file headers that still claim "the observable system is not
  ported".
- Update `docs/design.md` (Observable library / Source Control sections),
  `docs/porting-inventory.md` (the Git/SCM bullet), and `README.md`/
  `docs/usage.md` only if a user-facing behavior changes; this migration keeps
  the terminal behavior.
- Keep the predecessor plan's Git/SCM deferral link current.
- Re-run the parity audit against the pinned facade and record the remaining
  terminal-only projections.

## 7. Tests

### 7.1 Upstream tests to port

- [`mainThreadGitExtensionService.test.ts`](../vscode/src/vs/workbench/api/test/browser/mainThreadGitExtensionService.test.ts)
  covers the extension-host RPC bridge, which is not ported; do not port that
  test on its own. Extend the native
  [`gitService.test.zig`](../src/vs/workbench/contrib/git/test/common/gitService.test.zig)
  with the observable update/equality cases; the bridge-specific wrapper
  lifetime does not apply to the native service.
- [`activity.test.ts`](../vscode/src/vs/workbench/contrib/scm/test/browser/activity.test.ts):
  the `activeRepositoryName` override and clearing case. It requires the
  provider/view-service observables, so it lands in Phase 4.
- Keep the existing `scmHistory.test.ts`, `quickDiff*`, `gitService` and
  `src/tui/workbench.test.zig` cases; adapt only their setup to observables.

### 7.2 New unit and integration cases

- Configuration observable: initial value, affected change, unrelated change,
  disposal, and no borrowed configuration storage after replacement.
- Git state: no-op suppression, publication in one transaction, retired
  generation lifetime, worker completion ordering, state event removal.
- Provider contract, exercised for both adapters on the fields they expose:
  only present feature fields are set; count fallback; equal-content
  strings/commands do not re-notify; history-provider create/dispose where the
  adapter implements history; `historyItemRefChanges` delta; disposal.
- View service: pinned overrides both; focused versus active editor is
  whichever changed last (`latestChangedValue`), including focusing the same
  repository twice and editor switches; editor change to a non-repository
  preserves the last value; same-transaction updates; repository removal
  clears a pinned repository; observer disposal.
- Initial-value delivery: `autorun` runs for an existing provider/active
  repository; `runOnChange` does not. Add a regression for opening a Graph or
  multi-diff source when the provider already exists.
- Activity: badge count for `all`/`focused`/`off`; active repository name
  override; same-value set does not re-publish; status bar command changes;
  context keys.
- Graph: ref delta updates, outdated state, config changes, provider removal.
  A `historyItemRefChanges` subscriber must observe the new current ref, not
  the previous one (the ordering fix from Phase 2).
- Resolver: existing history provider at source creation; history provider
  appearing later; the synchronous resolver publishes items in both cases.
- Quick Diff controller: editor switch and provider-list change dispose the
  previous decorators; visible-editor attachment remains event-based.
- TUI: keep the existing active-repository/badge/Graph assertions in
  `src/tui/workbench.test.zig`; add a case where a status completion updates
  state and provider count before the event-driven view refresh, proving no
  render-time scan is needed.

Use `std.testing.allocator` for leak checks and `std.testing.io` for
deterministic time and dispatch. Do not use a global I/O handle.

### 7.3 Verification commands

For each phase:

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check <changed files>
git diff --check
```

Run the full suite, not only the SCM tests: the interfaces are shared with the
extension-host SCM bridge and the TUI. A plan phase is complete only when the
tree builds and the existing Git/SCM integration tests pass on the phase
commit.

## 8. Other existing features

The same conversion applies to other ported features, but they are not part of
this plan's acceptance:

- **Diff editor.** Upstream
  [`diffEditorViewModel.ts`](../vscode/src/vs/editor/browser/widget/diffEditor/diffEditorViewModel.ts)
  owns `diff`, `isDiffUpToDate`, `unchangedRegions`, moved-text and
  diff-provider observables;
  [`diffEditorOptions.ts`](../vscode/src/vs/editor/browser/widget/diffEditor/diffEditorOptions.ts)
  derives every option, and
  [`diffEditorWidget.ts`](../vscode/src/vs/editor/browser/widget/diffEditor/diffEditorWidget.ts)
  uses `derivedDisposable` for its parts. The terminal port currently uses a
  callback/event view model and explicit recomputation
  ([`diffEditorViewModel.zig`](../src/vs/editor/browser/widget/diffEditor/diffEditorViewModel.zig),
  [`diffEditorOptions.zig`](../src/vs/editor/browser/widget/diffEditor/diffEditorOptions.zig)).
  This is a separate migration; it is larger than SCM and has its own
  verification ledger in [`diff-view-audit.md`](diff-view-audit.md). Do not
  bundle it with the Git/SCM phases.
- **Multi-diff editor.** Upstream
  [`multiDiffEditorViewModel.ts`](../vscode/src/vs/editor/browser/widget/multiDiffEditor/multiDiffEditorViewModel.ts)
  and its widget use observables for the document set, item view models and
  virtualized scroll state. The terminal port replaces them with events and
  explicit batching; migrate after the diff editor.
- **Merge editor.** The model already uses the library. The unported
  three-pane view is a view-port task, not an observable adoption task.
- **Chat, sessions, title/command center and language services.** They have
  upstream observables but are not ported or have no portable consumer in the
  terminal; do not add plumbing for them speculatively.

## 9. Risks and mitigations

| Risk | Mitigation |
| --- | --- |
| Interface churn across two provider adapters, the TUI host and test doubles | Migrate one owner per phase; keep the observable handles optional until all implementations are converted; compile the whole test binary after each phase. |
| Use-after-free of arena-backed state or provider strings | Single-generation `StateSlot` retirement, per-field owned provider values, clone before caching, dispose order tests with `std.testing.allocator`. |
| Reaction/event ordering changes | Transactional publication of state plus projections, then resource events. Add tests that read the new state from an autorun and from an event handler. |
| Duplicate state (plain field plus observable) drifting | Remove the plain field in the same change that migrates its consumer; no dual-write path survives a phase. |
| Render-time recomputation or polling sneaks back in | Views subscribe with `autorun`/`runOnChange`; the host may repaint on the resulting event but never scan models. Keep the existing "no polling" review rule. |
| Borrowed configuration values | Typed config observables with owned strings or enums/booleans; test a config change replacement. |
| Scope creep into multi-repository UI or diff editor | §2.2 and §8: separate plans, separate acceptance. |

## 10. Decisions

- For the native Git path, the terminal `Repository` replaces both the
  extension-facing SCM API and the `MainThreadSCMProvider` adapter role; it
  publishes the provider observables itself. This is why the migration
  touches both `extensions/git` and the SCM bridge. The generic
  `MainThreadSCM` bridge remains for real extension SCM providers.
- Observable state lives in the provider contract layer. The Git extension's
  status, operation and resource-group logic remains event-based; the native
  `Repository` publishes the contract because it hosts that adapter role.
- Terminal-only projections (input visibility/placeholder, branch action,
  detail) may remain plain fields during this plan. They are not presented as
  upstream API, and the generic provider-change event remains only for them.
  `commitTemplate`, `actionButton` and `artifactProvider` stay unported until
  their producers/consumers are.
- The TUI host receives a narrow callback driven by a reaction, not the
  portable services and not a service locator.
- Diff/multi-diff editor migrations are separate plans; the merge editor model
  remains the reference consumer.

## 11. Implementation record

The plan was implemented in phases on `git-observable-plan`:

- Phase 0: `src/vs/platform/observable/common/platformObservableUtils.zig`
  provides typed `observableConfigValue` values and tests.
- Phase 1: `IGitRepository.state` is an observable over a retired `StateSlot`
  generation; `updateState` takes an optional transaction. The native git
  tests assert no-op suppression and initial autorun delivery.
- Phase 2: `ISCMProvider` owns observable handles for `count`, context value,
  active repository name, status-bar commands and the history provider, and
  both adapters (native Git repository and `MainThreadSCM.Provider`) publish
  them. `ISCMHistoryProvider` owns ref and ref-delta observables, and the
  native history provider publishes current refs before the delta. The SCM
  service binds `scm.providerCount`/`scm.historyProviderCount` once its lazy
  context-key service is supplied.
- Phase 3: `SCMViewService` uses the upstream derived graph: always-different
  focus/editor event observables, a cached/tokenized active-editor repository,
  a pinned observable, `latestChangedValue` and a derived active repository.
  The TUI host still receives a port-only active-repository event adapter.
- Phase 4: `SCMActiveRepositoryController` derives the visible repository
  list, count badge, status state and context keys, and runs the badge, status
  bar and context-key autoruns. The multi-entry status bar added by
  `docs/scm-status-bar-plan.md` is retained.
- Phase 5: the Graph provider selection is an autorun over the active
  repository and history-provider observables; the Graph reacts to the
  history ref-delta observable; the multi-diff history source reacts to the
  history-provider observable; the Changes view and activity consumption use
  provider accessors. The remaining observable consumers in existing ported
  features are itemized in
  [`observable-coverage-audit.md`](observable-coverage-audit.md).

Deviations and remaining gaps, recorded rather than hidden:

- Quick Diff keeps its existing event-based workbench controller. The
  terminal has no `quickDiffDecorationCount` global context key and no
  provider-visibility menu consumer for upstream's `activeEditor`/
  `quickDiffProviders` observables, so adding them would be unobserved
  plumbing. Visible-editor attachment and configuration events match
  upstream's attachment path.
- The extension-host SCM bridge has no `ISCMHistoryProvider` adapter; it
  continues to cache raw history JSON, and the native Git history provider is
  the observable Graph source. Porting `MainThreadSCMHistoryProvider` remains
  separate work.
- `commitTemplate`, `actionButton` and `artifactProvider` remain unported;
  the terminal action-button/input projections stay plain fields.
- Repository visibility/sorting/persistence, the Repositories view, working
  sets, the title service and multiple-repository selection UI remain
  unported. The terminal's "visible" count is every non-hidden registered
  repository.
- `ISCMViewService.on_did_change_active_repository` remains a port-only event
  adapter for `src/tui/`; portable consumers read `active_repository`.
- Diff and multi-diff editor migrations remain separate plans (§8).
- `SCMService` binds its count keys through `setContextKeys` after the TUI's
  lazy context-key service exists; it does not take a constructor dependency
  that would be unavailable during service construction.
