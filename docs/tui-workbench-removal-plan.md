# Remove the production TUI workbench shell

**[Remaining work and verification handoff](#remaining-work-and-verification-handoff)**

**Status on 2026-12-18** — The seven baseline production files have been
retired. The executable has no production import of `src/tui/`. The
[ownership ledger](workbench-shell-inventory.md) lists the remaining desktop
adapters, their direct importers and the tests covering each extraction.
The [macOS release follow-up](#macos-release-follow-up-at-37ed11b92)
covers the SCM and focus fixes, 86 installed scenarios and performance.
The [later input checks](#registered-pane-input-at-5ed258d34) cover changes
to the mounted panes. See the [native host](#native-host-and-resolver-checks-on-2026-12-17),
[PTY transport](#pty-transport-checks-on-2026-12-17),
[editor navigation](#editor-navigation-checks-on-2026-12-17),
[extension runtime](#untitled-and-extension-runtime-checks-on-2026-12-17),
[Markdown settings](#markdown-preview-checks-on-2026-12-17),
[picker focus](#quick-input-blur-checks-on-2026-12-17),
[model registration and settings](#model-registration-and-settings-checks-on-2026-12-17)
[group input](#group-input-checks-on-2026-12-17) and
[diff input and language associations](#diff-input-and-language-associations-on-2026-12-17) checks
for later desktop changes. The [contracts and release verification](#local-verification-on-2026-12-18)
covers the 2026-12-18 follow-up and fresh-install offline run.

**How to read the checklist** — All 56 boxes are checked. The
[mounted test migration](#architecture-checks-and-test-migration)
moved 204 of the 311 cases in the final review to owner suites and
kept 107 window scenarios. The [baseline review](#phase-0--establish-the-baseline)
records the method, caller, CSS, upstream test, first divergence and
regression classification for the 1,169 declarations in the
[inventory](workbench-shell-inventory.md#baseline-declaration-audit-closure).
Phases 6–8 use prose exit criteria.
The table below and the [release criteria](#verification-and-release-criteria)
also track work outside the checkbox count.

| Area | Implemented | Still open |
| --- | --- | --- |
| Browser and services | UI queue, timers, capture, presentation, descriptors, strict startup, PTY transport registration and named-pipe idle deadline, process delivery and extension runtime lifetime | Windows named-pipe and Linux PTY execution on those platforms |
| Desktop startup | DesktopMain.open, typed Workbench.startup, editor restoration, one-shot launch operand application and NativeWindow creation. IWorkbenchHost and workbenchHost.zig have been removed. | Native composition cleanup outside the reviewed launch, veto, wait-file and backup lifetimes |
| Feature owners | Editor and model subscriptions, workspace symbols, JSON and Markdown activation, untitled editor matching, Explorer and Outline construction, composite mounting, Git activation, merge actions, language associations, initial settings, service contracts and workspace subscribers | Remaining Phase 4 portable gaps recorded in the audit |
| Rendering | Part-owned presentation hooks, registered overlays and cursor providers. Retained layout updates on events, idle-frame stability and Multi Diff pointer-captured scrolling | Verify clipped rows and drag behavior in installed builds |
| Input | Dialog, menu and Quick Input capture, window keybindings, per-group tab selection, group transfers, pane input, mounted diff editors, Multi Diff headers, pointer release outside panes and terminal reports | Installed-build verification on Linux and Windows |
| Launch and pager | CLI, reload loop, TerminalHostLoop.run, native wait-file lifetime, separate streaming and Git patch owners | Linux and Windows verification |

The source inventory uses Minecode `77bfe5bd2` and the pinned
[VS Code 1.147.0](https://github.com/microsoft/vscode/tree/e31c2e52f563620846caab877103f630ea361b9c).
Recheck callers on the implementation branch before each extraction.

## Remaining work and verification handoff

The checkpoint through `bd54e720f` removes the temporary
`ConfigurationServiceBinding` and supplies the existing settings service to
theme creation, the Git model, the terminal controller and the breadcrumb
collection during construction. `TerminalWorkbench.bindConfiguration` and
`BreadcrumbsControlCollection.attachServices` are gone. The original TUI
shell and pager files are retired. Streaming and Git patch handling remain
separate. The two unchecked Phase 0 items cover the full baseline review.
The work below also remains in the prose exit criteria.

**Local verification at `bd54e720f`** — On macOS arm64, Zig 0.17.1 ran
`zig build check check-tests check-workbench test-workbench test-platform
-Dfast-dev -j3 -Dtest-workers=4 --summary all` with 140/140 steps, 2,804
tests passed, 8 skipped and zero production import exceptions; `zig build
test-tui -Dfast-dev -j3 -Dtest-workers=4 --summary all` with 93/93 steps,
2,736 tests passed and 96 skipped; `zig build test -Dfast-dev -j3
-Dtest-workers=4 --summary all` with 164/164 steps (other layers reused);
and `zig build`. The full release suite, fresh install and performance
measurements remain outstanding on this revision.

### Desktop services and feature ownership

Initial settings delivery is complete. Theme creation, the Git model, the
terminal controller and the breadcrumb collection receive the settings
service during construction; the separate desktop binding pass and
`TerminalWorkbench.bindConfiguration` are gone. Migrations remain at their
registered Eventually phase. Empty and restored windows, initial profile
values, profile and folder switches, one subscription per owner, a single
refresh on the first edit and teardown before startup are covered by tests.

1. **Finish the service contracts.** Layout and several parts still use
   the concrete configuration service to read the first workspace root,
   resource overrides or editor options. Inject the workspace context and
   `IConfigurationService` separately. Preserve language overrides, the
   single-folder workspace target, Zen Mode overrides and keyless reloads.
   Remove nullable startup fallbacks only after checking partial teardown
   and standalone fixtures. Compare `DesktopMain.initServices` and the
   corresponding part constructors at the pin.
2. **Move workspace reactions to subscribers.** In
   `TerminalWorkbench.replaceWorkspace`, trace Search, Quick Access,
   Multi Diff, terminal root changes and view state. Stop work that borrows
   old paths before releasing the old workspace. Publish configuration
   before the folder event and keep removed folders valid through delivery.
   Verify failed replacements preserve the previous workspace, terminal
   root and working settings. Check multi-root additions, removals and
   switching back to an empty window.
3. **Review remaining callbacks at their callers.** Follow `setFocus`,
   `focusedLayoutPart`, `focusLayoutPart`, pane lifecycle and copy callbacks
   to Layout, EditorPart and the registered panes. Check extension typing,
   deletion and argument conversions against `MainThreadCommands` and the
   editor command registrations. Keep terminal capability calls narrow.
   Verify commands run once, focus returns after dialogs and editor closures
   release resources while the window stays open.

### Presentation, launch and release

4. **Trace retained view updates.** Start at `EditorPart.beforePaint`,
   `prepareEditorArea` and `EditorGroupView.layoutEditorArea`. Separate
   geometry and painting from changes that should follow editor, group,
   theme or configuration events. Verify idle frames, inactive splits,
   resize, and hit targets after settings changes. Exercise clipped and
   recycled Multi Diff rows, inline deleted ranges, scrollbar drags and
   pointer release outside the pane. The new mounted tests cover an
   ordinary visible row and disclosure, not the full drag matrix.
5. **Finish native startup and readiness review.** Follow
   `desktop.main.zig` from `runWindow` through discovery, extension host
   start, restart, consumer disposal and reload. Preserve one-shot launch
   requests, shutdown vetoes, editor wait-file status and backup recovery.
   Audit reader and writer registration and cancellation in the UI queue.
   Verify the Windows named-pipe deadline and Linux PTY behavior on those
   platforms. Keep streaming stdin and Git patch reconstruction independent.
6. **Complete the baseline audit.** Use
   [the inventory](workbench-shell-inventory.md) and its CSV. All 1,169
   declarations have a group classification. Record method, caller, CSS
   where applicable, upstream test, first divergence and a regression for
   each uncovered path. The two open boxes are not a count of remaining
   implementation changes.
7. **Refresh release evidence.** Follow the
   [release commands](#verification-and-release-criteria) on the final
   source revision. Record skips separately. Install to a fresh prefix and
   run the offline suite, streamed UTF-8 before EOF and cancellation,
   real single-file and multi-file Git diffs and commit comparisons.
   Recheck startup, typing, resize and memory using the original
   `77bfe5bd2` fixture and matching flags. Record platform, commit and
   timings. The earlier 86-scenario run and benchmark cover `37ed11b92`.

**Progress on items 1–6 (`1c8d83c13`)** — Service
contracts, workspace subscribers, extension command convergence, retained
editor and Multi Diff update checks, launch/PTY readiness, and the baseline
audit closure are implemented. Layout and parts bind
`IConfigurationService` with `WorkspaceContextService`; workspace
replacement publishes configuration before folder events, preserves failed
or cancelled replacements and updates Search, Quick Access, Multi Diff and
the terminal root through subscribers. The extension adapter runs the
registered core text and location commands, Multi Diff captures scrollbar
drags across panes, launch operands open once after restoration and the PTY
host idle deadline reschedules at 16 ms. Regression coverage lives in
`layout.test.zig`, `configurationService.test.zig`, `quickAccess.zig`,
`multiDiffEditorWithFileList.test.zig`, `multiDiffEditorWidget.test.zig`,
`extensionHostAdapter.zig`, `referencesModel.test.zig`, `workbench.test.zig`,
`app.test.zig` and `ptyHostService.zig`. The remaining open verification is
platform execution on Windows and Linux, installed E2E and performance
evidence for item 7.

### Local verification on 2026-12-18

Working tree at code revision `1c8d83c13` (docs follow-up on top), macOS
arm64, Zig 0.17.1, upstream pin `e31c2e52`. The workspace cache was cleared
before the run (54 GiB freed; 54 GiB free afterward) and rebuilt.

| Command or scenario | Observed result |
| --- | --- |
| `zig build -j3 --summary all` | 392/392 steps succeeded; default Debug install built from clean cache. |
| `zig build check check-tests check-workbench ui-test -j3 --summary all` | 165/165 steps succeeded; 610/611 tests passed and one skipped; zero production import exceptions. |
| `zig build test -Dfast-dev -j3 -Dtest-workers=4 --summary all` | 164/164 steps succeeded; 11,301/11,441 tests passed and 140 skipped. Layers: base 665/13 skip, platform 905/3, editor-core 501/7, editor 2254/10, UI 603/1, vscode-textmate 69/2, workbench 2808/8, TUI 2752/96, plus language servers, minimist, language support, regexp and E2E runner. |
| `npm ci --prefix host --no-audit --no-fund` | Succeeded; host runtime dependencies installed. |
| `zig build test-extension-host -j3 --summary all` | 93/93 steps succeeded (cached after the unchanged source build). |
| `zig build test-e2e-runner -j3 --summary all` | 47/47 steps succeeded; 13/13 runner tests passed. |
| `zig build test-e2e -- --check --suite all` | Validated 178 scripts. |
| Fresh-install offline suite (`zig build test-e2e-local --prefix "$prefix" -- --suite offline`) | 86 passed, 0 failed on a fresh prefix; includes real single-file/multi-file Git diff and `git show` rename comparisons, Helix/Vim, extension host, terminal, recovery and pager sessions. |

Platform skips remain the documented OS-specific cases (140 skipped across
the full suite); Windows named-pipe and Linux PTY execution could not be run
on this macOS host. Streamed UTF-8, early output before EOF and cancellation
are covered by the pager unit/TUI tests and the installed Git pager cases;
a separate ad hoc PTY harness was not counted. Startup, typing, resize and
memory parity measurements from the earlier `37ed11b92`/`77bfe5bd2` fixture
were not re-recorded on this revision.

### Editor and configuration checks after the release checkpoint

These macOS arm64 Debug checks used Zig 0.17.1 and the same upstream pin.
They cover later batches. Each fresh install, PTY and benchmark result
below identifies the revision it exercised.

* At `bd54e720f`, `zig build check check-tests check-workbench
  test-workbench test-platform -Dfast-dev -j3 -Dtest-workers=4 --summary
  all` passed 140 steps with 2,804 tests passed, 8 skipped and zero
  production exceptions. The unfiltered TUI run with the same flags passed
  93 steps with 2,736 tests passed and 96 skipped. `zig build test
  -Dfast-dev -j3 -Dtest-workers=4 --summary all` succeeded with the other
  layers cached, and the default `zig build` succeeded. The new tests
  cover initial profile delivery to theme creation, the Git model, the
  terminal controller and the breadcrumb collection, restored windows,
  profile and folder switches, one subscription per owner, one refresh on
  the first edit and teardown before startup. Migrations still run at
  Eventually.
* At `472b40f2f`, `zig build check check-tests check-workbench test-tui
  -Dtest-filter=editor -Dfast-dev -j3` passed 133 steps and 1,014 cases
  with six skips.
* At `36b1af15b`, the unfiltered TUI run with automatic worker selection
  failed the Git shared working file and revision snapshot case without
  reporting an assertion. It passed alone in Debug. The same fast-dev
  binary with `-Dtest-workers=4` passed 2,492 cases with 96 skips. The
  original failure remains unexplained.
* At `887827742`, `zig build check check-workbench check-tests test-editor
  test-tui test-workbench -Dfast-dev -Dtest-workers=4 -j3` reported zero
  production exceptions, 7,540 passes, 114 skips and one failure. A
  focused Debug run reproduced it at `src/tui/app.test.zig:220`. The
  explicit inline suggestion request was rejected while Quick Input had
  focus. The pinned `TriggerInlineSuggestionAction` requires a writable
  editor. Automatic requests check text focus separately.
* At `f054f2a28`, the focused fast-dev checks passed with
  `test-editor -Dtest-filter='inline completions debounce'` and
  `test-tui -Dtest-filter='quick input owns keyboard focus'`.
  The combined layer suite was not repeated after this correction.
* At `d0d0666aa`, one batched `zig build check check-workbench test-platform
  -Dtest-filter=windowsMainService -Dfast-dev -j3` passed 117 steps and
  six filtered tests with zero production exceptions. This covers local
  path selection, reload, goto and merge file creation at the platform
  boundary. The installed checks below predate these changes.
* At `350caf245`, `zig build check check-workbench test-platform
  test-workbench test-tui -Dtest-filter=merge -Dfast-dev -j3` passed
  131 steps with 120 passes, one skip and zero production exceptions.
  The filter includes the mounted merge retry and layout precedence
  cases. The unfiltered launch suite has not run since the file lists
  changed.
* At `060b39ffa`, `zig build check check-workbench test-tui -Dfast-dev
  -Dtest-workers=4 -j3` reported zero production exceptions, 2,492 passes,
  96 skips and two failures in new SCM assertions. The input and command
  palette cases passed. An open pick has an active item before acceptance,
  and registration order can differ from workspace folder order. After
  correcting both tests at `c522bc104`, the same TUI flags with
  `-Dtest-filter='git scm integration'` passed all 16 cases. The full
  TUI suite was not repeated until the next batch.
* At `dc040a90e` the new Test Explorer case expected column five in a
  UTF-8 line starting with an emoji. The pinned opener reads column one
  for the Testing command’s colon fragment. Debug also exposed a shutdown
  crash in `ViewsService.disposeCustomContainer` when sidebar replacement
  requested focus after breadcrumb disposal. At `70ba27210`,
  `zig build check check-workbench test-tui -Dtest-workers=4 -Dfast-dev -j3`
  passed all 117 steps with 2,496 tests passed, 96 skipped and zero
  production exceptions. This includes Test Explorer, sidebar replacement
  and Git view remounts. The subsequent platform run at `cf444ca91` included
  the parser case.

## End state

Delete the four workbench shell files. Move browser behavior into the standalone
`ui/` library. Port application behavior to the same owners, methods and event
flows as the pinned VS Code sources. Keep the **streaming pager and Git
patch handling separate** throughout the migration. Neither belongs in
`src/main.zig`.

The executable entry point installs process logging and crash recovery hooks
and delegates to the CLI. It contains no mode switch, terminal read loop,
feature imports, service collection, view construction or workbench state.
Production code ultimately has no dependency on `src/tui/`. Tests, fixtures
and benchmarks may remain there.

| Baseline file under `src/tui/` | Lines | Disposition |
| --- | ---: | --- |
| `app.zig` | 1,507 | CLI and process launch, window startup, session lifetime, input delivery |
| `workbench.zig` | 1,540 | I/O readiness, frame preparation, caret selection, part hit testing and input routing |
| `workbenchWindow.zig` | 7,634 | Concrete service storage, feature state, registration, callbacks and disposal |
| `workbenchServices.zig` | 400 | Terminal, theme, extension and runtime adapters over the concrete window |
| `preview.zig` | 204 | Removed with the standalone CLI mode. No replacement module. |
| `pager.zig` | 336 | Streaming text input, comparison activation and wait lifetime |
| `pagerDiff.zig` | 377 | Git patch recognition, snapshot reconstruction and commit metadata |

The first four files contain 11,081 lines. The counts describe the starting
point. Completion depends on ownership, observable behavior and tests.

The [framebuffer migration](cell-grid-migration-plan.md) already established
one retained document per workbench window. Preserve that work. The remaining
problem is **who decides what updates, what receives an event and how long it
lives**. Composite editors still convert some pointer coordinates and
some part callbacks still rebuild children
when a retained view could update in response to an event. Continue the [migration ledger](workbench-shell-inventory.md)
as each field, callback and caller changes owner.

## Ownership and execution order

Paths in the following diagrams are relative to `src/`. Mirror each pinned
`.ts` path with a `.zig` implementation. Use existing Zig owners when they
already implement part of the contract.

```text
main.zig
  vs/code/node/cli                              parse and dispatch
    vs/code/node/cliProcessMain                 headless commands
    vs/code/electron-main/main, app             interactive launch and reload
      vs/code/electron-browser/workbench/workbench
        vs/workbench/workbench.desktop.main    desktop registrations
          vs/workbench/workbench.common.main   shared registrations
        vs/workbench/electron-browser/desktop.main
          DesktopMain.open
            Workbench.startup                   browser/workbench
            NativeWindow                       electron-browser/window

Window events → DOM listeners → services, commands and contributions
Model events → retained view updates → ui.Window → layout → paint → ANSI
```

The registration modules describe the dependency graph. They do not own a
live window. Preserve the distinction between upstream application, renderer
and native window even though Minecode runs those roles in one process.
Keep existing child processes for the PTY host and extension host.

### Completed prerequisite — Retire the standalone viewer

- [x] Delete `src/tui/preview.zig` and its test-root import. Remove the CLI
  option, help entry, validation, launch branch, private JSON client setup
  and duplicate input, rendering and cursor loop. Do not recreate the mode
  in the standalone editor or the new application bootstrap.
- [x] Keep the editor view and JSON language services used by the workbench.
  Preview tabs, image previews and Markdown previews have separate lifetimes
  and remain supported.
- [x] Cover the removed option through the normal unknown-option diagnostic
  and verify it is absent from help. For read-only text, pipe the file into
  `minecode --pager`. This opens a stream without the original file identity.

### Phase 0 — Establish the baseline

- [x] Index the six baseline files by declaration and source reference.
  The [baseline inventory](workbench-shell-inventory.md#original-declarations-and-callers)
  includes 793 named functions and 376 named fields.
- [x] Verify indirect registrations and generic receiver matches in the
  baseline index. The [reference review](workbench-shell-inventory.md#receiver-and-callback-review)
  follows the test roots, imported aliases, callback assignments and
  arguments. One of 1,098 generic candidates refers to the UI window.
  The 33 rows without references had no identified direct caller.
- [x] Trace downstream invocations through stored callbacks and vtables.
  The [invocation index](workbench-shell-inventory.md#downstream-callback-sites)
  accounts for all 388 binding references, including four standard
  library entry points and four slots with no identified caller.
- [x] For each row, read the upstream registration, implementation, callers,
  CSS and tests. Record the first differing method and its effect. Classify
  each responsibility as a browser API, upstream application behavior,
  native service binding or Minecode-only product behavior.
  The [declaration reviews](workbench-shell-inventory.md#application-declaration-review)
  classify all 1,169 declarations, including 879 from the original window.
  Each CSV row maps to one range in its file's section. These ranges
  group related declarations. The [baseline declaration audit
  closure](workbench-shell-inventory.md#baseline-declaration-audit-closure)
  records the method, caller, CSS, upstream test, first divergence and
  regression mapping for each baseline file and the 2026-12-18 gap closures.
- [x] Capture the command palette, menus, keybindings, startup and disposal
  order, representative terminal frames, focus and drag behavior. Record the
  build flags, terminal size, fixture contents and platform for performance
  comparisons. Keep the benchmark input identical across both revisions by
  supplying a fixed copy of the baseline file outside production sources.
  The [captures](workbench-shell-inventory.md#command-and-interaction-captures)
  include the menu and shortcut differences, frame fixtures and lifecycle
  assertions. See the dated verification entries for timing and memory.
- [x] Add regressions before changing each path. When the pin and the old
  behavior differ, document the difference and test the upstream contract
  unless it is an explicit Minecode product choice.
  The [closure table](workbench-shell-inventory.md#baseline-declaration-audit-closure)
  and migration ledger record the owner-suite, mounted, palette, golden-frame
  and installed regressions for each group.

Use this ledger for each extraction. Expand grouped entries into individual
owners as work proceeds. A row stays open until its old callers are gone.

| Old entry point | Pinned owner or adaptation | Trigger and disposal | Evidence to close |
| --- | --- | --- | --- |
| `InputDelivery.route` | Window event dispatch and `KeybindingService._registerKeyListeners` | Focused target, bubble to window, dispose listeners with window | One command per key, modal focus and cancellation |
| `renderMarkersFilter` | `MarkersView` and `FilterWidget` | Composite layout, input and 300 ms deadline. View disposal cancels pending input. | Closed for the old renderer. Tests cover focus, caret, history, count, resize, marker changes and disposal. |
| `terminalActionServices` | Terminal actions and injected services | Resolve on invocation, detach on shutdown | Panel and editor terminal commands |
| `Page.consume` | Minecode pager integration | Stream completion, cancel on close | Late comparison cannot steal focus |

### Phase 1 — Complete browser contracts in `ui/`

Extend `ui.Window`, `Document`, `ui.HostLoop` and `WorkerIo`. The existing
library already paints a document, performs hit testing and dispatches DOM
events. Start with those paths. Compare browser semantics with WebKit and
terminal presentation with TermDOM before changing them.

| Contract | Required behavior | Consumers migrated first |
| --- | --- | --- |
| Window and document | Stable document body, owning window, readiness, viewport size, resize, focus and blur. Include document and window in the event path. | Desktop bootstrap, layout and keybindings |
| Scheduling | Cancellable tasks, timers, animation frames and idle callbacks. Wake on worker completion and run UI continuations on the window executor. | Restore barriers, editor rendering, extension completions |
| Input | Decode terminal bytes once. Dispatch keyboard, text, paste, pointer and wheel events with capture, target, bubble and cancellable defaults. | Editor, lists, quick input and terminal |
| Geometry | Bounding rectangles, client and scroll dimensions, viewport coordinates, hit testing, clipping and style-derived pointer shape. | Sashes, tabs, trees, overlays and editor mouse handling |
| Capture and focus | One pointer capture owner, release and capture loss on cancellation, detachment or window teardown. Respect focus scopes, Tab defaults and restoration. | Drags, dialogs, menus and inline controls |
| Presentation | Schedule one presentation for pending work. Resolve the focused caret, DOM overlays, drag image, images and cursor after layout. | All mounted parts |
| Native readiness | Disposable registrations for descriptors, handles, wakeups and deadlines. Handle resize, probe bytes, partial reads, suspension and resume. | PTY and extension transports, stdin and workers |

Implementation rules:

- Move generic event-loop and capture behavior out of
  `vs/base/common/windowDispatch.zig`. Preserve VS Code scheduler and
  disposable-listener abstractions in their upstream owners, including
  `vs/base/browser/dom.zig`. They consume the browser APIs.
- Keep the synchronous prefix of an input handler ahead of the next event.
  Pending continuations retain their event context. Cancel or join them
  before releasing the window. Use explicitly supplied I/O and a controllable
  clock in tests.
- Let the PTY and extension transports register and remove their own sources.
  The generic wait loop knows only readiness and callbacks. Preserve POSIX
  output and exit delivery and Windows pipe readiness without scanning
  terminal instances or polling application state.
- Maintain box-tree invalidation. Do not add a document revision counter,
  per-frame feature scan or second workbench surface. Keep cell conversion,
  border capabilities, terminal image protocols and ANSI output inside `ui/`.
- Keep listener removal, nested dispatch, removal of a target during dispatch
  and cancellation safe. A captured event changes its destination without
  changing the result of `elementFromPoint`.

**Exit check** — A standalone library test drives a window through input,
resize, timers, worker wakeups, capture loss and shutdown without importing
Minecode. Frame assertions use `Window.grid()`. No workbench-specific types
or callback names appear in the library.

**Progress** — The window task queue, window events, timers and pointer capture
now live in `ui.window_queue`; `vs/base/common/windowDispatch.zig` keeps only
the VS Code scheduler adapters and re-exports the moved types. The standalone
`ui/tests/window_queue.zig` drives input, resize, timers, worker completion,
capture loss and shutdown without importing Minecode, and asserts painted cells
through `Window.grid()`. `ui.Document` records
its owning window (`ui.Window.windowOf`) and exposes its viewport body, while
`Window.activeElement`/`focus`/`blur` delegate to the DOM focus contract.
The presentation scheduler moved from the terminal window into `ui.Window`
(`setPresentationScheduler`/`requestPresentation`). `Window` now coalesces
repeated requests while a presentation is pending and clears that state at the
start of each paint/render flush, so work queued during paint schedules the
following frame; the host still owns the single flush. The standalone window
queue test covers this ordering. DOM key, mouse, focus and UI
events now carry their document, whose `owner_window` identifies the owning
window through `Window.windowOf`. Window teardown cancels every queued task
before releasing the queue, and nested window-event deliveries are queued to
preserve listener order. Key, mouse, UI and focus events traverse
document-level and window-level listeners in capture/bubble order.
The UI HostLoop has disposable descriptor registrations
(`registerFd`/`unregisterFd`, safe against removal during dispatch,
covered by `ui/tests/terminal_host.zig`). POSIX terminal instances now register their output and
exit descriptors from `TerminalService.attachReadiness` (refreshed on group and
editor instance changes, with input-triggered write-interest updates), and the
terminal host loop no longer scans instances per wait. PtyHostService registers the shared POSIX
socket on connection. On Windows it schedules a queue task to check
the named pipe. Both read paths notify the process selected by the
frame ID, including while another terminal is starting. The extension transport uses a reader thread for
local sockets and named pipes. Before attachment the worker waits for
complete frames, EOF or cancellation under the queue mutex. The reader
then posts the window task, including for frames received during handoff.
Disconnect removes that task and wakes waiters. The transport still uses
its own reader and writer instead of native HostLoop registrations.

### Phase 2 — Complete service instantiation

The existing `ServiceCollection.setFactory` and `InstantiationService` already
support typed lookup, owned factory results, child scopes and cycle checks.
Build on them using the pinned `platform/instantiation/common` sources and
`test/common/instantiationService.test.ts`.

- [x] Port `SyncDescriptor`, `InstantiationType`, `registerSingleton`,
  `getSingletonServiceDescriptors` and typed `createInstance`. Explicit Zig
  dependency declarations take the place of decorator metadata.
- [x] Distinguish eager dependencies from delayed services. Eager
  dependencies are ready before their consumer. A delayed injection
  schedules one cancellable task on the descriptor owner's idle queue.
  `getDelayed` supplies a typed reference. Its `listen` registers an early
  subscription without constructing the service. Cancellation works
  before and after activation. A concrete `get` forces construction.
  Standalone scopes without a window queue activate only on use.
  CodeLens uses this path for the cache. Other direct `accessor.get`
  callers still request a concrete instance at lookup.
- [x] Resolve dependencies in the scope that owns the descriptor. Preserve
  child overrides, missing-service errors, cycle diagnostics and the limited
  lifetime of `ServicesAccessor`. No feature may retain an accessor.
- [x] Allocate address-sensitive objects at stable addresses. Distinguish
  borrowed bootstrap instances from factory-owned instances. Test failed
  construction, child disposal, repeated shutdown and two independent
  windows. No shared mutable service instances.
- [x] Migrate one end-to-end consumer first, including its action, descriptor,
  actual instance and disposal. Remove its old window field and adapter in
  that change. Use the same pattern for subsequent owners.

**Exit check** — An action and a contribution resolve the same service in
one window, a second window gets a distinct instance, and no test needs the
concrete terminal window to construct that service.

### Phase 3 — Restore the desktop startup sequence

Follow the pinned [DesktopMain.open](../vscode/src/vs/workbench/electron-browser/desktop.main.ts)
and [Workbench.startup](../vscode/src/vs/workbench/browser/workbench.ts).

1. Load shared registrations through `workbench.common.main` and desktop
   registrations through `workbench.desktop.main`. Each service or
   contribution declares its registration in its corresponding owner.
2. Let `DesktopMain.initServices` provide the bootstrap instances needed
   before workbench creation, including environment, logging, configuration,
   filesystem, workspace and storage. Wait for document readiness alongside
   initialization. Apply supported configuration before the first paint.
3. Construct `Workbench` with the document body, options, service collection
   and log service. Register desktop lifecycle and storage listeners first.
4. In `Workbench.initServices`, register layout, apply singleton descriptors,
   create the strict instantiation service, complete configuration binding
   and advance the lifecycle to `Ready`.
5. In `startup`, resolve services through the accessor, install required
   delegates, initialize layout, start the contribution and editor factory
   registries, create the context-key handler and register listeners.
   Create parts and notifications, build the layout, lay out and restore.
6. Instantiate `NativeWindow` through the returned instantiation service.
   Keep browser-wide window behavior in `browser/window` and native lifecycle
   hooks in `electron-browser/window`.

Use this path for fresh windows, restored sessions, reload and integration
tests. Replace the `IWorkbenchHost` callbacks one at a time. Remove the host
parameter and `workbenchHost.zig` once no callback is needed. Keep temporary
bridges confined to existing files and delete each with its final caller.

**Progress** — Launch, reload, benchmarks and TestWindow share
`DesktopMain.open`. The terminal document is ready synchronously.
`DesktopMain.createWorkbench` initializes and registers storage, constructs
the portable Workbench in place and attaches the terminal services.
`DesktopMain.initServices` supplies window-scoped registries and native
bindings. `Workbench.startup` resolves them through a strict instantiation
service and starts the contribution and editor factory registries before
creating WorkbenchContextKeysHandler. The notification factory and editor restoration data
replace their former host callbacks. The factory resolves configuration
through the accessor. Search subscribes at view creation. Breadcrumb
models listen to the workspace folder event and retain their controls. The returned instantiation service
creates `NativeWindow`. The portable Workbench no longer takes a host.
DesktopMain initializes configuration even without a settings file,
applies editor options before Ready and
attaches native listeners before the registries start. Workbench owns
WorkbenchContextKeysHandler through a typed descriptor. Panel and editor title
menus follow title mounting and pane activation. The task service resolves
context keys on construction. Each menu observes the context used to
evaluate it. Editor restoration resolves history for fresh and restored
groups before opening the editor barrier. The window registers the
configuration-aware root context service before Ready. Contributions can
resolve keys during BlockRestore without creating the workbench handler
or the part title menus.
Editor navigation and reopen commands resolve `IHistoryService` at
invocation. Open Recent uses `IWorkspacesService`. Clear Recently Opened
resolves both services before requesting confirmation. The native adapter
uses local application storage. The concrete window still constructs many
services before startup.

**Exit check** — Tests verify startup order, contribution phases, restore
barriers, shutdown during restore, storage joins and partial startup failure.
Neither portable Workbench nor DesktopMain owns a table of feature instances.

### Phase 4 — Transfer feature ownership

For each row, move construction, state, commands, subscriptions, pending work,
render triggers and teardown together. Replace concrete-window callbacks with
typed dependencies. Preserve command IDs, context expressions, menu order,
keybinding weights and contribution activation phases.

| Existing shell responsibility | Owner and handoff |
| --- | --- |
| Configuration changes, workspace replacement, files and backups | Configuration, workspace context, file, working copy and backup services publish events. Consumers subscribe directly. |
| Opening, previewing, copying, closing and restoring editors | EditorService, EditorGroupsService, EditorPart and EditorGroupView own editor identity, transfers, confirmation and group lifetime. |
| Sidebar and panel visibility, part focus, centering and Zen Mode | Layout, pane composite service, registered parts and the context-key handler observe visibility and focus. |
| List search, tree find and scoped context keys | ListService, ListWidget, tree controllers and their input widgets own selection, navigation and filtering. |
| Explorer, Outline, Search, Search Editor, Testing, Debug and Output | Registered view containers, panes and editor inputs own mounting, title actions, body state and focus. |
| Problems and quick fixes | MarkersView, filter widget, marker actions and code-action services own history, exclusions, selection, requests and cancellation. |
| SCM, history, Git activation and comparisons | SCM services and views, Git extension and Multi Diff resolvers own repository events, resource identity and opening. |
| Terminals and task execution | TerminalService, TerminalGroupService, TerminalEditorService, TerminalInstance, task services and TerminalTaskSystem own processes, moves, reuse and exit. |
| Language providers, peek, inlay hints and navigation | Editor contributions, language services and navigation actions own active-editor attachment and model disposal. |
| Quick Access, accessible views, notifications and dialogs | Their controllers and providers own overlays, context keys, focus restoration and cancellation. |
| Themes, file icons and product icons | Theme services and part listeners update registered sheets and retained elements. |
| Extension activation, main-thread APIs and built-ins | Extension services and API owners resolve typed dependencies. Git, Markdown, Vim and Helix retain their own extension lifetimes. |
| Clipboard, paste, drop, merge and focus hints | Clipboard service, editor contributions, merge actions and the Minecode hints contribution own commands and state. |

Remove `workbenchServices.zig` when terminal actions, themes, built-in
extensions, extension-host services and extension view attachment no longer
cast a context to `TerminalWorkbench`. Remove the matching dependency bundles
when their only purpose was forwarding into the window. Preserve genuine
native capabilities through narrow service interfaces.

**Exit check** — There is no concrete window dependency in migrated features.
Disposing an editor, pane, contribution or extension detaches its listeners
and cancels pending work even when the rest of the window remains open.

**Progress** — Profile and workspace switches preserve the configuration
service. Its watcher follows the selected files. Reloads emit changed keys
before workspace folder observers read settings. SCM activity and both
mounted views use the configuration service from the service collection.
DesktopMain creates and registers the workspace context and configuration
before Workbench construction. Layout, parts and editor services consume
the live settings service. Theme creation, the Git model, the terminal
controller and the breadcrumb collection receive the configuration service
during construction; migrations bind during construction and start at their
registered Eventually phase.

The Problems quick-fix request, action-set, label, picker-item and
completion state moved from `TerminalWorkbench` to the markers-owned
`markersQuickFix.Controller` in
`src/vs/workbench/contrib/markers/browser/markersQuickFix.zig`. The window now
supplies only the narrow service bundle and view pointer; marker view
selection drives the controller directly. Problems view persistence (memento
store, view mode, filter state and filter history) moved to
`markersViewState.State` in the same owner directory. Sidebar view-state
storage now uses `ViewDescriptorService` and the registered storage IDs
for Explorer and Source Control. StickyScrollController owns projected positions
and cancellable definition requests per editor. The mounted view supplies
the cell origin. The controller resolves the StickyScrollContext menu
from registered actions. CommandRegistry.commandHost handles provider
commands and the keybinding service supplies their shortcut labels.

The extension RPC path now forwards borrowed JSON arguments to the
registry. Editor actions handle splitting, tab selection, closing,
moving, scrolling and folding. Window callbacks for extension tab
commands and the separate test navigation path are gone. `deleteLeft`,
`deleteRight`, `type` and `default:type` are registered core editor actions;
typing and deletion run through them. Location commands accept both the
typed argument and the extension host's JSON URI/location payload, and
insert-line commands use the registered lines-operation actions. The
adapter executes each registered command once and synchronizes the active
document and selection afterward.

The lazy `ReferencesController` contribution dismisses its peek on view,
model and language changes. It closes the widget before asking
`ICodeEditorService` to open a reference.

The local task service's terminal host moved out of TerminalWorkbench into
`src/vs/workbench/contrib/tasks/browser/taskTerminalHost.zig`; its controller
owns the task service, recent-task storage, task-to-terminal reuse map and
terminal callbacks through a narrow Host surface. Like the pinned desktop
`taskService.ts`, the window registers `ITaskService` as delayed. A command,
`MainThreadTask`, or the Restored task status listener can request the
first instance. Command metadata is registered earlier to preserve the
startup palette. `RunAutomaticTasks` resolves the same service at Eventually,
alongside configuration, workspace trust, storage and dialog services.
The terminal still supplies the deadline queue, task file command and
output channel. Inlay hint gestures and the label context menu use
`inlayHintsLocations.zig`. The menu selects registered EditorContext
symbol actions before applying provider conditions. The resolver pins the
target model for provider work while the source editor owns the peek.
The Minecode focus-hints overlay lifecycle moved into
`src/vs/workbench/contrib/hints/browser/focusHintsController.zig`; word/F4
entry points, action dispatch, cancellation and close-focus restoration are
owned there through a small host interface. The `/` list type-navigation and
tree find inputs, automatic type-ahead acceptance and context-key/frame
notifications now live in a `listSearch.Controller` in the platform list
owner. The controller supplies the command interface and handles printable
keys. The keybinding service resolves shortcuts. InputContextKeys observes
focused fields and ListService applies the focused registration's scope.
WorkbenchThemeController owns service lifetime, syntax colors, icon
presentation and palette publication. The desktop theme host and its four
callbacks have been removed. The controller registers extension points,
uses shared contribution colors, subscribes to the language catalog and
requests presentation directly. Pickers, language activation and Search Editor
use the configuration bound before Ready, even in an empty window.
The controller applies the shared editor sheets before publishing colors.
Menu and copy feedback listeners update their own presentation. See the
[method review](workbench-shell-inventory.md#method-review-for-themes-and-menus). Editor panes subscribe when mounted and
unsubscribe before disposal. The Problems view, its persisted filter/view-mode state
and quick-fix controller now live in the markers-owned
`markersWindowController.Controller`. It also owns the editor
range-highlight decoration and the marker-change listener lifetime.
The Problems status entry owns its icon subscription. The window passes
its live view host when the panel first reveals the view.

The editor entry point owns provider registration and disposal.
The root instantiation service owns the delayed language feature and
marker decoration services. Problems can observe the selected model
before extension activation. Marker decorations follow existing, added
and removed models. Standalone and embedded controls retain explicit
registration while attached. Code and
diff editor registration events cover new and restored controls, including
both sides of a comparison. DocumentSemanticTokensFeature observes the
theme service directly. Outline follows active pane and control changes,
including the modified side of a text diff. The document symbol provider
adapter updates the shared outline on marker and configuration changes.
PasteDropHost binds per code editor. JSON and
Markdown follow the resolver's shared document lifetime even without a tab.
Enabling providers no longer walks editor groups. File changes from disk
watchers and Git restore reach history, editor opening, JSON and Markdown
through the file service. The workbench language service observes rich
language requests even when there is no mounted editor. The JSON extension
starts its worker on the first matching request and removes its activation
listeners after startup. The Markdown extension owns its registrations,
file references command and workspace and settings listeners.

Shared workbench registration installs the snippets extension point and
delayed service. The desktop supplies a local extension resource loader,
the Markdown manifest settings and compiled language extension startup.
JSON attaches after NativeWindow construction. The existing model stream
covers documents created during restoration. Provider registration rolls
back on failure. LanguageExtensions owns the provider set and shares
activation between normal startup and the Markdown preview link resolver.
The preview uses IOpenerService for external links with commands disabled.
DesktopMain supplies window and worker I/O. JSON and Markdown obtain the
model service and settings through the accessor. Their document subscriptions
share the main-thread filter and initial enumeration with the Node host.
Search owns a delayed workspace symbol registry shared with both extension
paths and Quick Access. See the [method review](workbench-shell-inventory.md#language-activation-and-workspace-registration).

Editor type actions use the selected group’s editor service and resolver.
The Markdown extension registers its text provider and owns disposal.
Open, reopen and open to the side share that provider. The existing input
and model retain the selection and unsaved edits. Explicit overrides cover
text-backed editors. Interactive selection for other editor types, custom
document serialization and the overflow submenu are still open.

EditorTitleControl now reads the mounted group’s context for Markdown,
Search Editor and Terminal. The toolbar invokes the registered command or
its alternate and asks the pane for dropdown actions. Search Again keeps
the cursor in the generated results. The terminal uses focus in the
active Search Editor for its scoped shortcut. An Alt or Shift press on the
Markdown side-preview button chooses the same-group command.

ExplorerViewPaneContainer owns the Explorer instance, model and movable
pane descriptors. Layout reserves the sidebar width before creating a view.
A hidden sidebar or a restored Search leaves Explorer unconstructed. A
workspace folder change releases the old tree and only restarts loading
when Explorer is visible. FilesFilter consumes the editor service's
visible inputs and configuration events. OutlineView resolves the shared Outline registry on first use. Empty
breadcrumb controls defer the same lookup until a model is needed.
DocumentSymbolsOutlineCreator resolves the registry, configuration and
symbol model service at Eventually. Each outline resolves the language and
marker services when created and observes symbol provider registrations
without a global Outline refresh. The model service binds its timers
during construction. PaneCompositePartService forwards opens to the
registered part. A hidden part reveals itself through Layout and blocks
nested restoration until the outer open can mount the requested body.
The sidebar and panel register
their bodies with PaneCompositePart. Switching composites detaches retained
content. Reopening Refactor Preview reuses its original button listeners.
Panel focus is identified by the focused composite. Registered descriptors
drive the tab bar through ViewContainerModel. The bulk edit contribution
sets the preview condition before opening and resets it after restoring
the previous panel. The preview contribution listens to completion for
the duration of the edit. Debug Console, Output and Refactor Preview
now resolve their dependencies on first reveal. PaneCompositePart
retains each instance through switches and disposes it before its
services go away. Closing the window releases the bodies without
rendering a replacement placeholder.

ViewsService binds the focused view and publishes visibility after
updating the per-view context key. A late blur cannot clear a different
view's focus. The panel and shared pane containers deliver these changes
without waiting for paint. SCM keeps its local layout aliases but
identifies Changes and Graph by their registered IDs in service events.
The Output service observes its view directly. Tasks, extensions and
channel selection use the same reveal path with caller-selected focus.
Output resolves the editor and workspace services on first reveal and
opens file paths against the current workspace. The terminal detector
still omits line and column ranges. Search resolves its registered single view on
first mount. Replacing the workspace releases that view and its service.
Search Editor can run first and share the service on later reveal.
The sidebar delivers Search focus and blur directly to the body.
Extensions constructs its search field and list panes on first open.
Its fixed search header provides the container-level lookup. ViewsService
resolves shared panes from the active descriptor and the current container.
The desktop pointer table and the parallel contributed-view map are gone.
Contributed containers reuse the descriptor model across unmounts.
The Explorer, Outline, Changes and Graph descriptors carry their own
factories. A movable view keeps a lightweight adapter in each potential
destination. The widget lifetime belongs to its contribution.
SCMContribution registers the model and a composite factory. The first
open creates Changes and Graph together. The service bindings remain
active across unmounts. WorkspaceExtensions registers Git Base before Git,
with activation and reverse disposal in the built-in host. The registered sidebar menus and workspace Graph mode
survive remount. Group menus follow the visible repository lifetime.
The Git provider supplies the input command and an observable action
button, including the secondary commands. Graph ViewChanges opens the provider's
multi-diff source. File entries open either a read-only revision or a
diff of the two provider URIs. Changes uses the provider's default command
and resource menus. Git resolves `git.openDiffOnClick` and calls
`_workbench.open` or `_workbench.diff` for the active group. Multi-selection,
open options and target columns remain open.
Git resource commands now use the active editor or an explicit URI.
Graph listens for ref changes after repository operations. Escape from
either SCM view restores editor focus through layout. Completion still
reads status and refs synchronously.
Test Explorer now routes leaf opens through `vscode.revealTest`. Testing
still constructs its service eagerly and lacks decoration tracking,
filtered reveal and error peek integration. Sidebar deregistration opens
the replacement without requesting focus.

Git command services bind after workbench startup and before activation.
Repository owns the SCM and Quick Diff registrations across view remounts.
The Git extension resolves dependencies, owns its model, commands and
filesystem provider and starts and stops active-repository tracking. The
desktop supplies native launch options and still connects editor providers,
configuration and some feature consumers.

**Status and Extensions** — At `0da12cc61`, the terminal hint and its
text have moved into StatusbarService. The Extensions controller consumes
service references directly. Git discard confirmation now uses the
command contribution’s status service. The combined fast-dev checks, workbench and TUI
suites passed 138/138 steps with 5,187 tests passed and 104 skipped.
The installed and performance results below cover earlier revisions.

**Git, SCM and terminal checks** — At `419147a2a` the fast-dev batch
passed 5,791 tests, skipped 105 and failed two terminal sizing cases.
The controller had used the outer panel frame for the PTY. The correction
at `ad06ff2a7` uses the inner panel bounds. At `883e9c165` the
terminal-filtered TUI run passed 130 tests and skipped 77, including
platform-dependent cases in the filter. The following macOS check at `80ec6e327`
covers the terminal sizing change, registered view factories, Output,
SCM remount and editor option events.

```sh
zig build check check-workbench test-tui test-workbench -Dfast-dev -j4 -Dtest-workers=4 --summary all
```

All 125 steps succeeded, with 5,192 tests passed and 104 skipped.
The standalone UI, installed application, pager and performance evidence
below still covers earlier revisions.

**Layout, input and view settings** — The same macOS command at
`8db2895ca` passed 5,194 tests and skipped 104. One test still expected
the list title directly under the sidebar root. The title now belongs
inside the sidebar content area so key capture reaches the query.
At `a0607137d` the test checks both ancestors and the focused query.
The focused Debug rerun passed both selected tests in 93 steps.

```sh
zig build test-tui -Dtest-filter='list-search and empty-view host overlays' -j4 -Dtest-workers=1 --summary all
```

These checks cover the list caret, Quick Input fallback, workspace
Outline settings and layout subscriptions. The full suite has not
been rerun at this revision.

**Editor commands and title actions** — At `1be222cd7` the macOS
compile and architecture checks passed 127/127 steps. The combined
workbench and TUI command above at `d21a50f07` passed 5,195 tests,
skipped 104 and failed two. The palette output added the two Markdown
reopen commands and restricted Search Again to the Search Editor.
The fixture at `38e71617c` matches that captured output byte for byte.
The other failure was a missing Ctrl-K V chord. The rule now has static
storage. Both focused tests passed at `60dff428b` (93/93 steps).

```sh
zig build test-tui -Dtest-filter='markdown side preview' -Dfast-dev -j4 -Dtest-workers=1 --summary all
```

**Symbol actions and editor links** — The macOS compile and architecture
checks passed all 127 steps at `59a2a09a0` and `e4e1d3184` with zero
production import exceptions. At the second revision the TUI suite passed
2,412 tests, including the palette case, and skipped 96. Both new symbol
navigation cases failed because their file URIs used relative fixture
paths. At `7e40212cb` the fixtures use absolute paths. The focused
rerun reported 3/3 tests passed in 93 steps.

```sh
zig build check check-tests check-workbench -Dfast-dev -j4 --summary all
zig build test-tui -Dfast-dev -j4 -Dtest-workers=4 --summary all
zig build test-tui -Dtest-filter='Workbench: symbol navigation' -Dfast-dev -j4 -Dtest-workers=1 --summary all
```

**Active editor and command contexts** — The macOS compile and architecture
checks passed 127/127 steps at `d9439e0eb`. The combined TUI and platform
run at `df071ab69` caught a Zig reflection error and a missing context
event when a key first acquired a default. At `63c716e0b`, the platform
suite passed 889 tests with 3 skipped. The TUI suite passed 2,413 with
96 skipped and one failure. The new assertion treated a comparison
under a Settings modal as hidden. It remains visible while Settings is
active. At `298c3a2f8` the focused rerun passed 2/2, including the return
to the comparison and clearing the Settings keys on close.

```sh
zig build check check-workbench test-tui test-platform -Dfast-dev -j4 -Dtest-workers=4 --summary all
zig build test-tui -Dtest-filter='Diff Editor settings category' -Dfast-dev -j4 -Dtest-workers=1 --summary all
```

**Window context removal** — The window no longer constructs a state
object or selects a code editor for command keys. WorkbenchContextKeysHandler
observes editor-service changes and document focus. EditorStatus follows
pane control changes and releases its subscriptions when a pooled editor
loses its model. EditorPart keeps the invoking group's command context
while Quick Input takes text focus. The group projects static provider
keys. Dynamic providers and full per-group scopes remain open.

At `a41314759` the combined macOS TUI, workbench and platform check
passed 131/131 steps with 6,090 tests passed and 107 skipped. At
`769cc4054` compile and architecture checks passed 127/127 steps.
Runtime checks at that revision passed the editor (2,247), platform
(890) and workbench (2,785) suites with 21 skips across those layers.
The TUI run reported 525 failures. EditorPart bound focus keys during
presentation setup before the context service existed. At `583039d8d`
the binding runs during service registration. The focused run passed
2/2 and the TUI rerun passed 2,415 with 96 skipped.

```sh
zig build check check-workbench test-tui test-platform test-workbench -Dfast-dev -j4 -Dtest-workers=4 --summary all
zig build check check-tests check-workbench -Dfast-dev -j4 --summary all
zig build test-tui test-workbench test-platform test-editor -Dfast-dev -j4 -Dtest-workers=4 --summary all
zig build test-tui -Dtest-filter='context keys follow language' -Dfast-dev -j4 -Dtest-workers=1 --summary all
zig build test-tui -Dfast-dev -j4 -Dtest-workers=4 --summary all
```

The full release, installed application, pager and performance results below cover
earlier revisions. In particular, the root context now retains string
values and suppresses notifications for equal writes. Measure the effect
on allocations and input latency at the next release checkpoint.

### Phase 5 — Remove centralized frame preparation

- [x] ActivityBarPart and StatusbarPart register their own presentation hooks.
  Layout supplies bounds. Activity and workspace events update bar state,
  and each part releases its listeners and hook on disposal. StatusbarPart
  schedules the row only when an event changes it. A borrowed command-line
  input has a separate presentation hook while mounted.
- [x] EditorPart presents visible groups and the modal editor in paint order.
  EditorGroupView lays out the title, breadcrumbs and active pane. The tab
  control redraws its retained strip with the current hover and drag target.
- [x] SidebarPart presents its title, list search and placeholder. Search
  and registered view containers receive layout through PaneCompositePart.
  Header action visibility follows configuration changes.
- [x] PanelPart requests layout and toolbar space from the active composite.
  The Problems filter stays inside its retained body. ActivityUpdater
  publishes diagnostic counts to the activity service at Restored and
  on subsequent changes. The terminal uses separate error and warning
  counts in place of the browser's single numeric badge.
- [x] Present the first frame, input batches and background updates through
  the same window. The loop no longer forces the active view to refresh.
  EditorPart hit tests mounted groups without laying them out on motion.
- [x] Mount ContextView delegates on show. Deliver layout after sash
  endpoints and part geometry are current. Retain the Accessible View
  caption and schedule picker tree updates from input and theme events.
- [x] Limit editor drag and Quick Input hooks to active sessions. Notify
  the shared toast and center list from model, layout and focus changes.
  The Graph hover cancels its pending deadline on click and leaves the
  frame when dismissed.
- [x] Schedule the margin, scrollbar, content widgets and overlay widgets
  through ViewPart. Zones render through their own part. The separate
  document traversal is gone. The parts borrow retained roots for the
  synchronous flush. A failed part requests another frame.
- [x] Route changes in Find, hover, suggest, rename, messages, sticky
  scroll, color picker, inline and observable widgets through content
  or overlay layout. A general invalidation leaves clean hosts alone.
- [x] Prepare content and margin overlays through their own ViewParts.
  Each group collects dirty children before calling them. The editor
  retains the line, gutter and widget roots. See R2 and C7 in the
  [view audit](view-audit.md) for terminal cell projection.
- [x] The generic host label list and `removeHostLabels` are gone.
  The registered parts, views and controls own their labels. Integration
  tests cover retained list search, tree find, Problems filters and
  placeholder nodes over repeated presentation.
- [x] Drive Problems filter placement from composite layout, theme and
  reveal. Edits update the mounted field and caret before projection.
  `FilterWidget` owns history, focus and its 300 ms deadline. A
  single set of applied options drives both projections. The inline
  count badge hides on small panels and when all diagnostics match.
- [x] Move Search Editor form layout out of pane paint. Query details
  emit a height change. The pane updates the editor inset and lays out
  the form on mount, resize, theme and height changes. Input, selection
  and toggle changes update mounted controls.
- [x] Keep view visibility separate from filtered content. The Problems
  tree sets `problemsVisibility` from the applied filter. The table leaves
  the tree key unchanged. The terminal's palette uses the view key so
  the filter can be cleared even when it hides every row.
- [x] Move the Search sidebar form onto composite layout. Height and
  Replace events lay out the form before moving focus. The toolbar and
  InputBoxes update on input, option, selection and focus changes.
  The form no longer hashes its state on presentation. Search result
  rows and status text still have a separate paint hook.
- [x] Mount the inline filter toolbar and its keyboard navigation.
  The Problems view scopes the menu and updates the checked state.
  Tab and Shift+Tab move between the query and More Filters.
- [x] Bind the terminal glyph presenter to product icons and configuration
  replacement. SCM configuration changes request presentation from the
  contribution. The status entries own their subscriptions. The window
  registers the document, layout and control listeners at startup.
- [x] Deliver EDITOR_LABEL through EditorGroupView and EditorTitleControl.
  Inactive editor renames can disambiguate every tab. Multiple notifications
  in the same turn share one window presentation request.
- [x] Finish checking label changes against their upstream events.
  The [producer audit](workbench-audit.md#editor-input-label-events)
  distinguishes implemented notifications from missing input capabilities.
- [x] Move sidebar and panel placeholder updates out of paint.
  `PaneCompositePart.layoutComposite` receives placement and colors
  on layout and theme changes. The active body updates visibility when
  it mounts, closes or becomes unavailable. A terminal can also attach
  its service after the panel is already open.
- [x] Drive the retained title input from type navigation, tree find, part
  layout and theme changes. Query changes precede filtering. Match status
  follows projection and focus. The focused title input publishes a
  box-relative caret. Hiding the sidebar clears type navigation and the
  pending chord. Closing tree find restores the invoking list.
- [x] Move container badge updates onto `ViewContainerActivityAction`.
  Sidebar, panel and activity rail items subscribe to activity changes.
  The terminal displays the first description and uses a compact glyph
  on the rail. The horizontal bar has no fixed badge count limit.
- [x] Expose `IWorkbenchLayoutService.layout` for startup, restoration and
  commands. Native creation and resize supply the client area. EditorPart
  handles configuration changes and disposable Zen Mode tab overrides.
  Groups listen for option changes. A modal group uses its own title rules.
- [x] Size panel terminals on composite layout, instance changes and sash
  drags. PanelPart supplies inner bounds including the title row. Hiding the
  body cancels capture. Terminal rows and toolbar still paint on presentation.
- [x] Check all 45 class ID ranges across the shared editor and
  workbench document using the [stylesheet rules](css.md).
- [x] Apply part bounds before Layout change listeners run. EditorPart
  sizes groups before publishing grid changes. Moving, copying and
  opening editors no longer call back into the window to size groups.
- [x] Remove the full window layout calls from sidebar and panel
  opening, Search Editor creation and group navigation. The shared Part
  owns change notification. The modal observes editor and settings events.
- [x] Review the sidebar default and terminal sizing when a panel
  has no active body. Layout uses the initial quarter width capped at
  300 px. Tests distinguish a fresh window from an explicit 28-column
  sash and a saved profile. A terminal placeholder defers sizing until
  the service attaches. Switching to Problems leaves hidden PTYs alone.
  Reopening Terminal sizes the splits before the next frame.
- [x] Move bracket matching out of paint. The editor contribution owns
  the 50 ms deadline and the decoration collection. A full redraw
  invalidates every part. Release the scheduled request at the end of
  text preparation so events raised later survive a frame.
- [x] Share `View.flushAccumulatedAndRenderNow` between the terminal
  host and the view tests. With no dirty parts the scheduled request
  ends before the viewport hint. Content widgets prepare all placements
  before updating any node or calling `afterRender`.
- [x] Retain the line element and chrome across color customizations.
  ViewThemeChanged reaches ViewLines even for changes within the same
  scheme. ViewConfigurationChanged updates options in place. Changing
  the fallback status row keeps the content and overlay containers.
  Replacing the document still detaches embedded editors first.
- [x] Preserve the editor's `View`, `ViewPart`, `shouldRender`,
  `prepareRender`, `render` and scheduled flush sequence. Resize the existing
  window in place and keep inactive panes and tab state alive.
- [x] Remove feature checks from `cursorCell` and `resolveCursor`. The host
  reads the window cursor. The window consults registered overrides,
  the focused element and finally fallback providers.
- [x] Publish hardware caret geometry from the focused control.
  Code editors and terminal instances supply local DOM carets. Box
  paint applies offsets and clipping, including in nested diff panes.
  EditorPart and Tab no longer translate caret coordinates. Menus, dialogs,
  breadcrumbs pickers and focused notifications retain suppression only.
- [x] Menus, dialogs and drag previews own their window overlay
  registrations. The host calls `ui.Window.render` without frame-specific
  selectors. The UI window handles clipping, stacking, modal pointer
  targeting and the CSS cursor fallback. Drag previews remain transparent
  to pointer input.

**Exit check** — The window can present a frame without calling
`renderFrame(workbench, ...)` or visiting a list of features. Test node
identity across resize, hover, edits and theme changes. An idle window does
no feature traversal.

### Phase 6 — Remove centralized input routing

Dispatch each native sample once. The window chooses a target using focus,
pointer capture or the box tree. DOM listeners and default actions decide
what happens next.

| Interaction | Listener owner and required behavior |
| --- | --- |
| Keys, chords and Tab | KeybindingService listens on the window. Resolve context from the target. Respect cancellation, scoped focus and Tab defaults. Do not redispatch the key at the root. |
| Sashes and tab drags | Sash, SplitView, tab controls and EditorDropTarget own drag state, capture, edge drops, hover, Escape and cancellation on blur. |
| Sidebar and panel | Activity bar, pane composites, view headers, title actions, lists and trees handle their own targets. Remove host rectangle tests. |
| Editor content | Editor mouse handlers and registered editor panes own coordinate conversion, selection, links, diff panes, image previews and Markdown interactions. |
| Terminal | Terminal views own emulator mouse reporting, selection, paste, terminal controls and keybinding exceptions. |
| Modal and overlay input | Dialogs, menus, breadcrumbs, Quick Input, notifications, accessible views and suggestions acquire and restore focus through their owners. |
| Extension and merge keys | Register merge actions with their preconditions. Modal editor extensions own mode transitions and status inputs. Preserve selection delivery before the next dependent key. |

Delete the `handle*Key` and `handle*Mouse` forwarding paths and
`InputDelivery.route` as their listeners take over. Remove duplicate capture
and feature-specific blur cleanup from the application loop. Preserve the
terminal limitation that ordinary input protocols may supply only keydown.

**Exit check** — Drive tests from decoded input or DOM events, including
drags outside the original bounds, focus loss, destruction mid-dispatch,
modal quit interception and immediate typing after opening a file. No test
relies on invoking a removed router to simulate user input.

**Progress** — The merge editor registers navigation and toggle actions with
`isMergeEditor` as their precondition. The result pane owns command scope
and model cleanup. Alt-1/2 override tab selection only in that scope. Save
uses the file action. Quick Access installs document listeners once per
controller. A query click reaches the input box during the original mouse
dispatch. The picker takes focus before the next paint. Its container
receives keys when the query is disabled. The picker keeps Ctrl+P for
navigation and resolves the configured Quit binding in capture. Status
entries mount their inputs before paint and capture prompt editing. BreadcrumbsControl registers focus, navigation, selection,
reveal and Escape using the active group’s visibility and focus keys. The
picker focuses its mounted node, lets chord continuations bubble and
releases focus on dismissal. ContextView attaches the picker’s listener
until hide. Outside presses and focus transitions dismiss it. Picker-specific
navigation bindings remain open. Accessible View mounts in ContextView and
receives keyboard, close and embedded editor input there. Notifications use
one mounted list for the center and toasts. Toast hover ends on mouse leave.
The desktop checks the window’s modal layer for dialog and menu capture. KeybindingService listens on the window and respects canceled keys.
EditorDropTarget and PanelPart capture the pointer at press and handle
motion and release outside the source. Single and multi-file comparisons
deliver modal input to the focused side. Text panes listen on the editor
root. Widget presses use the original DOM target through the default action.
Selection delivery follows the cursor event without an input-loop RPC pump.
Vim and Helix status entries capture editing before the next paint and
dismiss on outside presses. Inline suggestion actions use the keybinding
service and editor context. Pending provider cancellation belongs to the
controller. PanelPart targets the active
composite and its focused descendants. The Problems InputBox consumes
editing keys and FilterWidget handles history at that target. The status bar uses the window keybinding listener
and keeps focus on the container after clearing an entry. Image preview
input goes through the registered editor pane. Its fallback opens the
specific pane input in a text editor. The capture owner handles Escape and
blur for tab drags. Context menus attach key, mouse and blur listeners
only while open. The Markdown preview body receives keys and pointer
events on the same listener. Its manager supplies clipboard and click
actions. Image Preview and Extension Details now listen on their bodies.
RegisteredPane no longer has mouse or pointer callbacks. EditorPane still
adapts local input for comparison editors and text editors with headers.
Search Editor uses the mounted query form and checks tab focus. Terminal
editor and panel listeners deliver mouse input to the live instance.
The watermark uses DOM key and pointer events. Window mouse boundaries
reach content and glyph hovers through the editor view and ViewController.
The title bar, status bar, activity bar, sidebar, panel and split dividers
receive pointer samples on their mounted elements. Press focus, leave and
drag feedback belong to the controls. EditorPart listens on each mounted
editor container. EditorGroupView supplies local coordinates, including
for wheel events over inactive groups. A forwarded toolbar event goes
straight to its DOM target. Settings receives bubbling input on the pane
body and leaves button and checkbox activation to the window.
Sidebar list search uses DOM capture. The mounted tab strip and breadcrumb
row handle their own presses and leave events. ModalEditorPart captures
header and edge drags and handles backdrop dismissal. EditorPart updates group indices on grid changes. The empty group receives
focus on its mounted container. Built-in extensions share the window key
registry and the focused text pane handles modal preparation. The editor
view sends keydown through ViewController. Hover consults the resolver
for chord prefixes. The F4 action and wheel cancellation belong to focus
hints. The overlay consumes its committed action on close. Generated
clicks enter the same capture and targeting path as terminal reports.
Opening a composite focuses its mounted body. Sidebar and panel tests
dispatch through the window. List search sees Escape before the fallback
binding for editor focus. A press transfers focus to the target view
before it can open an editor or focus a nested input.
TerminalTabbedView and TerminalEditor receive keys on their mounted
elements. TerminalInstance uses soft dispatch for skip rules and chords.
The host no longer extracts paste ahead of the surrounding keys.
The desktop no longer tests picker or prompt visibility. The built-in
extension host yields reserved shortcuts to the resolver. InputBox and
SCM Graph let unused shortcuts bubble. A decoded paste goes to its
receiving editor in one edit. Shutdown follows the native window request.
`InputDelivery.route`, `dispatchFocusedDomKey` and the global shortcut
prepass have been removed. The terminal loop now owns input dispatch,
suspend handling and frame requests. It drains suspended handlers while
the native bindings are still valid. The document targets the active element or
viewport root. WindowKeybindings keeps its listener across resolver changes.
Each EditorGroupView handles Tab on its mounted container. Text and diff panes apply
native defaults after bubbling, while Markdown and registered panes listen
on their bodies. Multi Diff header controls activate the bound item directly.
The UI window targets pointer capture, the modal backdrop or the hit box
in that order. The host normalizes terminal release reports and passes
window gestures to the queue. [Group event delivery](workbench-shell-inventory.md#group-pointer-and-tab-dispatch)
uses the mounted box. Search results use the mounted editor listener.
Diff and Multi Diff receive the same window event through their mounted
containers. Editor roots convert coordinates to viewport cells and retain
the target. Direct widget tests can still dispatch local samples.

### Phase 7 — Finish process launch and retire the shell

Move `app.main` and `runWindow` responsibilities by lifetime.

1. The CLI handles argument parsing, diagnostics, help, version and headless
   extension management. Keep private Git helper and PTY-host dispatch ahead
   of interactive setup. Headless invocations never enter raw mode.
2. The application resolves profile and workspace paths, prepares launch
   configuration and manages window creation and reload. Service owners
   handle extension discovery, workspace restoration, editor requests and
   backup recovery. Apply launch-only requests once.
3. The renderer bootstrap starts the shared window runtime and desktop
   startup sequence. Register transport readiness and lifecycle callbacks.
   Preserve probe leftovers, keyboard source selection, terminal restoration
   on failure and suspend/resume.
4. Keep the window alive through vetoes and asynchronous shutdown joins.
   Persist session state while its services are valid. Cancel pending tasks,
   dispose listeners and services, and release the document and terminal
   session. Keep external-editor invocation identity and exit status across
   reload. A veto leaves the existing window usable.

**Progress** — The CLI/launch prelude, profile and log setup, private Git and
PTY-host dispatch, `--editor` invocation identity and the reload loop moved
from `src/tui/app.zig` into `src/vs/code/electron-main/app.zig`. The executable
installs the `std.log` hook from `src/vs/platform/log/common/processLog.zig`.
It calls the `src/vs/code/electron-main/main.zig` entry with the launcher
supplied by `src/vs/workbench/electron-browser/desktop.main.zig`; no
production code reaches `src/tui/` any more. `runWindow` owns terminal startup, launch options
and session orchestration. `TerminalHostLoop.run` handles readiness, input
batches and presentation. It joins handlers before returning to a single
desktop finish path. NativeWindow observes completed shutdown and releases
its editor wait subscription. WindowExtensionHost now starts and cancels the local
process through ExtensionHostRuntime or the catalog fallback. ModalExtensions in
workbench.desktop.main owns the mutually exclusive Vim and Helix
runtimes. The desktop still owns discovery, consumer cleanup and final
host disposal. The restart tests use the same asynchronous start path as
the application.

Migrate test constructors and build references before deleting their targets.
Remove `workbench.zig` after its last runtime, render and input consumer.
Remove `workbenchWindow.zig` after the final concrete field, test constructor
and import disappear. Remove `app.zig` after executable startup no longer
delegates to it. Keep changes buildable even if the last deletions land
together.

### Phase 8 — Migrate the two pager components independently

Keep each component functional until its replacement passes its own tests.
Use two distinct changes. The CLI selects pager mode and delegates. Keep
both implementations out of `main.zig` and `app.zig`.

#### A. Streaming pager

**Progress** — Generic piped-stdin detection and passthrough streaming now live
in `src/vs/platform/environment/node/stdin.zig` with focused tests. The
streaming pager session moved from `src/tui/pager.zig` to
`src/vs/workbench/contrib/files/browser/pager.zig`, where the files
contribution binds the text model, editor and window-queue services; the
split-UTF-8, escape sequence and patch highlighting tests moved with it.
The platform reader now supplies both the initial block and later reads.
The late comparison case in `app.test.zig` switches to an untitled editor
before the window delivers EOF.
The pager module is retired from `src/tui/`. Installed macOS PTY checks
covered early output, split UTF-8, EOF and pending-read cancellation.


- Put generic piped-stdin detection and streaming in
  `vs/platform/environment/node/stdin.zig`. Keep controlling-terminal access
  in `ui/`. Preserve noninteractive passthrough and empty-input behavior.
- Keep the Minecode pager session separate from byte transport. Bind it
  through the files contribution to text model, editor and wait services.
  Append decoded chunks to the generated document, preserve split UTF-8
  sequences and cancel pending reads on close.
- On EOF, request a comparison only for candidate input. Keep the original
  text visible until the requested comparison is active. If the user moved
  away, a late result must not change focus. Release model references and
  wait subscriptions with the session.
- Test streamed text before EOF, split characters, cancellation, fallback,
  broken pipes and return to the invoking process. Then retire `pager.zig`.

#### B. Git patch handling

- Keep patch interpretation as a separate Git-owned component. Place Git
  object reads and patch reconstruction with the built-in Git implementation
  under `src/extensions/git/`. Expose a typed comparison result containing
  original and modified paths, snapshot contents and optional commit label.
  Keep this path usable without a running JavaScript extension host.
- Preserve offline local blob lookup, hunk validation, renames, additions,
  deletions and commit metadata. Use the patch's object identities even if
  the working tree or index changes. Unsupported input falls back to text.
- The pager consumes the result through editor services. Open a normal diff
  for one file and transient Multi Diff for several. Preserve the original
  commit message for `git show`. Closing the comparison returns control to
  Git. The parser never controls the terminal or opens an editor.
- Test the parser independently and verify real `git diff` and `git show`
  through the installed application. Then retire `pagerDiff.zig`.

**Progress** — `pagerDiff.zig` is retired. The patch parser and snapshot
reconstruction now live in `src/extensions/git/src/patch.zig` with their
independent parser tests, and the pager consumes that typed result. The
[installed Git pager case](../scripts/e2e/cases/git-pager.e2e) exercises a
real one-file diff, a two-file diff and a commit with a pure rename. It
checks visible comparisons, Helix motion on both sides and caller exit.

These two components contain product behavior with no exact upstream equivalent.
Identify the adaptation in the corresponding owner header and design notes.
Do not claim upstream implements Minecode's pager protocol.

## Architecture checks and test migration

Make each checker change in the same change as the corresponding migration.

- [x] Replace the `saw_native` requirement in
  [check-workbench](../scripts/check-workbench.zig). Allow the desktop
  composition owner to construct the portable Workbench. Remove the old
  window edge from [the import list](../scripts/workbench-imports.txt) and
  update [checker fixtures](../scripts/check-workbench-fixtures.zig).
  Keep strict feature, layer, cycle, framebuffer and test discovery checks.
  `DesktopMain.createWorkbench` calls `PortableWorkbench.init` directly.
  The composition edge belongs to that owner. The checker no longer requires a
  terminal-window file to exist.
- [x] Check the production import graph from `src/main.zig` for reachable
  `src/tui/` sources. Add negative fixtures for a transitive TUI dependency,
  a feature import in portable Workbench and a reintroduced shell. Keep
  test-only imports distinguishable. Review ownership manually as well.
  Checker fixtures cover a transitive `src/tui/` dependency, a feature import
  from the portable Workbench, and an inline-test-only import that stays
  allowed. The production exception list is empty.
- [x] Use the production bootstrap for TUI, extension-host and Git fixtures,
  benchmarks and golden frames. `workbenchTestServices.TestWindow` shares
  `initUiWindow` and `DesktopMain.open` with production and supplies its
  editor-view factory. Disposal, injected-service and startup-order tests
  enter `DesktopMain.createWorkbench` and stop before `startup` where needed.
  The missing-parent regression covers the storage handoff on failure.
- [x] Move owner-specific cases into their matching upstream test paths and
  register them in the owning layer roots. Preserve terminal integration
  scenarios and all existing behavior assertions.
  The mounted merge command, retry and disposal case runs through
  `mergeEditorSession.test.zig`. Layout tests cover comparison precedence.
  The TUI root instantiates 11 Problems cases in `markersView.test.zig`,
  18 Search cases in `searchView.test.zig` and 26 more Git extension
  cases in `extensions/git/src/test/smoke.test.zig`. Git fixtures use
  the real window queue and temporary repositories. Tests for generic
  sidebar title actions stay separate. The two SCM list lifetime and
  Escape cases now exercise first open and remount in `viewsService.test.zig`.
  Mounted query controls, independent Search Editor startup and the
  submission label event run in `searchEditorModel.test.zig` through the
  TUI root. Side-by-side and diff input lifetimes run in their respective
  `test/browser/parts/editor/` suites through the workbench root.
  The composite bar and pane composite lifecycle cases now run from
  `compositeBar.test.zig` and `paneCompositePart.test.zig` in the
  workbench root. The mounted focus, visibility and Outline lookup
  cases run from `services/views/test/browser/viewsService.test.zig`
  through the shared TestWindow factory. Mounted notification center,
  toast and link cases run in `notificationsList.test.zig` from the TUI
  root. The Settings modal's restoration, group selection, tabs and
  transfer cases use `services/editor/test/browser/modalEditorGroup.test.zig`.
  The mounted move event case in `editorGroupsService.test.zig`
  checks source and destination membership before opening, including
  the reverse move and the absence of move events on copies and reorders.
  The mounted file-open and side-group cases use
  `services/editor/test/browser/editorService.test.zig`. They cover
  pending target identity, focus preservation through completion and
  editor service bindings on both diff sides and copied views. The mounted
  F4 and word-hint cases now live in `contrib/hints/test/browser/hints.test.zig`,
  including Activity Bar focus restoration after Escape.
  The TUI root instantiates 11 mounted label, overflow, menu, focus,
  selection and pinning cases in
  `test/browser/parts/editor/multiEditorTabsControl.test.zig` and eight
  drag and drop cases in the adjacent `editorDropTarget.test.zig`.
  Standalone tab cases stay in the workbench root. Git startup uses
  `TestWindow.initWithOptions` and the modal group fixture renders
  through its UI window. The same TUI root runs 21 Settings editor cases in
  `settingsEditor2.test.zig` and three Settings JSON renderer lifecycle
  cases in `preferencesContribution.test.zig`. The Markdown extension
  owns 12 mounted preview cases in `src/test/preview.test.zig`. Eight
  mounted cases follow `diffEditorCommandsService.test.zig`. The five
  restored Multi Diff scenarios follow the SCM resolver, input, file list
  and layout debug suites. All 25 still use the TUI root and desktop test
  window. The image editor, viewer and media input suites now own five
  more cases plus a new fallback button test. The
  [mounted test classification](workbench-shell-inventory.md#mounted-test-classification)
  at `455f83f55` identifies 222 candidates for owner review and 89 likely
  integration tests by name. The next batch moved 56 candidates to six
  suites. Through `667735ddc`, a further 78 have moved, including
  one watcher case initially classified as window integration.
  The last 70 moves bring the total to 204 at `12be5829d`.
  The inventory records why the other 107 cases stay in the window suite.
- [x] The benchmark default and help use `src/vs/workbench/browser/workbench.zig`.
- [x] Run the before/after comparison with the same fixed baseline input.
- [x] Update [design](design.md), [terminal UI](terminal-ui.md), the
  [workbench audit](workbench-audit.md), [ownership notes](workbench-contribution-ownership.md),
  [shell inventory](workbench-shell-inventory.md) and [view audit](view-audit.md).
  The original contribution CSVs remain historical snapshots.

## Verification and release criteria

Batch focused layer checks across related commits. Use the checkout's Zig 0.17
toolchain and root cache. Check free disk space before and after large builds.

```sh
zig build check
zig build check-tests
zig build check-workbench
zig build ui-test
zig build test
zig build
```

Follow the [installed E2E guide](../scripts/e2e/README.md) for host
prerequisites. Run the offline suite against a fresh install. Syntax checking
alone does not exercise the application.

```sh
npm ci --prefix host
zig build test-extension-host
zig build test-e2e-runner
zig build test-e2e -- --check --suite all
prefix="$(mktemp -d)"
zig build test-e2e-local --prefix "$prefix" -- --suite offline
```

| Scenario | Required evidence |
| --- | --- |
| Startup and editing | Empty, single-file and workspace launches. Verify a visible cursor, immediate typing, save and reopen. |
| Layout and capture | Resize viewport, outer and group sashes. Reorder and transfer tabs. Release outside the original part and cancel on blur. |
| Views | Explorer, Search, Problems and SCM headers, rows, filters, actions and keyboard focus. Verify selection after asynchronous changes. |
| Overlays and bindings | Quick Input, breadcrumbs, dialogs, notifications, context menus, chords, Tab and Escape. Verify focus returns and keys execute once. |
| Extensions | Vim, Helix, Markdown, language features, extension-host restart and active input ownership. |
| Terminal and tasks | PTY output, exit, paste, split, move, task reuse, suspend/resume and cleanup with no orphan child processes. |
| Recovery | Dirty close cancellation, delayed save, hot exit, reload, external-editor return status and startup failure. |
| Pager | Plain streamed text, real single-file diff, multi-file diff and commit comparisons. Verify both headers and contents. |

Add missing PTY cases alongside the [existing scripts](../scripts/e2e/cases/).
Record actual commands, platform, revision, results, skips and unresolved
failures. Verify Linux, macOS and Windows, including ConPTY and POSIX-specific
paths. Compare startup, input latency, frame allocations and idle CPU using
the same workload and build settings. Investigate regressions before closing
the corresponding phase.

### Local verification on 2026-12-16

Working tree based on `f5fb96bf2`, pinned VS Code `e31c2e52`, macOS arm64,
Zig 0.17.1. All commands below exited successfully. Zig counts only test
steps it ran, so the two suite totals overlap.

| Command or scenario | Observed result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner -j4 --summary all` | 173/173 build steps. The preceding UI and runner execution passed 598 tests and skipped one. |
| `zig build test test-extension-host -j3 --summary all` | 170/170 steps, 5,134 passed and 105 skipped, including 42 extension-host tests passed and two skipped. Other layers used cached results. |
| `zig build test test-extension-host -Dtest-workers=4 -j4 --summary all` | 170/170 steps, 9,381 passed and 136 skipped. This reran all six main layers, including 2,347 TUI tests passed and 95 skipped. The extension host and standalone suites used cached results. |
| `zig build`, `npm ci --prefix host --no-audit --no-fund` and `zig build test-e2e -- --check --suite all` | Default build and dependency installation succeeded. All 173 scripts validated. |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline` | 81 passed, zero failed on a fresh install, including the expanded Git pager case. |
| Separate installed `--pager` PTY check | Saw text before EOF and a split UTF-8 character in later output. Both cancellation with an open writer and normal EOF returned zero after quit. Empty input and redirected output preserved the input bytes. |

The extended pager test initially produced a read-only warning on Helix
motion in the single-file comparison. The ordinary diff now uses the same
focused control as Multi Diff. The extension-host suite also exposed fixture
references to theme fields moved into the theme controller. Both were
corrected before the successful runs above.

### Local verification after image input migration

At `fe420f8ee` on 2026-12-16, macOS arm64, Zig 0.17.1 Debug, with
`host/node_modules` installed and the same VS Code pin, the following passed.

| Command or scenario | Observed result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j4 --summary all` | 218/218 build steps, 5,136 tests passed and 105 skipped. The totals exclude cached layers. |
| `zig build -j3 --summary all` | 392/392 steps |
| `zig build test-e2e -- --check --suite all` | 173 scripts validated |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline` | 81 passed and zero failed on a fresh install, including `git-pager` |
| Separate installed `--pager` PTY | Early display before EOF, a split UTF-8 character and later chunks worked. Quit after EOF and quit with an open pipe both returned zero. Empty input and redirected output were byte-exact. |

The first full run during the sidebar changes failed one extension tree
test. Fixtures that remounted their tree at the document root now render
through the workbench window and use the mounted body bounds. Regression
tests reproduced a hidden Problems filter receiving Debug Console keys and
the status bar losing DOM focus on the first Escape before the fixes.

### Part presentation comparison on 2026-12-16

Compared `77bfe5bd2` with `8c6a29a17` on macOS arm64 using Zig 0.17.1
Debug, the same pinned submodules and a single external copy of the old
entry point. Both `bench-open` runs passed all 35 tests.

```sh
git show 77bfe5bd2:src/tui/app.zig > "$fixture/app.zig"
zig build bench-open -Dbench-file="$fixture/app.zig" -j3 --summary all
```

| Workload | Baseline | Part-owned presentation |
| --- | ---: | ---: |
| Startup through first frame | 125,622 µs | 129,912 µs |
| Startup allocations / requested bytes | 28,969 / 26,055,199 | 28,796 / 25,451,431 |
| First frame allocations / requested bytes | 1,413 / 2,741,058 | 1,413 / 2,741,058 |
| Ten scrolls, allocations / requested bytes | 3,174 / 2,653,653 | 3,174 / 2,653,653 |
| Ten cursor moves, allocations / requested bytes | 5,241 / 1,112,588 | 5,242 / 1,112,860 |
| Three edits, allocations / requested bytes | 3,388 / 1,202,110 | 3,388 / 1,202,110 |
| Open through disposal, allocations / final live bytes | 24,774 / 0 | 24,804 / 0 |
| Best edit frame / best scroll | 3,931 / 2,938 µs | 3,883 / 3,021 µs |

The full runs overlapped with other builds. The startup test discovers
extensions relative to the working directory. The baseline initially
scanned the upstream tree while the current checkout had staged extensions,
so those startup totals are diagnostic only. The file workload had the same
input bytes. Both disposal checks finished with zero live bytes.

### Installed PTY comparison on 2026-12-16

This historical run used a baseline without the extension host bundle.
See the matched installed comparison below.

Compared `77bfe5bd2` with `fe420f8ee` in four fresh-profile launches per
build, ordered ABBA twice, after compilation finished. Both used the same
Debug settings, 120 × 28 PTY, xterm-256color and the fixed file above.
Measured from fork to the first source text, and from writing each arrow
to the cursor-show sequence in the response. Each process handled 20
alternating Right and Left keys, with a 40 ms pause between responses.

| Median or range | Baseline | Image input revision |
| --- | ---: | ---: |
| First visible source, median (range) | 406 ms (403–416) | 438 ms (399–465) |
| Median of per-run median cursor latency | 15.34 ms | 15.88 ms |
| Main process CPU over four settled seconds, range | 0–0.01 s | 0–0.01 s |
| Idle PTY output | 0 bytes | 0 bytes |

An earlier two-second window included startup work. The repeat waited
5.2 seconds after the first text before measuring CPU. Separate macOS
samples showed blocked waits in both builds. One initial harness check
examined process exit immediately after PTY closure. The repeat allowed
the process to exit and verified all eight exit statuses. The higher
startup median and spread warrant further investigation.

### Matched startup comparison on 2026-12-16

The repeat used the same fixture and Debug settings as the part comparison.
Each revision built `bench-open` with `-Dbench-filter=benchmark: startup`.
Both tests passed at each revision. The cached benchmark executables ran
from the same working directory with the same staged extensions, seed
`0x42` and no concurrent builds. Each comparison used ABBA three times,
giving six samples per revision.

An initial repeat against `2e91a8274` measured 112.22 ms at the baseline
and 116.21 ms after the context-key change. The latter requested 25,973,893
bytes. Allocation tracing found repeated default keybinding table builds
during menu context changes. The stack passed through
`Menu.onContextChange`, `MenuService.buildGroups` and
`KeybindingsRegistry.getDefaultKeybindingsForOS`. Menus now request
shortcut labels when displayed.

| Median | `77bfe5bd2` | `769e96740` |
| --- | ---: | ---: |
| Workbench creation and file open | 66,300 µs | 61,514.5 µs |
| First frame | 29,428 µs | 28,218.5 µs |
| Startup through first frame | 112,051.5 µs | 105,034.5 µs |
| First frame allocations / requested bytes | 2,275 / 3,112,319 | 1,461 / 2,897,132 |
| Startup allocations / requested bytes | 28,767 / 25,429,916 | 28,758 / 23,150,477 |
| Live bytes after first frame | 15,221,337 | 14,924,130 |
| Live bytes after disposal | 0 | 0 |

Both extension scans requested 7,907,818 bytes. The first baseline launch
took 191,908 µs and is included in the sample. These results describe
the local Debug benchmark up to the menu revision. The installed process
and interactive latency measurements use a separate workload.

### Local verification after pane input migration

At `6876a2f12` on 2026-12-16, macOS arm64, Zig 0.17.1 Debug, pin
`e31c2e52`, using the previously installed host dependencies.

| Command or scenario | Observed result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j4 --summary all` | 218/218 steps, 5,137 passed and 105 skipped. Counts exclude cached results. The earlier run at `7ec9889c4` executed more layers, with 10,615 passed and 140 skipped. |
| `zig build -j3 --summary all` | 392/392 steps |
| `zig build test-e2e -- --check --suite all` | 173 scripts validated |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline` | Fresh install, 81 passed and zero failed. Includes the single and multiple file comparisons and real Git show in `git-pager`. |
| Separate installed `--pager` PTY | Early output before EOF, split UTF-8, later chunks, quit with a pending read, normal EOF and quit all passed. Empty and redirected input were byte-exact. |

The original installed comparison used a baseline without the runtime
bundle. See the corrected comparison below for matched measurements.

The installed PTY comparison repeated the same ABBA sequence twice
against `77bfe5bd2` with four fresh launches per build. All eight exited
successfully. Timings include process startup and terminal negotiation.

| Installed PTY | `77bfe5bd2` | `6876a2f12` |
| --- | ---: | ---: |
| First visible source, median (range) | 423 ms (366–517) | 432 ms (381–436) |
| Median cursor latency in each run, ms | 15.81, 2.75, 16.17, 16.39 | 2.93, 2.52, 15.56, 15.84 |
| Main process CPU 1.2–5.2 seconds after first text | 0.23–0.44 s | 0.19–0.27 s |
| Main process CPU over next four seconds | 0.00 s | 0.00 s |
| Output over those four seconds | 0 bytes | 0 bytes |

The settled CPU values are at the precision of macOS `ps`. Both builds
had a mix of fast and slow input runs. The startup ranges overlap and
these samples do not establish an installed latency improvement.

### Local verification after Git, editor lifecycle and picker changes

At `b3a1cbd26`, macOS arm64, Zig 0.17.1 Debug, 2026-12-16. Same pin and
host dependencies as the pane input run.

| Command or scenario | Observed result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j4 --summary all` | 218/218 steps succeeded, 8,277 passed and 118 skipped, excluding cached results |
| `zig build -j3 --summary all` | 392/392 steps succeeded |
| `zig build test-e2e -- --check --suite all` | 174 scripts validated |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline` | 82 passed, zero failed on a fresh install, including Git diff and show, merge result and Quick Input |
| Separate installed PTYs | Plain pager passthrough, early output, split UTF-8, cancellation, EOF and quit passed. Both merge choices saved the expected text and left the source files untouched. |

The first installed run exposed a nested dispatch on query clicks.
The original mouse event now reaches the mounted input box. The initial
merge run also exposed an Alt-1 collision with tab selection. The merge
actions now take precedence inside the active result pane. The installed
regression case checks both saved results and all three input files.

### Matched installed performance on macOS

The initial comparison measured 418.2 ms versus 435.7 ms to visible
source. The baseline lacked `lib/minecode/extensionHost.mjs`. In twelve
launches per build, the median interval from the workspace/Git log entry
to extension host startup was 0 ms for that baseline and 21 ms for the new
install. Those launches compared different workloads.

The repeat used the same installed `lib` and `share` trees with each Debug
binary. The host sources were identical. In twelve launches per build,
the median interval for the same host stage was 25 ms for the baseline and
21 ms for the new build. The corresponding first-frame log times were
384.5 and 375.5 ms. These are internal elapsed times, excluding process
launch and the startup of any child that continues past the first frame.

A separate PTY run repeated ABBA and BAAB twice with eight fresh profiles
per build. The timer started before process launch. Each run measured
20 alternating arrow keys until the cursor appeared. CPU samples cover
1.2–5.2 and 5.2–9.2 seconds after source first appeared. The first two rows
report medians and ranges. All sixteen processes exited successfully.

| Installed PTY | `77bfe5bd2` | `b3a1cbd26` |
| --- | ---: | ---: |
| First visible source, ms | 432.6 (428.5–435.7) | 423.6 (419.0–443.1) |
| Median arrow response per run, ms | 15.78 (8.40–16.40) | 15.51 (10.84–16.10) |
| Early CPU, s | 0.25–0.41 | 0.22–0.35 |
| Settled CPU, s | 0.00–0.01 | 0.00–0.00 |
| Maximum settled output, bytes | 0 | 0 |

These samples include terminal negotiation and do not establish a latency
improvement. Frame allocation measurements above cover the earlier menu revision.

### Local verification after breadcrumb and host startup changes

At `e35c637da`, macOS arm64, Zig 0.17.1 Debug, 2026-12-16. Same pin,
build commands and offline suite as the Git and editor lifecycle run.

| Check | Observed result |
| --- | --- |
| Full local suite | 218/218 build steps, 2,412 passed and 98 skipped excluding cached results. Includes 43 extension-host passes and two skips. |
| Workbench and TUI at `b2daf4483` | 125/125 steps, 5,108 passed and 103 skipped. The palette snapshot covers empty and editing states. |
| Default build and script validation | 392/392 build steps and 174 scripts validated |
| Fresh installed offline suite | 82 passed, zero failed, including Git diff and show |
| Separate installed PTYs | Empty and redirected input, early chunks, split UTF-8, cancellation and EOF passed. Both merge choices saved the expected result, with all sources untouched. |

The extension restart tests start the host asynchronously, wait for command
registration, then exercise veto and restart. Additional tests check that
an empty inventory attaches only once and that shutdown cancels a pending
catalog start before the dispatcher delivers its completion.

Linux, Windows/ConPTY and the remaining routing, preparation and activation
work are open.

### Window presentation and pointer checks on 2026-12-16

At `925df6cdc` on macOS arm64 with Zig 0.17.1 Debug and the same pin,
the full command from the Git and editor lifecycle run completed 218/218
steps. Uncached tests reported 6,037 passes and 109 skips including 43
extension host passes and two skips. An earlier run timed out waiting for
the workbench runner. Its same-seed repeat and this later run succeeded.

The default build completed 392/392 steps. All 175 scripts validated.
All 83 installed offline cases passed, including real Git diff and show.
The new window-bars case uses a right sidebar and horizontal activity bar.
It opens Manage and Settings, invokes the indentation picker, checks
entry focus by reopening it with Enter, returns to the editor with Escape,
then verifies the caret, typing and saved bytes. The runner's pane locators
assume borders on row zero. With the extra title row the case checks the
whole screen for file text and scopes the picker and status assertions.

Separate installed PTYs passed empty and redirected input, display before
EOF, split UTF-8, cancellation during a pending read and final EOF.
Both merge choices saved the expected result with unchanged source files.
These checks cover local macOS behavior. Linux, Windows and online cases
remain unverified.

### Matched Debug startup through the divider migration

The same two startup benchmark tests passed at `5ea5c564c`. The benchmark
uses a fixed file and explicitly refreshes the text view before presenting
the first frame in both builds. This isolates the existing benchmark from
the installed loop change. Six samples per build used ABBA three times,
seed `0x42`, identical staged extensions and no concurrent builds.

| Median | `77bfe5bd2` | `5ea5c564c` |
| --- | ---: | ---: |
| Workbench creation and file open | 66,231.5 µs | 61,677.5 µs |
| First frame | 29,402 µs | 28,074.5 µs |
| Startup through first frame | 111,511 µs | 105,181.5 µs |
| First frame allocations / requested bytes | 2,275 / 3,112,319 | 1,461 / 2,898,028 |
| Startup allocations / requested bytes | 28,767 / 25,429,916 | 30,188 / 23,267,111 |
| Live bytes after first frame | 15,221,337 | 14,945,303 |
| Live bytes after disposal | 0 | 0 |

Startup ranged from 110,488 to 212,395 µs and 104,574 to 180,966 µs
respectively. The extension scans each requested 7,907,818 bytes.
Workbench creation and file open accounted for 2,235 additional allocation
calls. First paint saved 814 calls. Overall the newer build made 1,421
more allocations and requested 2,162,805 fewer bytes. The cause of the
extra calls is still open.

### Installed PTY comparison after editor hit testing

The matched installed protocol above ran again at `925df6cdc`. Both
Debug installations had identical `lib` and `share` trees. ABBA then BAAB
twice gave eight fresh profiles per revision with no build running.

| Measurement | `77bfe5bd2` | `925df6cdc` |
| --- | ---: | ---: |
| First source text, median ms (range) | 433.70 (394.43–555.84) | 424.76 (385.13–427.82) |
| Median per-run arrow response, ms (range) | 15.45 (13.07–16.91) | 15.65 (13.98–16.78) |
| Early CPU, s | 0.23–0.35 | 0.21–0.35 |
| Settled CPU, s | 0.00–0.01 | 0.00–0.01 |
| Settled output | 0 bytes | 0 bytes |

All 16 processes exited cleanly. The first baseline launch took 555.84 ms
and is included. These overlapping samples do not establish a response
time improvement.

### Local verification after SCM and mounted editor input

At `87bedeb0f` the offline run passed 82/83 cases. Breadcrumbs timed out
opening the file picker. A rerun in isolation passed. Two new tests
reproduced a gap between replacing the symbol suffix and painting the
next frame. The retained file item lost its hit target during that gap.
Both failed before the fix and passed afterward. The PTY recording alone
cannot establish whether that gap caused the original timeout.

At `6c9b5c9ad` on macOS arm64 with Zig 0.17.1 Debug, the full command
above with seed `0x293` completed 218/218 steps. The runner reported
5,825 passes and 119 skips, excluding cached results. The default build
completed 392/392 steps. All 175 scripts validated. A fresh installation
passed all 83 offline cases including breadcrumbs, Git diff and Git show.
Separate PTYs passed empty input, byte preservation, streaming before EOF,
split UTF-8, pending read cancellation and EOF. Both merge choices saved
the expected bytes and left the inputs unchanged. Online cases, Linux
and Windows remain unverified.

### Language and file lifecycle verification on 2026-12-16

At `dfe387055` on macOS arm64 with Zig 0.17.1 Debug, the full command
above completed 218/218 steps. Uncached tests reported 8,289 passes and
119 skips. The default build passed 392/392 steps and all 175 scripts
validated. The fresh offline installation passed 83/83 cases. Separate
installed PTYs verified streaming, cancellation, EOF, split UTF-8,
redirected bytes and both merge choices with unchanged source files.

The Markdown workspace addition and unmounted JSON activation regressions
each failed before their fix. Additional tests cover diagnostics before
activation, correlated watcher isolation and parent deletion. Two reload
fixtures initially supplied relative watcher paths. They now open by
relative path and deliver absolute disk paths, like the native provider.
The prior performance comparisons predate these changes.

### Overlay input verification on 2026-12-16

At `8e005edfb` on macOS arm64 with Zig 0.17.1 Debug, the full command
above completed 218/218 steps with 10,653 passes and 141 skips excluding
cached results. The default build passed 392/392 steps. All 175 scripts
validated. The first offline run passed 82/83 cases during the full
build. The workspace extension case timed out waiting for the saved
bracket edit. It passed three isolated runs. The full offline rerun
passed 83/83 using the same installation and four workers. The cause
of the initial timeout is undetermined. Separate installed PTYs passed
byte-exact redirection, streaming before EOF, split UTF-8, cancellation,
EOF and both merge choices with unchanged source files.

Tests exposed three ownership problems. Directly mounted Settings panes
must still receive pane input. The first breadcrumb title layout must
preserve picker focus. A listener that closes an overlay during presentation
must cancel its pending callback safely. The UI regression also catches a
new callback firing in the same frame. The standalone run passed 602 tests
with one skip.

The matched Debug protocols above produced these measurements with no
concurrent build. Both installed revisions had identical lib and share trees.

| Measurement | `77bfe5bd2` | `8e005edfb` |
| --- | ---: | ---: |
| Startup through first frame, median µs, six samples | 112,347.5 | 106,790 |
| Allocations through first frame | 28,767 | 30,189 |
| Requested bytes through first frame | 25,429,916 | 23,269,019 |
| Live bytes after disposal | 0 | 0 |
| Installed first source text, median ms (range) | 434.49 (430.23–548.88) | 423.53 (383.83–480.95) |
| Median per-run arrow response, ms (range) | 13.78 (2.98–16.50) | 15.04 (5.42–16.15) |
| Settled CPU, s | 0.00–0.01 | 0.00–0.01 |
| Settled output | 0 bytes | 0 bytes |

The extra 1,422 allocation calls break down into 2,237 more in workbench
creation and file open and 815 fewer in first presentation. The installed
comparison includes all eight fresh profiles per build. All 16 exited
cleanly. Arrow timing ranges overlap. The samples cannot establish a
latency improvement or explain the allocation increase. Online fixtures,
Linux and Windows remain unverified.

### Editor input verification on 2026-12-16

On macOS arm64 with Zig 0.17.1, `9a05ea881` passed all 218 combined
steps (10,653 tests passed and 141 skipped), 392 default build steps and
176 script validations. Only 82 of 84 installed offline cases passed.
Sticky Scroll and Suggest stopped mouse-down propagation before the editor
could remember a widget press. The focused regression in
`src/tui/workbench.test.zig` received zero clicks instead of one.

At `11114dbd1` the editor records widget presses during capture and keeps
selection defaults on bubble. Native activation controls still receive a
single window click. Both focused tests and both installed cases passed.
The full rerun used the commands above with four test workers and four
build jobs for the combined steps, three jobs for the default build and
a fresh install prefix for offline tests.

- All 218 combined steps succeeded. Zig reported 7,411 passing tests and
  116 skips across the suites it reran. Cached steps account for the
  difference in reported totals. All 392 default steps succeeded.
- All 84 installed offline cases passed, including Git pager, inline
  suggestions, Sticky Scroll and Suggest.
- Separate PTY checks passed for early streaming, subsequent chunks,
  split UTF-8, EOF and cancellation during a pending read. Empty input and
  byte-exact redirection passed. Both merge choices saved the expected
  result, left the sources untouched and exited cleanly.

The matched Debug protocol above gave these results on a quiet build tree.
The benchmark explicitly refreshes the active view. Installed timings
exercise the ordinary window loop. Both installs had identical library and
extension assets.

| Measurement | `77bfe5bd2` | `11114dbd1` |
| --- | ---: | ---: |
| First frame median µs, six samples | 115,203.5 | 109,106 |
| Allocations through first frame | 28,767 | 30,240 |
| Requested bytes through first frame | 25,429,916 | 23,306,255 |
| Live bytes after disposal | 0 | 0 |
| Installed first source text, median ms (range) | 434.13 (401.69–560.92) | 422.41 (387.66–544.10) |
| Median per-run arrow response, ms (range) | 5.85 (2.91–14.39) | 11.53 (2.72–15.59) |
| Settled CPU, s | 0.00–0.01 | 0.00–0.01 |
| Settled output | 0 bytes | 0 bytes |

All 16 fresh profiles exited cleanly. Workbench creation and file open
added 2,288 allocations while first presentation used 815 fewer. The
arrow median rose by 5.68 ms in this sample. Its spread and the variation
between baseline runs warrant further measurement. These results do not
establish a speedup. Online fixtures, Linux and Windows remain unverified.

### Repository, Search Editor and mouse verification on 2026-12-16

On macOS arm64 with Zig 0.17.1 the Changes view shortcut checks passed
at `ffe4d5830`. Without a manual refresh callback, staging a selected
range through the diff gutter left zero staged rows instead of one.
`2ed7eebd3` moved the update into the repository operation. Both staged
and remaining working changes were visible on return. Search Editor
focus failed before another paint, then passed at `8d2b128f4`. The new
installed case passed on `11114dbd1` and `7b9b5c29d`, including opening
the second query's match on line four.

The first offline run at `7b9b5c29d` passed 84 of 85 cases. The Settings
JSON hover assertion at line 40 passed on retry but failed in four of six
repeats at `11114dbd1` and three of six at `7b9b5c29d`. A diagnostic
build showed the expected wrapped position with both text focus and
caret visibility false. The handler omitted the focus and cancellation
step from `MouseHandler._onMouseDown`. The new default-prevention check
failed before `307d12bb4`. With that change all ten repetitions of the
isolated click passed, as did the complete hover script, all 85 offline
cases and 141 combined steps (7,365 passed and 114 skipped). These steps
used `check check-tests check-workbench test-editor test-tui test-workbench
-Dfast-dev -j4 -Dtest-workers=4`. Installed tests used a fresh Debug build.

The longer installed PTY comparison used the same interleaved fresh
profiles as above with 64 arrow presses per profile and deterministic
30–66 ms gaps. Library and extension trees matched. All 16 exited cleanly.

| Measurement | `77bfe5bd2` | `307d12bb4` |
| --- | ---: | ---: |
| First source text, median ms | 429.80 | 425.32 |
| All 512 arrow presses per build, median ms | 14.33 | 14.72 |
| Arrow response p95, ms | 22.16 | 21.29 |
| Median of the eight per-profile medians, ms | 14.90 | 14.58 |
| Settled CPU, s | 0.00 | 0.00–0.01 |
| Settled output | 0 bytes | 0 bytes |

This run did not reproduce the earlier large difference in medians.
The comparison spans multiple changes and cannot isolate their costs.

### Mounted pane and Quick Input checks on 2026-12-16

The first pointer migration exposed a duplicate Multi Diff toolbar action
and a lost hover selection. With window event provenance at `7955e010f`,
a forwarded event bypasses the outer pane's coordinate conversion. The
standalone UI run passed 603 tests and skipped one. Settings still sent
its initial press back to the window, causing recursion. Moving handling
to its mounted body exposed default focus and checkbox timing failures.
At `6ee7f7764` all 138 steps of `check check-tests check-workbench test-tui
test-workbench -Dfast-dev -j4 -Dtest-workers=4` passed (5,121 tests
passed and 104 skipped). The Multi Diff case stages from the window and
unstages from the embedded control.

The following runs used macOS arm64 and Zig 0.17.1 at `6fe7fa111`.

- `zig build check check-tests check-workbench ui-test test-e2e-runner
  test test-extension-host -Dtest-workers=4 -j4 --summary all` passed
  218 of 218 steps with 10,052 tests passed and 140 skipped.
- `zig build -j3 --summary all` passed 392 of 392 steps.
  `zig build test-e2e -- --check --suite all` validated 177 scripts.
- `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite
  offline` passed 85 of 85 against a fresh Debug install, including
  Search Editor, Settings JSON hover and Git pager.
- Separate installed PTY probes verified initial display while stdin was
  open, later chunks, split UTF-8, EOF and cancellation with a read pending.
  Empty input and byte-exact passthrough passed. Both merge choices and
  save produced the expected result without changing the source files.
  Both sessions quit cleanly.

The full run is local. Online cases, Linux and Windows remain unverified
for this revision.

### Matched Debug measurements at `6fe7fa111`

The startup fixture and seed were identical for six interleaved runs of
each revision. As above, the benchmark explicitly refreshes the active
view. A separate installed PTY run used the ordinary input loop, eight
fresh profiles per revision and 64 arrow presses per profile. Library
and extension trees matched. All 16 sessions exited cleanly.

| Measurement | `77bfe5bd2` | `6fe7fa111` |
| --- | ---: | ---: |
| First frame median µs (range) | 118,636 (115,496–215,618) | 112,818.5 (110,844–119,596) |
| Allocations through first frame | 28,767 | 30,241 |
| Requested bytes through first frame | 25,429,916 | 23,306,567 |
| Allocations in first frame alone | 2,275 | 1,460 |
| Live bytes after disposal | 0 | 0 |
| First source text, median ms (range) | 429.94 (417.42–583.59) | 418.68 (388.97–527.93) |
| Arrow response median, ms (512 events each) | 14.74 | 14.37 |
| Arrow response p95, ms | 22.42 | 22.32 |
| Slowest arrow, ms | 30.19 | 48.12 |
| Settled CPU, s | 0.00 | 0.00 |
| Settled output | 0 bytes | 0 bytes |

The startup allocation increase is concentrated in workbench construction
and opening (23,708 to 25,997 calls). The reduction during the first frame
offsets 815 of those calls. Requested bytes fell. Response distributions
overlap and the new run had the slowest single event. These samples cannot
establish a speedup or attribute the outlier to a particular change.

### Window keyboard and focus hints checks on 2026-12-16

The first keydown relay exposed two Find regressions. Reusing the event for
the next Enter or arrow press retained the previous cancellation. At
`9126f332e` both editor and DOM dispatch reset transient state. With
`check check-tests check-workbench ui-test test-editor test-workbench
test-tui -Dfast-dev -j4 -Dtest-workers=4` all 179 steps passed, with
7,972 tests passed and 115 skipped.

On macOS arm64 with Zig 0.17.1, application revision `22ae13a79` passed
the following checks.

- `zig build check check-tests check-workbench ui-test test-e2e-runner
  test test-extension-host -Dtest-workers=4 -j4 --summary all` passed
  218 of 218 steps, with 10,660 tests passed and 141 skipped.
- `zig build -j3 --summary all` passed all 392 steps.
- `zig build test-e2e -- --check --suite all` validated 177 scripts.
  `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite
  offline` passed all 85 cases against a fresh Debug install, including
  Vim, Helix, Git pager and merge. The first run passed 84. The new
  window-bars check used a pane locator that looks for frames on row
  zero. This layout has the Manage button on that row. The recorded
  caret was visible on the first character of the sample line. At
  `3abff9a4f` the check targets that exact text after F4 and wheel
  dismissal, then types and verifies the saved file.
- Separate installed PTY probes passed for empty input, byte-exact
  passthrough, early display, later chunks, split UTF-8, EOF and pending
  read cancellation. Both merge choices saved the expected result,
  preserved the input files and exited cleanly.

The matched installed Debug comparison of `77bfe5bd2` and `22ae13a79`
used identical share and lib trees on this Mac. Eight interleaved
fresh profiles per revision each sent 64 paced arrow keys. All 16
processes exited cleanly. Median time to first source was 434.91 and
435.35 ms respectively. Across 512 events per revision, median arrow
latency was 15.09 and 14.31 ms, p95 was 22.46 and 22.99 ms and the
maxima were 35.00 and 39.30 ms. Both settled output medians were zero.
These samples do not establish a speedup.

At `f3f4c4fcf` all 178 E2E scripts validated. A fresh Debug install
passed all 86 offline cases, including Graph opening uncached added,
deleted and renamed revisions and preserving working files. The same
combined Zig command passed 218 of 218 steps with cached results
reused, 5,176 tests passed and 106 skipped in this invocation.

### Composite focus and SCM checks on 2026-12-16

After the panel and sidebar dispatch helpers were removed, a fresh
installed Debug run at `98ae54bc7` passed 84 of 86 offline cases.
In both SCM failures, clicking Graph after editing the commit message
left Right without a focused tree. At `00a1cf4d2` a press focuses the
view body before the handler runs. The new regression dispatches the
press, release and Right through the window without rendering in between.
A fresh install passed all 86 cases. The combined Zig command passed
218 of 218 steps with 8,967 tests passed and 132 skipped in this run.

### Terminal key and paste checks on 2026-12-16

At `36732ce83` the combined check, check-tests, check-workbench,
test-tui and test-workbench run with `-Dfast-dev` passed 138 of 138
steps with 5,135 tests passed and 104 skipped. The move test counts
PTY writes before the next render in both locations, including both
mouse reports. Encoder tests cover keys around bracketed paste and
an incomplete read. The installed Debug build passed all 86 offline
cases. The terminal case moves the shell to an editor and back, checks
Ctrl+C and verifies the actual Ctrl+P and Ctrl+K bytes in Bash under
custom settings. Meta is tested with a synthetic keyboard event.

The installed Debug comparison against `77bfe5bd2` used identical share
and lib trees and eight interleaved runs per revision on macOS arm64.
At `36732ce83` median time to first source was 450.85 ms (422.97–532.35),
compared with 459.91 ms (395.47–599.04) at baseline. Across 512 paced
arrows per revision the median, p95 and maximum were 12.94, 19.36 and
52.94 ms, compared with 13.24, 18.82 and 27.76 ms. Settled output was
zero and median settled CPU was zero. The higher maximum and overlapping
ranges warrant caution about interpreting these as improvements.

### Input ownership checks on 2026-12-16

At `9fa4b1d3e` the focused run including editor, workbench and TUI
passed 141 of 141 steps with 7,380 tests passed and 114 skipped.
`editorShortcuts.test.zig` moves focus during decoded paste and checks
one Undo on the receiver. The installed run caught seven failures in
86 offline cases after the desktop shortcut prepass was removed.
A mounted InputBox swallowed Ctrl+P and Alt+Q. The new UI regression
observed zero Ctrl+P events at the window before the fix.
At `c1d165ae3` 84 passed. Both remaining failures occurred with Graph
focused. Its character handler reselected the row even on unused
shortcuts. At `8b01e3761` those keys bubble without a selection event.
The fresh installed Debug rerun passed all 86 offline cases.

A workbench runner timed out after one minute during the first combined
run. The separate workbench run passed 97 of 97 steps, with 2,751 passed
and 8 skipped. At `8b01e3761` the combined rerun passed 218 of 218 steps
and validated all 178 E2E scripts. With cached steps reused, 2,431 tests
passed and 98 were skipped in that invocation.

These runs exclude online E2E and other operating systems.

### Document key delivery on 2026-12-17

The first installed run after retiring the global shortcut prepass
passed 83 of 86 offline cases. Replacing the Settings dropdown had lost
focus and a window without a focused child skipped its bindings. Restoring
dropdown focus and targeting the viewport root fixed those cases.
At `dd1389cad` and again at `0e849a586` all 86 installed cases passed.
The first of those builds also passed isolated PTY checks for output
before EOF, split UTF-8, cancellation during a pending read, empty and
non-TTY output, and both merge choices with unchanged inputs.

At `0ac0be770` the UI and boundary checks passed 74 of 74 steps, 605
tests passed and one skipped. The editor, workbench and TUI checks at
`32a12371d` passed 141 of 141 steps, 7,381 tests passed and 114 skipped.
The narrower TUI and boundary run at `d6cda19e3` passed 114 of 114 steps,
2,386 tests passed and 96 skipped. A fresh Debug installation at that
revision passed 85 of 86 offline cases. In `basic-editing.e2e` the Find
field retained its seed when Ctrl+A and typing immediately followed
Ctrl+F. The standalone dispatch checks had missed the focus transition.

### Find focus, pointer targeting and title menus (17 December 2026)

The new same-read Ctrl+F, Ctrl+A and typing test reproduced the retained
seed. At `f044f20fb` the Find controller focuses the requested input
after seeding it. The editor, workbench and TUI checks passed 141 of
141 steps with 7,382 passes and 114 skips. All 86 installed offline
cases then passed. The modal pointer change at `8e026dfb1` exposed a
stale divider test that bypassed CSS cursor resolution. Leaving the
divider over editor text now expects the text cursor. The rerun passed
218 of 218 steps, including cached steps.

At `d7a9a93fc` and `c8e5004e6` the workbench and TUI checks each passed
138 of 138 steps with 5,138 passes and 104 skips. At the latter revision
all 178 scripts validated and a fresh Debug install passed 86 of 86
offline cases. Separate PTY checks covered interactive output before EOF,
later chunks, split UTF-8, cancellation during a pending read, empty input,
byte-exact non-TTY output and both merge choices saved with Ctrl+S.
The merge input files were unchanged. The full local release suite at
`c8e5004e6` passed 218 of 218 steps including cached steps, with 5,184
passes and 106 skips reported. Online and cross-platform runs remain
unverified.

On macOS arm64, six interleaved Debug startup samples each at `77bfe5bd2`
and `c8e5004e6` used the same baseline `app.zig` and seed `0x42`.
Median time to first frame went from 116.26 ms (114.71–215.11) to
95.31 ms (94.72–97.81). Allocations through that frame went from 28,767
to 17,105 and requested bytes from 25,429,916 to 23,091,664. Live bytes
**rose** from 15,221,337 to 15,452,115, returning to zero after disposal
in both builds. The frame alone took 30.38 and 29.15 ms at the median
with 2,275 and 1,460 allocations respectively.

Eight interleaved installed PTY runs per revision used identical assets.
Median launch to the filename was 434.62 and 398.90 ms. For 512 paced
arrow keys per build, time to cursor show was 16.15 and 15.36 ms at
the median, 20.28 and 19.58 ms at p95, 36.63 and 27.46 ms at maximum.
Median CPU in the first four-second sample was 0.32 and 0.29 seconds.
Both builds used 0–0.01 CPU seconds and wrote zero bytes during each
subsequent four-second idle sample. These are local Debug observations.

### Window events and input checkpoint (2026-12-17)

At `fa188f38b`, image runtime subscriptions replace the host's tab walk.
ListService updates focus, selection and tree find keys from registered
list events. Four focused tree element flags still use the workbench's
context update. WindowQueue delivers native and synthetic pointer input.
The capture owner handles cancellation on blur and viewport changes.
The hints controller observes resize and restores the caret after dismissal.

On macOS arm64, the combined Debug run of `check`, `check-tests`,
`check-workbench`, `ui-test`, `test-e2e-runner`, `test` and
`test-extension-host` passed all 218 steps with four workers. Zig reported
10,683 tests passed and 141 skipped across the executed steps, including
overlapping suites. The runner validated 178 scripts.
A fresh Debug install passed 86/86 offline cases, including Git pager
and merge. Separate PTYs verified empty input, byte-exact passthrough,
early display, later chunks, split UTF-8, EOF, cancellation during a
pending read and both merge choices with saved output and intact sources.
The timings above still refer to the earlier performance checkpoint.

### Desktop and delayed service checkpoint (2026-12-17)

On macOS arm64 with Zig 0.17.1, `2bc947533` passed the commands below.
These runs predate the composite bar changes. Counts include overlapping
suites and omit cached test executions.

| Command or scenario | Result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j4 --summary all` | 218/218 steps, 8,814 passes, 126 skips and 178 scripts validated |
| `zig build -j2 --summary all` | 392/392 steps |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline` | 86/86 installed cases, including Git pager and merge |
| Independent PTYs against that installation | Empty and byte-exact passthrough, progressive stream display, split UTF-8, cancellation during read, EOF, both merge choices and source preservation passed |

Six interleaved Debug startup profiles per revision used the same baseline
`app.zig` fixture, working directory, extension assets and seed `0x42`.
Eight interleaved fresh profiles per installed build used a 120×28 PTY
and 64 paced arrow keys each.

| Metric | `77bfe5bd2` | `2bc947533` |
| --- | ---: | ---: |
| Median time through first frame | 111.97 ms | 92.56 ms |
| Median first frame alone | 29.41 ms | 28.26 ms |
| First frame allocation calls | 2,275 | 1,460 |
| First frame bytes requested | 3,112,319 | 2,898,108 |
| Live bytes after first frame | 15,221,337 | 15,453,683 |
| Live bytes after disposal | 0 | 0 |
| Installed launch to filename, median | 434.85 ms | 410.95 ms |
| Arrow to cursor show, median of 512 samples | 16.13 ms | 16.09 ms |
| Arrow to cursor show, p95 | 19.68 ms | 19.64 ms |
| Arrow to cursor show, maximum | 30.54 ms | 27.58 ms |

First-frame live memory rose by 232,346 bytes despite lower allocation
volume. Median CPU in the first four seconds was 0.30 seconds on both
builds. Settled four-second samples used 0–0.01 CPU seconds and produced
no output. The small input latency differences are within run-to-run
variation. Linux, Windows and the network suites remain unverified here.

### Pane and tree lifecycle checks on 2026-12-17

On macOS arm64, Zig 0.17.1 Debug at `b281dd583` passed all 392 default
build steps. The first installed run passed 85 of 86 cases. SCM discovery
timed out waiting for `later.txt` in a repository initialized after launch.
The original two repositories remained visible. Four isolated runs
against that installation passed, followed by all 86 offline cases with
four workers. This leaves an intermittent discovery timeout to investigate.
The independent PTYs passed byte-exact passthrough, empty input, early
display, subsequent chunks, split UTF-8, cancellation, EOF and both merge
choices with unchanged source files.

In an earlier check at `af8ae897e`, the IPC test for joining a pending
reader blocked in `recvmsg` after shutdown. The four-worker release
suite passed with two build jobs on rerun. The isolated, unmodified IPC
test from `4472f3cf9` passed 24 serial runs but timed out within 16
attempts with four concurrent processes. The workbench changes do not
address that pre-existing hang.

At `b281dd583` the extension-host Multi Diff fixture once observed two
documents after close instead of one. The rerun passed, but dispatching
32 immediate turns does not ensure completion of asynchronous model
disposal. The revised fixture observes the six comparison model removals
and still checks the remaining extension-host document and tab events.
At `27b85d77f`, `zig build check check-tests check-workbench ui-test
test-e2e-runner test test-extension-host -Dtest-workers=4 -j2 --summary all`
passed all 218 steps and validated 178 scripts. The run reported 2,426
passes and 98 skips across overlapping suites with cached steps.

Six interleaved startup profiles per build used the same 1,507-line
`app.zig` from `77bfe5bd2`, working directory, extension assets and
seed `0x42`. Eight interleaved fresh profiles per installed build used
a 120×28 PTY and 64 paced arrow keys each.

| Debug metric | `77bfe5bd2` | `b281dd583` |
| --- | ---: | ---: |
| Median through first frame | 111.91 ms | 93.47 ms |
| Median first frame alone | 29.55 ms | 28.32 ms |
| First frame allocation calls | 2,275 | 1,460 |
| First frame bytes requested | 3,112,319 | 2,898,108 |
| Live bytes after first frame | 15,221,337 | 15,457,819 |
| Live bytes after disposal | 0 | 0 |
| Installed launch to filename, median | 433.55 ms | 412.09 ms |
| Arrow to cursor show, median of 512 samples | 16.09 ms | 16.08 ms |
| Arrow to cursor show, p95 | 18.89 ms | 19.49 ms |
| Arrow to cursor show, maximum | 23.77 ms | 32.83 ms |

Median input latency was stable, with higher p95 and maximum latency
in the new sample. Median CPU in the first four seconds was 0.285 and
0.28 seconds respectively. Both installations used 0–0.01 CPU seconds
and emitted no bytes during each settled four-second interval.

Live memory after first paint increased by 236,482 bytes. The median
includes the original build's 198 ms first sample. No Linux, Windows or
online verification is implied.

### History and menu checks on 2026-12-17

At `64ae8b4a7` the combined Debug suite with four test workers and two
build jobs passed 218/218 steps with 8,811 tests passed and 126 skipped.
The counts include overlapping suites and exclude cached results. All
178 E2E scripts validated. A descriptor clone regression covers the
dependency array lifetime exposed by delayed task construction.

A fresh install of `4d02f2a1f` passed all 86 offline scenarios. Separate
PTY checks covered passthrough, empty input, text before EOF, subsequent
chunks, split UTF-8, cancellation, normal EOF and both merge choices.
At `73f92b7c1` the fast development checks and platform, editor, TUI and
workbench suites passed 146/146 steps. The history listener lifetime test
passed at `0342e3ce7`. The startup change at `c70c9b7ce` passed check,
check-tests, check-workbench and the TUI and workbench suites with
5,140 tests passed and 104 skipped.

### Retained query controls on 2026-12-17

The first Search Editor run without header paint failed the context-lines
hit test. The sidebar's result classes ended at `0x00a3`, overlapping
the editor's `0x00a0`–`0x00a2`. The mounted number field measured zero
rows when the sidebar registered last. At `728e9c2e1` the editor owns
`0x00a8`–`0x00aa`. A regression registers both sheets in one document.
At `19785c851` the checks, workbench and TUI tests passed 138/138 steps
with 5,143 tests passed and 104 skipped. All 178 E2E scripts validated.

### Query layout release evidence on 2026-12-17

The macOS arm64 Debug install at `19785c851` used Zig 0.17.1 and the
pinned VS Code checkout. This checkpoint precedes the extension startup
wait changes. The subsequent test-only change `35799a141` also checked all
43 shared CSS ranges in the workbench suite.

| Command or scenario | Result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j2 --summary all` | 218/218 steps, 8,319 passed and 119 skipped across overlapping suites. Cached steps include UI, base and editor core. The extension host ran 43 tests with two skipped. |
| `zig build -j2 --summary all` | 392/392 steps |
| `zig build test-e2e -- --check --suite all` | 178 scripts validated |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline` | 86 passed, zero failed on a fresh install, including Search Editor, Git pager, SCM and merge |
| Independent PTYs | Empty and redirected input were byte-exact. Text arrived before EOF and across subsequent chunks including split UTF-8. Cancel during a pending read and normal EOF both exited cleanly. Both merge choices saved the expected text and preserved the sources. |

Six interleaved Debug profiles per revision used the baseline `app.zig`,
the same working directory, assets and seed `0x42`. The installed PTY
comparison used identical `share` and `lib` trees, eight interleaved fresh
profiles per build, 120×28 cells and 64 paced arrows per profile.

| Metric | `77bfe5bd2` | Query layout |
| --- | ---: | ---: |
| Median through first frame | 111.58 ms | 92.13 ms |
| Median first frame alone | 29.43 ms | 28.25 ms |
| First frame allocation calls | 2,275 | 1,460 |
| First frame bytes requested | 3,112,319 | 2,898,108 |
| Live bytes after first frame | 15,221,337 | 15,457,923 |
| Live bytes after disposal | 0 | 0 |
| Median installed launch to first source | 434.83 ms | 411.73 ms |
| Median arrow to cursor show | 15.72 ms | 16.07 ms |
| p95 arrow to cursor show | 19.39 ms | 19.86 ms |
| Maximum arrow to cursor show | 23.67 ms | 26.47 ms |

First-frame live memory rose by 236,586 bytes. Startup medians were
lower and arrow median, p95 and maximum were higher in this sample.
Installed launch ranges overlapped. Early four-second CPU medians were
0.315 and 0.325 seconds. Settled four-second intervals used 0–0.01 CPU
seconds and emitted zero bytes. These results cover macOS only.

### Extension startup verification on 2026-12-17

At `f54eaf71f` on macOS arm64 with Zig 0.17.1, the same release
command as the query layout checkpoint completed 218/218 steps.
Zig reported 5,191 passes and 106 skips with cached steps. The extension
host suite ran 43 tests and skipped two. This includes the Ready wait,
silent-peer deadline, cancellation, and pinned Node startup. An initial
run caught a double unlock after a complete frame. Both reader paths now
release their own queue lock.

A fresh Debug install passed 86/86 offline scenarios including transport
and Git pager. Independent PTYs verified byte-exact redirected input,
early display, later chunks, a split UTF-8 sequence, EOF and cancellation
during a pending read. Both merge choices saved the expected result and
left the input files unchanged. The performance comparison above predates
the handshake change.

### Outline and language service checkpoint on 2026-12-17

The same combined Debug command as the query layout checkpoint passed
218/218 steps at `ee4bed34f` on macOS arm64 with Zig 0.17.1. Zig reported
8,327 passes and 119 skips across overlapping suites, excluding cached
results. The extension host ran 43 tests and skipped two. The default
build passed 392/392 steps. All 178 scripts validated and a fresh install
passed 86/86 offline cases. Independent PTYs checked byte-exact redirected
and empty input, display before EOF, later chunks, split UTF-8, cancellation,
normal EOF and both merge choices with unchanged source files.

The same interleaved protocol used six Debug profiles and eight installed
profiles per revision. The installed trees matched under `share` and `lib`.
Each revision received 512 paced arrow keys in a 120×28 PTY.

| Metric | `77bfe5bd2` | `ee4bed34f` |
| --- | ---: | ---: |
| Median through first frame | 111.25 ms | 91.56 ms |
| Median first frame alone | 29.42 ms | 28.22 ms |
| First frame allocation calls | 2,275 | 1,460 |
| First frame bytes requested | 3,112,319 | 2,898,108 |
| Live bytes after first frame | 15,221,337 | 15,458,195 |
| Live bytes after disposal | 0 | 0 |
| Median installed launch to first source | 438.78 ms | 411.28 ms |
| Median arrow to cursor show | 15.84 ms | 16.22 ms |
| p95 arrow to cursor show | 19.06 ms | 19.05 ms |
| Maximum arrow to cursor show | 24.85 ms | 24.03 ms |

Startup medians fell and the installed launch ranges overlapped. First-frame
live memory increased by 236,858 bytes. Median arrow latency increased by
0.38 ms with similar p95 latency. Early four-second CPU medians were 0.325
and 0.270 seconds. Settled four-second intervals used 0–0.01 CPU seconds
and emitted no bytes. Linux, Windows and online checks remain open.

### Clipboard and editor service checkpoint on 2026-12-17

At `760a8e6c3` on macOS arm64 with Zig 0.17.1, the combined Debug
release check from the query layout checkpoint completed 218/218 steps.
There were 8,329 passes and 119 skips across overlapping suites, excluding
cached results. The extension host reported 43 passes and two skips.
The default build completed 392/392 steps. All 178 scripts validated and
the fresh install passed all 86 offline cases, including Git pager.
Independent PTYs checked empty and byte-exact redirected input, early
display, later chunks, split UTF-8, cancellation during a pending read,
normal EOF and both merge choices with the source files preserved.

The full `bench-open` run passed all 35 tests. The default file had
changed since the baseline. The comparison below uses the same 1,507-line
`app.zig` fixture from `77bfe5bd2` on both sides, six interleaved Debug
samples per revision and seed `0x42`. The installed comparison used eight
interleaved fresh profiles per revision, matching `share` and `lib` trees,
120×28 cells and 64 paced arrows per profile.

| Metric | `77bfe5bd2` | `760a8e6c3` |
| --- | ---: | ---: |
| Median through first frame | 112.02 ms | 91.77 ms |
| Median first frame alone | 29.49 ms | 28.26 ms |
| First frame allocation calls | 2,275 | 1,460 |
| First frame bytes requested | 3,112,319 | 2,898,108 |
| Live bytes after first frame | 15,221,337 | 15,458,147 |
| Live bytes after disposal | 0 | 0 |
| Median installed launch to first source | 437.67 ms | 411.72 ms |
| Median arrow to cursor show | 15.37 ms | 15.98 ms |
| p95 arrow to cursor show | 19.16 ms | 18.92 ms |
| Maximum arrow to cursor show | 37.15 ms | 23.99 ms |

First-frame live memory rose by 236,810 bytes. Median arrow latency rose
by 0.61 ms while p95 fell by 0.24 ms. Individual profile medians varied
from 2.92 to 16.86 ms on the baseline and from 12.26 to 16.72 ms on the
candidate. These results do not establish an input speedup. Early four-second
CPU medians were 0.315 and 0.300 seconds. Settled four-second samples
used 0–0.01 CPU seconds and emitted zero bytes. These measurements precede
the keybinding service changes. Online, Linux and Windows checks remain open.

### Scoped shortcut migration on 2026-12-17

The platform tests cover matching a descendant, changing a target and
disposing a scope. Soft and real dispatch use the original event target.
The mounted Search tests reproduce an ignored shortcut removal, Alt+P
opening the palette inside Search, and Replace missing focus until paint.
The fixes remove the Search resolver and its duplicate key switches.
Two command registrations remain hidden from the palette. The empty
window still shows Ctrl+Shift+P. The watermark replaces its rows on the
keybinding service event and unsubscribes when disabled.

At `08c179589`, `zig build check check-tests check-workbench test-tui
test-workbench -Dfast-dev -j4 -Dtest-workers=4 --summary all` passed
138/138 steps with 5,157 tests passing and 104 skipped. The standalone
`ui-test` run for InputBox passed 609 tests and skipped one. These
figures exclude cached suites.

### Scoped shortcut release checkpoint on 2026-12-17

At `08c179589` on macOS arm64 with Zig 0.17.1, the combined Debug
release run completed 218/218 steps. It reported 10,101 passes and 140
skips across overlapping suites, excluding cached results. The extension
host reported 43 passes and two skips. The default build completed
392/392 steps. All 178 scripts validated and all 86 installed offline
cases passed, including Git pager. Separate PTYs verified byte-exact
redirection and empty input, early display, later chunks, split UTF-8,
pending-read cancellation, normal EOF and both merge choices without
changing the sources.

The startup filter used the previous checkpoint's 1,507-line fixture,
seed and six interleaved Debug samples per revision. The installed builds
had identical `share` and `lib` trees. A compile check overlapped the first
installed comparison, so the table uses a fresh run without concurrent
builds. Each revision had eight fresh profiles and 512 paced arrows.

| Metric | `77bfe5bd2` | `08c179589` |
| --- | ---: | ---: |
| Median through first frame | 114.70 ms | 92.35 ms |
| Median first frame alone | 30.85 ms | 28.34 ms |
| First frame allocation calls | 2,275 | 1,460 |
| First frame bytes requested | 3,112,319 | 2,898,108 |
| Live bytes after first frame | 15,221,337 | 15,464,483 |
| Live bytes after disposal | 0 | 0 |
| Median installed launch to first source | 435.86 ms | 412.39 ms |
| Median arrow to cursor show | 12.36 ms | 14.03 ms |
| p95 arrow to cursor show | 18.70 ms | 18.57 ms |
| Maximum arrow to cursor show | 77.06 ms | 32.39 ms |

Live memory after paint increased by 243,146 bytes. Median arrow latency
increased by 1.67 ms with overlapping profile medians of 3.00–16.47 ms
and 11.84–15.74 ms. The p95 difference was 0.13 ms. Both early CPU medians
were 0.295 seconds over four seconds. Settled four-second intervals used
0–0.01 CPU seconds and emitted no bytes. These results precede the
snippet and language client changes. Linux, Windows and online checks
remain open.

### Language services checkpoint on 2026-12-17

At `ce400867a` on macOS arm64 with Zig 0.17.1, `zig build check
check-tests check-workbench ui-test test-e2e-runner test test-extension-host
-Dtest-workers=4 -j3 --summary all` passed 218/218 steps. Uncached suites
reported 2,438 passes and 98 skips, including 43 passes and two skips for
the extension host. The workbench suite was cached. The default build passed
392/392 steps and the runner validated 178 scripts. The new installation
passed all 86 offline cases including real Git pager invocations. Separate
PTYs covered empty input and exact redirection, early output, split UTF-8,
later chunks, cancellation and EOF, and both saved merge choices with
unchanged source files.

A controlled file service replaced a catalog while a snippet read was
pending. Before the fix the lookup returned both superseded entries. After
the fix the regression passed with one read and zero results, including on
the next lookup. The provider captures input before the file service can
yield, matching `SnippetCompletionProvider.provideCompletionItems`. The
native service detaches pending reads before releasing its arena. The
desktop startup test covers a model opened before JSON activation and
disposal of the trust listener. These runs precede the Search sidebar
form changes.

### Search form checkpoint on 2026-12-17

At `6aa80dce3` on macOS arm64 with Zig 0.17.1, the combined Debug
command above with `-j2` passed 218/218 steps. Uncached results were
2,770 workbench passes and eight skips, 2,393 TUI passes and 96 skips,
and 43 extension host passes and two skips. The command reported 5,209
passes and 106 skips in total. The default build passed 392/392 steps.
All 178 scripts validated and the fresh installation passed 86/86 offline
cases including Git pager. Separate PTYs verified empty input, exact
redirection, early display, subsequent chunks, split UTF-8, cancellation
during a pending read, EOF and both saved merge choices with untouched
source files.

The startup run alternated six Debug samples per revision with the same
1,507-line baseline input and seed `0x42`. The installed comparison
alternated eight fresh profiles per revision in a 120×28 PTY with
identical `share` and `lib` trees and 512 paced arrow inputs per revision.

| Metric | `77bfe5bd2` | `6aa80dce3` |
| --- | ---: | ---: |
| Median through first frame | 117.73 ms | 96.22 ms |
| Median first frame alone | 31.30 ms | 29.84 ms |
| First frame allocation calls | 2,275 | 1,460 |
| First frame bytes requested | 3,112,319 | 2,898,108 |
| Live bytes after first frame | 15,221,337 | 15,465,763 |
| Live bytes after disposal | 0 | 0 |
| Median installed launch to first source | 437.62 ms | 412.39 ms |
| Median arrow to cursor show | 15.32 ms | 15.33 ms |
| p95 arrow to cursor show | 18.52 ms | 18.98 ms |
| Maximum arrow to cursor show | 25.87 ms | 30.00 ms |

Live memory after paint increased by 244,426 bytes. Median CPU time
during the first four seconds went from 0.285 to 0.255 seconds. Both
builds emitted zero bytes and used 0–0.01 CPU seconds during settled
four-second intervals. This comparison predates the Problems changes.

### Problems ownership checkpoint on 2026-12-17

At `896b26566` the Debug development run of `check check-tests
check-workbench test-tui test-workbench -Dfast-dev -j4 -Dtest-workers=4`
passed all 138 steps with 5,167 passing tests and 104 skips. The mounted
test checks text, cursor placement and history, shrinks the terminal to
48 columns and widens it to 110. It verifies a retained focused input,
badge visibility, live file exclusions and table row identity across
presentation. Owner tests cover rescheduling and cancellation, refreshing
markers and switching projections before expiry, notifying listeners
before changing the mode key, and changing context before row observers.
The active-file test distinguishes two schemes at the same path and
switches files before paint.

`MarkersView` subscribes to `IEditorService.onDidActiveEditorChange`.
The common `EditorResourceAccessor` resolves the primary side of diff
and side-by-side inputs for Files and Problems. Resolved inputs use
marker comparison keys. Native relative file arguments retain the path
fallback. The terminal keeps the one-row filter, Escape hint and Enter
to return to the list. Inline filter toolbar navigation, related
information, full browser accessibility and remaining host callbacks
are outside this checkpoint.

### Mounted Problems and model lifecycle on 2026-12-17

On macOS arm64 with Zig 0.17.1 the combined Debug command was
`zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j2 --summary all`.
The test counts below are for uncached steps. Both runs completed all
218 steps. The default install completed 392/392 steps on each revision.

| Revision | Passed | Skipped | Scripts validated | Fresh offline install |
| --- | ---: | ---: | ---: | ---: |
| `896b26566` | 5,213 | 106 | 178 | 86/86 |
| `7b6416922` | 8,849 | 126 | 178 | 86/86 |

The installed runs used `zig build test-e2e-local -Dtest-workers=4
--prefix <fresh> -- --suite offline --artifacts-dir <artifacts>`.
Both included Git pager. Separate checks passed for empty input,
byte-exact passthrough, early and subsequent chunks, split UTF-8,
cancellation during a pending read, EOF and saving either merge choice
without changing the source files.

The latter run includes opening and reopening the panel directly,
workspace labels, real sibling exclusions, range highlights on list
blur and refocus, delayed model availability, provider cancellation
and accepting a stale pick after marker replacement. A focused TUI
run missed a stale executable shutdown call. `2ee6ca9ec` corrected
the provider teardown order before this combined run. Performance
figures above remain specific to `6aa80dce3`. Other operating systems
and online extension scenarios were outside this run.

### Panel descriptors and focus on 2026-12-17

At `cfe89f337` the same macOS arm64 Debug release command completed
218/218 steps (5,221 passes and 106 skips in uncached steps). This included
43 extension-host passes, 2 skips and validation of 178 E2E scripts. The
default install passed 392/392 steps. A fresh offline installation passed
86/86 cases including Git pager and contributed panel trees. Separate PTYs
checked empty input and exact redirection, early display, later chunks,
split UTF-8, pending-read cancellation, EOF and both saved merge choices
with untouched sources.

The startup and panel tests cover early context service access, deferred
workbench key binding, reentrant visibility changes, deregistration,
preview activation before input and reset after restore. Debugger
availability gating and moves across container locations remain open.

The matched startup fixture and seed above were run six times per revision
with alternating Debug builds. Figures are medians, with timings in ms.

| Measurement | `77bfe5bd2` | `cfe89f337` |
| --- | ---: | ---: |
| Workbench and open | 66.52 | 48.13 |
| First frame | 29.40 | 28.38 |
| Time through first frame | 111.99 | 92.98 |
| First-frame allocations | 2,275 | 1,460 |
| First-frame requested bytes | 3,112,319 | 2,898,124 |
| Live bytes through first frame | 15,221,337 | 15,475,787 |
| Live bytes after disposal | 0 | 0 |

Time through first frame ranged from 111.09 to 197.19 ms on the baseline
and 91.64 to 95.88 ms on the candidate. Live bytes rose by 254,450 at
the frame boundary. These measurements compare the whole migration with
its baseline and cannot isolate the panel changes.

The fresh install and baseline had identical `share` and `lib` trees.
Eight interleaved 120×28 PTY launches per build used isolated profiles.
Median launch to visible fixture text was 432.79 → 408.18 ms. For 512
paced arrow responses per build the median was 16.17 → 15.74 ms, p95
19.40 → 19.79 ms and maximum 25.74 → 28.40 ms. Both had zero median
process CPU seconds and zero bytes emitted during the four-second idle
interval. The higher tail latencies remain visible in this sample.

### Mounted panel views on 2026-12-17

For `cefa91d33` on macOS arm64, Zig 0.17.1 Debug and VS Code
`e31c2e52f563620846caab877103f630ea361b9c`, the installed host
dependencies were reused.

| Command or scenario | Result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j2 --summary all` | 218/218 steps, 8,356 passes and 119 skips in uncached steps. The extension host passed 43 and skipped two. All 178 scripts validated. |
| `zig build --summary all -j2` | 392/392 steps |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline --artifacts-dir "$artifacts"` | 86/86 passed on a fresh install, including Git pager, SCM, Search, Search Editor, panel trees and merge cases. |
| Additional installed PTYs | Empty input and exact redirected bytes, display before EOF, later chunks, split UTF-8, cancellation during a pending read, normal EOF and both saved merge choices with untouched source files passed. |

The same 1,507-line startup fixture and seed `0x42` were used for
six alternating Debug runs per revision. These are medians for the
whole migration through the panel changes. The later Search changes
are outside this comparison.

| Measurement | `77bfe5bd2` | `cefa91d33` |
| --- | ---: | ---: |
| Workbench and open (ms) | 67.84 | 49.17 |
| First frame (ms) | 30.19 | 29.09 |
| Time through first frame (ms) | 113.31 | 93.79 |
| First-frame allocations | 2,275 | 1,460 |
| First-frame requested bytes | 3,112,319 | 2,898,124 |
| Live bytes through first frame | 15,221,337 | 15,485,227 |
| Live bytes after disposal | 0 | 0 |

Time through first frame ranged from 111.07 to 205.95 ms on the
baseline and 92.51 to 97.21 ms on the candidate. Live memory was
263,890 bytes higher at first frame. The increase from the previous
`cfe89f337` sample was 9,440 bytes. The root context service now owns
generated key names and handles, and pane bindings last until disposal.
These measurements do not isolate the cost of individual owners.

The installed builds had identical `share` and `lib` trees. Eight
interleaved 120×28 launches per build used separate profiles. Median
launch to visible text was 433.07 → 410.31 ms. For 512 paced arrow
responses per build, the median was 15.93 → 15.64 ms, p95 was
19.45 → 18.67 ms and maximum was 33.01 → 22.96 ms. The four-second
idle samples produced no output. Process CPU time had a median of
zero and a maximum of 0.01 seconds for both builds.

### Search, Problems and contributed containers on 2026-12-17

At `bbe33e764` the same macOS arm64 Debug environment and commands as
the preceding panel run gave these results.

| Check | Result |
| --- | --- |
| Combined release checks | 218/218 steps, 5,226 tests passed and 106 skipped in uncached steps. This includes 43 passes and two skips for the extension host. All 178 scripts validated. |
| Default install | 392/392 steps |
| Fresh offline install | 86/86 passed, including test-controller, tree-view, Search, Git pager, SCM and panel scenarios |
| Separate PTYs | Empty input, redirected bytes, output before EOF, later chunks, split UTF-8, cancellation with a pending read, normal EOF and both merge saves passed. The sources were untouched. |

The first extension-host run at `3bf73accc` hit a duplicate Testing
model registration. A sidebar or panel contribution now borrows the
descriptor service's model, including one obtained before the first
controller arrives. The remount regression and the original integration
case both passed on the rerun. These results precede the Explorer
ownership changes. No additional performance samples were taken here.

### Lazy Explorer and Extensions on 2026-12-17

At `a5119c398` the mounted-panel commands above ran again on macOS
arm64 in Debug. This snapshot precedes the status-bar changes.

| Check | Result |
| --- | --- |
| Combined checks | 218/218 steps, 5,230 tests passed and 106 skipped in uncached steps. The extension host passed 43 and skipped two. All 178 scripts validated. |
| Default install | 392/392 steps |
| Fresh offline install | 86/86 passed, including Explorer, Search, SCM, Git pager and extension scenarios |
| Separate installed PTYs | Empty input, byte-exact redirection, output before EOF, later chunks, split UTF-8, pending-read cancellation, normal EOF and both merge saves with unchanged sources passed. |

Six alternating runs per revision used the same 1,507-line fixture and
seed `0x42`. The medians below compare the full migration with its
original baseline.

| Measurement | `77bfe5bd2` | `a5119c398` |
| --- | ---: | ---: |
| Workbench and open (ms) | 69.14 | 48.84 |
| First frame (ms) | 31.02 | 29.40 |
| Time through first frame (ms) | 116.21 | 94.24 |
| First-frame allocations | 2,275 | 1,460 |
| First-frame requested bytes | 3,112,319 | 2,898,156 |
| Live bytes through first frame | 15,221,337 | 15,419,293 |
| Live bytes after disposal | 0 | 0 |

Time through first frame ranged from 114.42 to 211.34 ms on the
baseline and 93.14 to 96.60 ms on the candidate. Live memory at the
first frame increased by 197,956 bytes against the baseline and fell by
65,934 bytes from the panel sample. Several owners changed between runs.

The installed builds had identical `share` and `lib` trees. Eight
interleaved launches per build at 120×28 with separate profiles gave
a median of 433.65 → 388.02 ms to visible text. Across 512 paced
arrow responses per build, the median was 13.50 → 13.13 ms, p95
20.80 → 21.14 ms and maximum 26.48 → 27.20 ms. Tail latency was
slightly higher in this sample. Four-second idle intervals produced
zero output and median process CPU time of zero on both builds. The
maximum was zero on the baseline and 0.01 seconds on the candidate.

**Done** means all seven baseline production files are retired, the pager and
Git patch parser remain separately testable, and the executable uses
the same startup and event paths as integration tests. The final review must
find no replacement application monolith, feature-aware UI runtime, central
event router or workbench frame traversal. Close every migration ledger row
with its upstream comparison and verification evidence.

### Focused carets and Problems toolbar on 2026-12-17

On macOS arm64 with Zig 0.17.1, the Debug fast-dev batch through
`cfd6a1211` passed 2,247 editor tests and skipped ten. Four TUI cases
assumed the old fallback or read a previously painted frame. They now
check immediate focus and the next frame separately. Through `32a94be9b`
the combined TUI, workbench and architecture run passed 5,200 tests
and skipped 104. The one failure was in the new toolbar test. It
pressed Enter without selecting a menu row. At `d9d612762` the corrected
test used Home before Enter and also activated the button by mouse.
The focused Debug run passed both tests. These batches did not repeat
the installed application or benchmark runs.

### Editor scheduling and overlay layout on 2026-12-17

The macOS arm64 Debug fast-dev batch through `c6d544b84` passed
2,248 editor tests and skipped ten. It exposed a stale test owner,
a missing layout event on a cell border change and an extra startup
render. The initial bracket colorization tree emits a decoration
change. TerminalViewHost now resolves the visible collection while the
current frame still owns its request. The line pass reads the same
collection. Later events still request another frame. Bracket matching
tests now advance the contribution deadline before checking the grid.

At `b217c64ed`, `zig build test-workbench test-tui -Dfast-dev -j4 -Dtest-workers=4`
passed 2,785 workbench tests and 2,418 TUI tests with eight and 96 skips
respectively. The earlier installed and timing results remain scoped to
their recorded revisions.

### Group layout and hover checkpoint on 2026-12-17

At `6bfb502d9` the Debug fast-dev compile and architecture checks passed
127 of 127 steps. The combined platform, workbench, TUI and architecture
run at `33cb3e901` passed 6,092 tests with 107 skips and three TUI failures.
The failing cases were Settings modal tab visibility, the Git integration
scenario and an assertion about the Graph hover registration at mount.

At `8f4b00136` the Debug fast-dev TUI rerun passed 2,419 tests with
96 skips. The Git case had dereferenced a resource after a queued
refresh. The test now records the address before the open and checks
the diff's owned path afterward. Mounting alone does not register a
Graph hover paint hook. Modal tab visibility follows its group model
and changes to `workbench.editor.useModal`.

At `a6b894560` the combined `check check-tests check-workbench` run
passed 127 of 127 steps with `-Dfast-dev -j4`. This covers compilation
and architecture for the subsequent command changes. Runtime and
installed application results above apply to the earlier revisions.

### Installed window and model binding checkpoint on 2026-12-17

The macOS Debug release checks started at `ad3d19272` with four test
workers and two build jobs. Two compile steps failed on the tab focus
subscription. The tree changed during this run, so its 10,735 passes and
139 skips are diagnostic only. At `780a82a4a` the same command completed
216 of 218 steps with two extension host failures. The reference picker
now selects the target range and the inlay test exercises a direct jump.
At `4f3c79159` the extension host and install steps passed with 43 tests
and two skips.

Fresh-prefix installed runs used `zig build test-e2e-local -Dtest-workers=4`
with the offline suite or the named subset. Each row is a separate run.

| Revision | Scope | Result |
| --- | --- | --- |
| `4f3c79159` | Offline | 53 of 86 passed. The initial sidebar clipped many file and action labels. |
| `04c5de80b` | Offline | 83 of 86 passed including Git pager. Markdown, SCM discovery and the second terminal launch failed. |
| `ef617a10d` | Markdown, SCM discovery, terminal | Markdown and SCM discovery passed. The restored panel still had no visible shell. |
| `364d342e4` | Terminal, SCM discovery, Search, cross-file Search | All four passed. Discovery had also passed on retry before the debounce change. |

The fast-dev TUI run at `ef617a10d` passed 2,423 tests with 96 skips.
The combined workbench, TUI and architecture run at `364d342e4`
passed 5,214 tests with 104 skips and one failure. A focused Debug run
confirmed a relative Search result failed to bind the inactive model.
`c5d9e65b5` uses the editor's absolute identity while preserving the
original spelling. A trace then showed the second file arriving after
completion. Per-result realpath calls suspended progress delivery.
`a0651bacb` resolves relative names lexically during delivery and
`9a3aa4dec` preserves the sentinel on the owned directory allocation.
The earlier complete offline, streaming pager and
timing results remain scoped to their recorded revisions.

### Composite and language lifetime checkpoint on 2026-12-17

At `86b34ee96` the macOS fast-dev TUI batch passed 2,425 tests with
96 skips, including the inactive Search result regression. At
`fdc80db6a` the combined fast-dev compile, test compilation and workbench
architecture checks passed 127 of 127 steps.

The editor and TUI batch at `78fe78482` passed 4,675 tests with 106 skips
and one failure. The live editor list case still expected the diff
breadcrumb factory to be absent until provider activation. The delayed
registry now allows it to attach with the other diff contributions.
`c371d6875` removes late attachment and checks the original factory
survives activation. The macOS fast-dev TUI batch at `887a1efa6`
passed 2,427 tests with 96 skips. This includes the factory assertion
and asynchronous side-group test. The fast-dev compile and architecture
checks passed all 127 steps at `a92f85049`.

### Theme and retained editor checkpoint on 2026-12-17

On macOS arm64, Zig 0.17.1, `450996b4f` passed all 218 steps of
`zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j2 --summary all`.
Zig reported 7,514 passes and 116 skips for executed tests, including
43 passes and two skips in the extension host. Other steps used the
build cache. The runner validated 178 scripts.

After the retained editor changes, `60963f42c` ran
`zig build test-view test-editor install -Dtest-workers=4 -j2 --summary all`.
There were 3,208 passes, ten skips and one failure. The embedded zone
test triggered a document reset by changing the theme. `d6666a215`
checks that a theme change keeps the child and that mounting the parent
in a new window releases and reattaches it.

The fresh Debug install at `d6666a215` passed 84 of 86 offline cases,
including the real Git pager. A separate PTY check passed streamed input,
split UTF-8, cancellation while reading, EOF, empty input, byte-exact
redirection, both merge choices and unchanged sources. File icons and
sticky scroll failed again with one worker. Both passed on the earlier
`364d342e4` install. Search received focus after the query had reached
the editor. `9f528cded` removes the suspending directory lookup during
Search creation. The plain folding glyph failure was on the second
launch. The two scenarios passed together on a diagnostic fast-dev
build. The clean Debug run is recorded separately.

### Delayed folding and installed Debug verification on 2026-12-17

The Search change at `9f528cded` brought the fresh offline run to 85/86.
Sticky scroll still failed at the plain folding glyph on line 64 and
passed alone. In the pin, `FoldingModel.updatePost` updates decorations
even if no line is hidden. The terminal projects folding controls in the
margin. Indentation results arriving after the first frame skipped the
decoration event for expanded ranges. `6a5a13c91` shares the syntax
completion path and tests a paint before expanded ranges arrive.

On macOS arm64 with Zig 0.17.1, the TUI layer at `751fa949c` passed
2,427 with 96 skipped. The embedded editor test had a shadowed parameter.
At `9a6cafa5b`, check-tests, test-workbench and the startup benchmark
passed all 115 steps with 2,793 passes and eight skips. A fresh Debug
install passed 86/86 offline scripts with four workers, including file
icons, sticky scroll and Git pager. Separate PTYs passed streaming,
split UTF-8, cancellation, EOF, empty and redirected input, both merge
choices and untouched sources.

Six alternating Debug startup samples per revision used the same 1,507-line
fixture and seed 0x42. From `77bfe5bd2` to `9a6cafa5b`, median time
through first frame went from 112.71 to 90.04 ms. The first frame alone
went from 2,275 allocations to 1,447 and 3,112,319 requested bytes to
2,873,945. Live bytes after that frame rose from 15,221,337 to 15,442,643
(+221,306). Both reached zero after disposal.

Eight alternating installed launches per build used matching share and
lib trees. Comparing the same revisions, median launch to visible text
was 437.46 → 386.49 ms. Across 512 paced arrow responses per build,
median latency was 15.42 → 12.64 ms, p95 was 19.75 → 18.02 ms and the
maximum was 84.64 → 22.49 ms. Launch samples overlapped and the slowest
candidate launch took 611.46 ms against 594.43 ms on the baseline.
Four-second idle intervals produced zero bytes, zero median CPU time
and at most 0.01 s CPU time for either build.

### Tab labels on 2026-12-17

The first architecture check caught a cycle from the title control
back to the strip. `07f3a3660` separates the common label format and
title-owned strings. At `4d3ec177e`, the fast-dev check-workbench,
check-tests and label-filtered workbench and TUI batch passed 73/74.
The new format case reached NoWritableUserSettings. It now writes to
a temporary settings file. At `900d64396`,
`zig build test-tui check-workbench -Dtest-filter=multiEditorTabsControl -Dfast-dev -j3 --summary all`
passed 114/114 steps and 23/23 tests. These label changes postdate the
installed checks and timing samples above.

### Coordinated view parts on 2026-12-17

On macOS arm64 with Zig 0.17.1, `a274e1815` passed 974/975 tests in
the fast-dev view batch. The shared working file and read-only revision
SCM integration failed without a trace. The filtered Debug run passed
2/2 and the original view_tests_2 binary passed 266/266 with the same
seed 0x8c685f79. The cause is unresolved.

At `671d301b2`, `zig build check check-tests check-workbench test-view -Dfast-dev -j3 --summary all`
passed 134/134 steps and 975/975 tests, including that SCM case. The
margin, scrollbar, widget and zone changes came after the last installed
offline and latency runs. R2 in the [view audit](view-audit.md) tracks
the remaining widget invalidation and overlay container differences.

The same batch at `1b0fdb9e2` passed 134/134 steps and 975/975 tests
after splitting widget layout requests. This run predates the shared
stdin reader in `d213ae927`.

### Overlay and preferences batches on 2026-12-17

On macOS arm64, Zig 0.17.1, the first pager batch rejected direct
framebuffer types in test helpers and a shadowed event name. At
`e2519e00e`, `zig build check-tests check-workbench test-tui -Dtest-filter=pager -Dfast-dev -j3 --summary all`
passed 130/130 steps and seven tests including the late editor switch.

At `ec49c9d0e`, `zig build test-view check-workbench test-tui -Dtest-filter=preferences.test.browser -Dfast-dev -j3 --summary all`
passed 123/123 steps and 1,010 tests. The fixed view filters selected
984 tests. The TUI filter selected 26 preferences cases. These runs
cover the new overlay parts and per-line projection. The installed
checks and latency measurements above predate these changes.

### Editor label batches on 2026-12-17

On macOS arm64 with Zig 0.17.1 the first input batch exposed a compile
error for an absent description. At `120057d07`,
`zig build check test-workbench -Dtest-filter=EditorInput -Dfast-dev -j3 --summary all`
passed 100/100 steps and 34 tests. The first Search Editor batch passed
the architecture and compilation checks but assumed one queue dispatch
would start the search. The regression now drives the window until
completion and inspects the model inside the label listener. At
`a2658c088`, `zig build test-tui -Dtest-filter=searchEditorModel -Dfast-dev -j3 --summary all`
passed 93/93 steps and four tests.

### Mounted test relocation on 2026-12-17

On macOS arm64 with Zig 0.17.1, the first batch rejected a Workbench
import in the Problems suite and shadowed names in Git. The shared
window fixture now exposes the options type. At `316eae9df`,
`zig build check-tests check-workbench -Dfast-dev -j3 --summary all`
passed 124/124 steps. Comparing the four affected suites against
`e2e417e20` found the same 436 named cases with the same multiplicities.
This checks compilation, boundaries and case retention. The feature
tests themselves still need the release run.

### Group input checkpoint on 2026-12-17

The first two-group test bypassed pointer capture and left the drag
armed. With desktop pointer delivery at `efc39a6bf`, Shift-clicking
back across the original anchor selected three tabs instead of two.
At `7bbf7f43a` on macOS arm64 with Zig 0.17.1,
`zig build check-workbench check-tests test-tui -Dtest-filter=group -Dfast-dev -j3 --summary all`
passed 130/130 steps and 78 tests. The [tab selection audit](workbench-audit.md#tab-selection-and-modal-commands)
covers the fix and force-close behavior. This batch did not rerun the
installed application.

### Editor transfer and service checkpoint on 2026-12-17

At `938edf9fc` on macOS arm64 and Zig 0.17.1,
`zig build check check-tests check-workbench -Dfast-dev -j3 --summary all`
passed 127/127 steps. The first pass identified an obsolete required
disposal callback. EditorOpening now uses the existing group transfer
binding for that path. See the [transfer and close audit](workbench-audit.md#editor-transfers-and-close-requests).

### Release checkpoint at `938edf9fc` on 2026-12-17

macOS arm64, Zig 0.17.1, Debug. No code changed between this revision
and the installed checks. Build totals include cached steps. Test totals
count executed tests and skips in this invocation.

| Command or check | Observed result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j2 --summary all` | 218/218 steps, 9,620 passes and 139 skips. The runner validated 178 scripts. No production import exceptions. |
| Workbench and TUI layers in that batch | Workbench passed 2,796 and skipped eight. TUI passed 2,468 and skipped 96. The extension host passed 43 and skipped two. |
| `zig build --summary all -j2` | 392/392 steps. The installed executable below compared byte for byte equal to this build. |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline --artifacts-dir "$artifacts"` | 86 passed, zero failed on a fresh prefix. Includes editor groups, immediate editing, Search Editor, SCM, file icons, sticky scroll, terminal input, Vim, Helix and Git pager. |
| Separate installed PTYs and redirected input | Early stream display, subsequent writes, split UTF-8, cancellation during an outstanding read, EOF, empty input and byte-exact passthrough passed. Both conflict choices saved the expected content with the sources untouched. |

This run covers the local offline suite. Linux, Windows including
ConPTY, and online runs have no new results at this revision.

### Performance at `938edf9fc` on 2026-12-17

On the same macOS arm64 host with Zig 0.17.1, both Debug startup
binaries used the same fixed 1,507-line copy of the baseline
`src/tui/app.zig`. The command was
`zig build bench-open -Dbench-filter='benchmark: startup' -Dbench-file="$fixture" -j2 --summary all`.
The table compares six interleaved invocations per binary with seed
`0x42`. The startup time range includes the slow first baseline run.

| Measure | `77bfe5bd2` | `938edf9fc` |
| --- | ---: | ---: |
| Median through first frame | 111.29 ms | 89.51 ms |
| Range through first frame | 110.70–200.99 ms | 87.76–91.20 ms |
| Median first frame alone | 29.51 ms | 27.55 ms |
| Allocations through first frame | 28,767 | 15,212 |
| Bytes requested through first frame | 25,429,916 | 22,932,693 |
| First frame allocations alone | 2,275 | 1,447 |
| First frame bytes requested alone | 3,112,319 | 2,874,149 |
| Live bytes after first frame | 15,221,337 | 15,445,611 |
| Live bytes after disposal | 0 | 0 |

The live total after extension and declaration scanning was 5,452,171
bytes in both builds. Workbench creation and file opening retained
279,402 additional bytes. SCM retained 2,032 fewer bytes and the frame
retained 53,096 fewer. The net increase at first presentation was
224,274 bytes. The benchmark locates the phase of the increase but
does not attribute it to a particular service.

The installed builds used byte-identical `share` and `lib` trees.
Each ran eight times in interleaved order with a fresh profile and
extension directory in a 120×28 PTY. Startup ends when fixture text
becomes visible. Each run measured 64 paced left and right arrows
through cursor presentation. Timings include terminal I/O.

| Installed measure | `77bfe5bd2` | `938edf9fc` |
| --- | ---: | ---: |
| Median launch | 429.44 ms | 387.78 ms |
| Launch range | 389.28–568.92 ms | 364.21–471.28 ms |
| Median arrow response, 512 samples | 15.99 ms | 12.65 ms |
| p95 arrow response | 19.54 ms | 18.31 ms |
| Slowest arrow response | 23.83 ms | 24.37 ms |
| Four seconds idle after settling | 0.00 CPU seconds, 0 bytes emitted | 0.00 CPU seconds, 0 bytes emitted |

Launch ranges overlap. Median and p95 input latency improved in these
samples while the slowest response increased by 0.55 ms. CPU time
is reported at the precision of the process timer.

### Test ownership follow-up at `31d0ef186`

The seven affected suites contain the same 464 test names with the
same multiplicities as at `938edf9fc`. Only tests, fixtures and docs
changed in this batch. On macOS arm64,
`zig build check-tests check-workbench -Dfast-dev -j3 --summary all`
passed all 124 steps. This checked compilation and architecture. The
runtime results above apply to the unchanged production code at
`938edf9fc`.

### Group transfers and confirmation follow-up at `aefc90d15`

On macOS arm64 with Zig 0.17.1, the editor-filtered batch at
`536b026ae` passed 1,010 tests and skipped six. Its architecture
check rejected import cycles between EditorGroupView, EditorPart and
EditorDropTarget. The part now supplies the group's close operations
and consumes a narrow drag cancellation interface. The checker passed
without an exception. See the [transfer audit](workbench-audit.md#editor-transfers-and-close-requests).

At `aefc90d15`,
`zig build check check-workbench check-tests test-tui -Dtest-filter=group -Dfast-dev -j3 --summary all`
passed 133/133 steps and 81/81 tests. The batch includes the group
event ordering and independent terminal session cases. The full local
suite, installed application and timing evidence above predate these
production changes.

### Pane disposal follow-up at `e46108866`

The desktop discard callback has been removed. The tab control clears
hover and menu references, the opening service releases working copies
and HistoryService detaches selection and content listeners on disposal.
The editor group owns the final pane release. A new copy failure case
checks that a failed mount leaves the source registration intact.
On macOS arm64 with Zig 0.17.1, the same group-filtered command as at
`aefc90d15` passed 133/133 steps and 82/82 tests. The installed and
performance measurements still refer to `938edf9fc`.

### Configuration and SCM follow-up at `649a20662`

On macOS arm64 with Zig 0.17.1, the first batch found a shadowed SCM
service parameter. After fixing it,
`zig build check check-workbench check-tests test-tui test-workbench -Dtest-filter=configuration -Dfast-dev -j3 --summary all`
passed all 138 steps. The configuration filter ran 72 TUI and 66
workbench tests, all passing. The mounted tests check profile replacement
and workspace folder notifications. The checker reported zero production
import exceptions. These focused results do not refresh the installed
SCM, startup or performance evidence at `938edf9fc`.

### First settings bind at `02c6edf28`

The first configuration event includes the keys that actually changed.
For a model added or removed as a whole, the event copies the normalized
keys once. In the pinned `configurationModels.ts`, `compare` collects
added and removed override identifiers separately and calls
`getKeysForOverrideIdentifier` directly. The Zig comparison used to
build two temporary models per identifier even when only one existed.
It now compares values only for identifiers present on both sides.
The event arena retains the keys after the source models are released.

On macOS arm64 with Zig 0.17.1 Debug, the configuration filter in
`test-platform` passed 124 cases through `cf1b031a5`. At `02c6edf28`,
`zig build bench-open -Dbench-filter='benchmark: startup' -Dbench-file="$fixture/app.zig" -j2 --summary all`
passed both benchmark cases. Using the same 1,507-line input as the
earlier comparison, the cached binaries ran once in each of six build
orders with seed `0x42`. Times are medians through the first frame.
Allocation counts and byte totals were constant within each revision.

| Revision | ms | Allocations | Requested bytes | Live bytes | After disposal |
| --- | ---: | ---: | ---: | ---: | ---: |
| `938edf9fc` | 91.68 | 15,212 | 22,932,693 | 15,445,611 | 0 |
| `a2769c79b` | 91.95 | 15,222 | 23,144,885 | 15,446,219 | 0 |
| `02c6edf28` | 90.71 | 15,215 | 22,816,481 | 15,446,219 | 0 |

The two changes saved 328,404 requested bytes relative to the first
implementation of the new event. The 608 additional live bytes relative
to `938edf9fc` remain. Timing ranges overlap, so these samples do not
establish a speedup. They measure startup only.

### Status bar event delivery at `90daa84ff`

On macOS arm64 with Zig 0.17.1, `-Dtest-filter` accepts one string.
The combined status and configuration filter was rejected before building.
`zig build check check-tests check-workbench test-tui test-workbench -Dtest-filter=status -Dfast-dev -j3 --summary all`
at `ff0649d5a` reported zero architecture exceptions and passed 51
workbench tests. The new mounted test had an extra pointer indirection.
After correcting it, `zig build test-tui -Dtest-filter=status -Dfast-dev -j3 --summary all`
passed 49/49 tests. These counts cover the status filter only.
See the [status bar audit](workbench-audit.md#status-bar-entry-commands-and-presentation)
for the event, command and retention differences.

### macOS release checkpoint at `7c1892da9`

Apple Silicon, Zig 0.17.1, Debug with symbols, VS Code `e31c2e52`
and vscode-textmate `5fc17580`. The earlier `bf797a080` install passed
the offline suite. The parallel TUI run crashed in the F4 fold-glyph
case in Multi Diff. Running `zig build test-tui -Dtest-filter='F4 clicks' -Dtest-workers=1 -j2 --summary all`
reproduced the crash without other tests. After the initial configuration
binding moved before Ready, the TUI run completed that case and reported
a changed command palette fixture and two 2,552-byte leaks during
Problems reload. The leaks also reproduced with only the reload case.
FilterOptions now finishes allocation before transferring its arena.
The final TUI run completed both cases without a leak or crash. The [startup comparison](workbench-audit.md#configuration-before-the-first-editor)
describes the variant change and the palette precondition.

| Check | Result |
| --- | --- |
| `zig build check check-tests check-workbench ui-test test-e2e-runner test test-extension-host -Dtest-workers=4 -j2 --summary all` | 218/218 steps, 5,334 passed and 106 skipped among the tests executed. TUI passed 2,491 with 96 skipped, workbench passed 2,797 with eight skipped and extension host passed 43 with two skipped. Unchanged layers used cached results. Zero production import exceptions and 178 scripts validated. |
| `zig build install bench-open -Dbench-filter='benchmark: startup' -Dbench-file="$fixture" -j2 --summary all` | 396/396 steps, two benchmark cases passed. |
| `zig build test-e2e-local -Dtest-workers=4 --prefix "$prefix" -- --suite offline --artifacts-dir "$artifacts"` | 86 passed, zero failed on a fresh install, including the real Git pager. The executable matched `zig-out/bin/minecode` byte for byte. |
| Separate installed PTYs | Streaming text appeared before EOF, subsequent chunks preserved split UTF-8, and cancellation with an open writer and normal EOF both quit cleanly. Empty and redirected input passed byte comparisons. Both merge choices saved the expected result with Ctrl+S, preserved all three sources and quit cleanly. |

The fixed input was the 1,507-line copy of `77bfe5bd2:src/tui/app.zig`.
Six invocations per Debug benchmark binary alternated the order of
the builds with seed `0x42`. The range includes the first run.

| Startup measure | `77bfe5bd2` | `7c1892da9` |
| --- | ---: | ---: |
| Median through the first frame | 113.43 ms | 88.75 ms |
| Range through the first frame | 110.76–206.78 ms | 87.99–175.78 ms |
| Median first frame alone | 29.49 ms | 27.52 ms |
| Allocations through the first frame | 28,767 | 15,216 |
| Requested bytes through the first frame | 25,429,916 | 22,818,169 |
| First frame allocations alone | 2,275 | 1,447 |
| Requested bytes for the first frame alone | 3,112,319 | 2,874,149 |
| Live bytes after the first frame | 15,221,337 | 15,446,771 |
| Live bytes after disposal | 0 | 0 |

The extra 225,434 live bytes at first presentation break down into
280,562 more in workbench creation and opening, 2,032 fewer in SCM
and 53,096 fewer in the frame. Compared with the previous checkpoint
at `938edf9fc`, the live total increased by 1,160 bytes and total
requested bytes fell by 114,524.

The shorter installed check used identical `share` and `lib` trees and
a fresh profile and extension directory per 120×28 PTY launch. Each
binary ran twice in reverse order on the second pass. The timer measured
launch until fixture text appeared, then 64 paced arrow responses per
launch through cursor presentation. The p95 uses the nearest rank.

| Installed measure | `77bfe5bd2` | `7c1892da9` |
| --- | ---: | ---: |
| Launch times | 557.07 and 436.60 ms | 481.98 and 382.08 ms |
| Median arrow response, 128 samples | 16.66 ms | 12.81 ms |
| p95 arrow response | 20.10 ms | 18.87 ms |
| Slowest response | 31.40 ms | 23.37 ms |
| CPU time during four seconds idle, each run | 0.00 s | 0.01 s |
| Idle output, each run | 0 bytes | 0 bytes |

The idle difference is one reporting increment. The prior eight-launch
comparison also observed a maximum of 0.01 seconds. These two runs per
build are a spot check. Linux, Windows ConPTY and the online suite were
not exercised here.

### macOS release follow-up at `37ed11b92`

The Debug checks used Zig 0.17.1 on macOS arm64 with the pinned submodules.
The results span a batch of commits. The last change at `7fa09abb6`
corrected a test pointer without changing the executable.

* At `cf444ca91` the release command above reached 212/218 steps with
  6,501 passes and 30 skips. The platform suite passed 903 with three
  skips including the new opener coverage. The extension host passed
  43 with two skips. The runner validated 178 scripts. Two TUI targets
  failed to compile after a test move left out the UI import.
* After `1ca1d4cab` restored that import, the Git discovery test stopped
  responding. Running it alone exposed an observer still attached when
  the SCM provider was destroyed. The fresh offline suite at that point
  passed 85/86. Immediate typing in Search Editor went to results.
  See the [lifetime and focus review](workbench-audit.md) for the two fixes.
* At `37ed11b92`, `zig build check check-workbench test-tui install
  bench-open -Dbench-filter='benchmark: startup' -Dbench-file="$fixture"
  -Dtest-workers=4 -j2 --summary all` reported zero production exceptions,
  installed successfully and passed both benchmark cases. The new
  Search Editor test took the address of an existing pointer, blocking
  TUI compilation. At `7fa09abb6`, `zig build test-tui check-tests
  -Dtest-workers=4 -j2 --summary all` passed 109/109 steps with 2,496
  cases passed and 96 skipped. Unaffected layers were not rerun.
* The same fresh-prefix offline command as above passed 86/86 at
  `37ed11b92`, including Search Editor and the real Git pager. The
  installed executable matched the default install byte for byte.
  Separate PTYs verified streaming before EOF, split UTF-8, cancellation,
  normal EOF, empty input and byte-exact passthrough. Both merge choices
  saved the expected content and left all three sources unchanged.

The same fixed 1,507-line input, six alternating runs per binary and
matched installed PTY procedure as above gave these results.

| Measure | `77bfe5bd2` | `37ed11b92` |
| --- | ---: | ---: |
| Median through first frame | 112.29 ms | 88.90 ms |
| Range through first frame | 110.71–204.82 ms | 87.11–165.88 ms |
| Median first frame alone | 29.79 ms | 27.57 ms |
| Allocations through first frame | 28,767 | 15,162 |
| Requested bytes through first frame | 25,429,916 | 22,794,850 |
| First frame allocations alone | 2,275 | 1,447 |
| First frame requested bytes | 3,112,319 | 2,874,149 |
| Live bytes after first frame | 15,221,337 | 15,427,438 |
| Live bytes after disposal | 0 | 0 |
| Installed launches | 558.07 and 429.78 ms | 439.62 and 392.80 ms |
| Median arrow response, 128 samples | 16.10 ms | 12.73 ms |
| p95 arrow response | 19.48 ms | 18.71 ms |
| Slowest arrow response | 31.01 ms | 22.84 ms |
| Idle CPU and output per four seconds | 0.00 s, 0 bytes | 0.00 s, 0 bytes |

The baseline creates SCM before the first frame. The new benchmark
opens Source Control afterwards, costing a median 2.99 ms, 82 allocations,
52,120 requested bytes and 46,968 additional live bytes. The startup
difference includes that deferral. At first presentation the new build
retained 206,101 extra bytes. Workbench creation and opening account
for 282,912 more, the baseline SCM stage for 23,715 fewer and the frame
for 53,096 fewer. Linux, Windows ConPTY and the online suite remain
unverified in this batch.

### Mounted test move at `a288e763d`

After the release follow-up, the first compilation found name collisions
in the Multi Diff fixtures. The mounted cases now share the existing
imports. On macOS arm64, `zig build check-tests check-workbench -j2
--summary all` passed all 124 steps with zero production exceptions.
This checked compilation and reachability. Runtime results above predate
the moves.

### Preview pointer delivery at `19cb3974d`

On macOS arm64, `zig build test-tui -Dtest-filter=preview
-Dtest-workers=4 -Dfast-dev -j2 --summary all` passed 93 steps with
76 passes and two skips. Mounted relative and external links, scrolling
and drag selection now use window hit testing. The installed suite and
timing measurements above predate the change to the preview listener.

### Registered pane input at `5ed258d34`

On macOS arm64, `zig build check check-workbench check-tests test-tui
-Dtest-filter='Workbench:' -Dtest-workers=4 -Dfast-dev -j2 --summary all`
passed 133 steps and 366 filtered tests. The architecture checker reported
zero production exceptions. The mounted Extension Details test now targets
the dependency link through the window. The viewer test checks focus
before zoom, press modifiers and the wheel factor. The installed results
above predate these listener changes.

### Installed Markdown and image preview checks

On macOS arm64 at `665804580`, a fresh `zig build test-e2e-local
-Dtest-workers=4 --prefix "$prefix" -- --suite offline --test markdown
--artifacts-dir "$artifacts"` passed the installed Markdown script,
including multi-click selection, scroll synchronization, disclosures
and external links. This is one installed scenario after the listener
changes. The 86-case result remains tied to `37ed11b92`.

After the image tests moved, `zig build test-tui -Dtest-filter=image
-Dtest-workers=4 -Dfast-dev -j2 --summary all` at `455f83f55` passed 93
steps with 46 passes and one skip. The new fallback button case releases
outside the button, confirms the image survives, then clicks inside to
reopen the same input as text.

### Editor groups, title controls, status bar and Explorer tests

Across `90e65bcef` through `e4d9fb94a`, all 56 moved cases retained their
names and assertion counts. `zig build check-tests check-workbench -j2
--summary all` passed all 124 steps on macOS arm64 at `e4d9fb94a` with
zero production exceptions. This checked compilation and discovery,
before unused import cleanup at `22d2d4534`.

### Layout, services, parts and extension tests

At `667735ddc` on macOS arm64, `zig build check-tests check-workbench
-j2 --summary all` passed 124/124 steps with zero production exceptions
after resolving a shadowed name and an unused layout binding. This
covers compilation and discovery of the 78 additional moves. It does
not rerun the installed application.

### Mounted suite verification on 2026-12-17

At `12be5829d`, all 311 titles from `455f83f55` were accounted for
in their recorded destinations. The multisets of test names and
`testing.expect*` / `t.expect*` calls across changed Zig files matched.
This comparison checks for dropped cases and assertions. The TUI root
also discovers top-level tests from suites it now imports.

On macOS arm64, `zig build check check-tests check-workbench test-tui -Dtest-workers=4 -Dfast-dev -j2 --summary all`
passed 133/133 steps with zero production import exceptions. The
unfiltered TUI run passed 2,728 tests and skipped 96. This batch
includes compilation of the other layer roots. Installed application
and performance results remain tied to their earlier production revisions.

### Theme event ordering and context menus on 2026-12-17

On macOS arm64, `zig build check check-workbench test-tui
-Dtest-filter=theme -Dtest-workers=4 -Dfast-dev -j2 --summary all`
passed 62 tests at `ab02998ad`. Replacing the filter with `iconMode`
passed two tests at `b8f2ebbfc`. Both passed 117/117 build steps with
zero production exceptions. These checks precede the file icon binding
change at `a1d7022f0`.

### Workspace and profile event checks on 2026-12-17

On macOS arm64, `zig build check check-tests check-workbench test-tui -Dtest-workers=4 -Dfast-dev -j2 --summary all` at
`8a44eaf5e` passed 133/133 steps and 2,728 TUI tests with 96 skipped.
This includes the file icon picker, Search and notification changes.

At `3f3cd376d`, the `readcrumb` filter passed all 25 workbench
tests. The mounted test still compared a canonical path with a resource
pair and failed compilation. After updating the comparison and adding
the no-folder transition, `zig build test-tui -Dtest-filter=readcrumb
-Dtest-workers=4 -Dfast-dev -j2 --summary all` passed all 18 tests at
`17d60f0d1`. See [workspace and profile changes](workbench-shell-inventory.md#workspace-and-profile-changes).

### Window keybinding checks on 2026-12-17

The [method review](workbench-shell-inventory.md#keybinding-lookup-and-invalidation)
covers updates, command labels and Quit while Quick Input has focus.
On macOS arm64, the same combined fast-dev command as the workspace
checks at `909f1ddb8` passed 2,729 TUI tests with 96 skips. The build
failed the architecture check because the keybinding service imported
the concrete editor service through the watermark dependency cycle.
At `56eded7a5`, the editor supplies a shortcut lookup callback.
`zig build check-workbench check check-tests -Dfast-dev -j2 --summary all`
passed 127/127 steps with zero production exceptions. This follow-up
compiled the tests without running them.

### Native host and resolver checks on 2026-12-17

At `1f5c4386d` on macOS arm64, `zig build check check-tests check-workbench
test-tui -Dtest-workers=4 -Dfast-dev -j2 --summary all` passed 133/133
steps with 2,729 tests passed, 96 skipped and zero production exceptions.
This run covers the [native host requests](workbench-shell-inventory.md#native-host-requests),
including the modal shutdown guard, and the revised editor shortcut
callback. Installed application and performance results above still
refer to their stated revisions.

### PTY transport checks on 2026-12-17

See the [method review](workbench-shell-inventory.md#terminal-transport-readiness)
for ownership of reads, cancellation and process selection. The checks
below used macOS arm64 and Zig 0.17.1.

* At `aa8f338b8`, `zig build check check-workbench test-platform
  test-workbench -Dtest-filter=host -Dtest-workers=4 -Dfast-dev -j2
  --summary all` passed 127/127 steps, 38 tests and two skips.
* At `afbcca7f5`, `zig build check check-workbench check-tests test-platform
  test-workbench test-tui -Dtest-filter=terminal -Dtest-workers=4 -Dfast-dev
  -j2 --summary all` passed 143/143 steps, 630 tests and 80 skips with
  zero production exceptions. The mounted cases include simultaneous editor
  and panel exits, final output ordering and terminal reuse.
* A fresh package at `afbcca7f5` built successfully. Selecting the
  Linux-only `tasks` case on macOS stopped the runner before execution.
  `zig build test-e2e-local -Dtest-workers=4 -j2 --prefix "$prefix" --
  --suite offline --test terminal --test hot-exit-reload --test quick-input
  --test git-pager --artifacts-dir "$artifacts"` passed all four selected
  cases. The full offline suite and benchmarks remain at their earlier
  checkpoints. The Windows pipe deadline and Linux task script still
  need their native runs.

### Editor navigation checks on 2026-12-17

On macOS arm64 at `7ceed68de`, the new group-aware History case was
the only failure in 193 mounted cases. The stack contained the shared
file in groups 0 and 1 followed by a different file in group 1. The
first Back opened the shared file in group 0. Passing the recorded
group to the editor service fixed that selection. See the
[method comparison](workbench-shell-inventory.md#editor-navigation-and-picker-focus)
for the upstream owners and the status picker focus changes.

At `542b6bc66`, `zig build check check-tests check-workbench test-tui
-Dtest-filter=MountedTests -Dtest-workers=4 -Dfast-dev -j2 --summary all`
passed 133/133 steps and all 193 cases with zero production exceptions.

### Untitled and extension runtime checks on 2026-12-17

See the [method review](workbench-shell-inventory.md#untitled-editor-matching-and-extension-runtime)
for the two service lifetimes. Both checks used macOS arm64 Debug and
reported zero production exceptions.

* At `ff83873fb`, `zig build check check-tests check-workbench
  test-workbench -Dtest-filter=editorResolverService -Dtest-workers=4
  -Dfast-dev -j2 --summary all` passed 135/135 steps, eight workbench
  cases and two language server cases.
* The extension runtime check at `f0da5f85d` caught two incompatible
  pointer comparisons. After explicit conversions at `8a22ea7f8`,
  `zig build check check-tests check-workbench test-extension-host
  -Dinterop-filter=extensionHostRuntime -Dfast-dev -j2 --summary all`
  exited successfully with 134/134 steps and eight tests passed. The host
  logged unsupported text search provider registration and telemetry RPCs.
  Zig printed a `failed command` line after that stderr output despite
  the successful exit and eight passes. This check covers the runtime
  fixtures, including restart, without repeating the installed suite.

### Markdown preview checks on 2026-12-17

At `7f41f545e` on macOS arm64, `zig build check check-tests
check-workbench test-workbench test-tui -Dtest-filter=markdown
-Dtest-workers=4 -Dfast-dev -j2 --summary all` passed 138/138 steps
with zero production exceptions. The run passed 233 TUI cases, 165
workbench cases and 547 language server cases. Four were skipped.
See [preview configuration](workbench-shell-inventory.md#markdown-preview-configuration)
for the source-specific lookup and event lifetime. This covered
resource overrides with a test service and live updates in a mounted
preview. It did not exercise a multi-root workspace in the installed app.

### Quick Input blur checks on 2026-12-17

At `6f6fc16a0`, `zig build check check-tests check-workbench test-tui
-Dtest-filter=quick -Dtest-workers=4 -Dfast-dev -j2 --summary all`
passed 133/133 steps with 70 tests passed, one skipped and zero
production exceptions on macOS arm64. The
[editor blur case](workbench-shell-inventory.md#quick-input-and-editor-blur)
uses document events to check cancellation and focus restoration.

### Model registration and settings checks on 2026-12-17

At `752175f3a`, `zig build check check-tests check-workbench test-tui
-Dtest-workers=4 -Dfast-dev -j2 --summary all` reported zero production
exceptions, 2,730 passes, 96 skips and two failures on macOS arm64.
`test-workbench -Dtest-filter=documentsAndEditors` passed all six cases
including the model replay, filtering and disposal test.

* Accessible View showed an empty summary on the original side of a diff.
  Narrowing hover dismissal to Quick Input restored the text. The extended
  case also caught focus loss when closing the hover. After moving focus
  behind the show event at `a64da9098`, `test-tui -Dtest-filter='accessible
  hover uses' -Dtest-workers=1` passed both cases in Debug.
* In a separate Debug run the Git shared working file case failed at
  `smoke.test.zig:1736`. Automatic inline mode had been disabled, but the
  diff opened inline. A deterministic test at `502fb1440` reproduced an
  older queued settings read overwriting this setting after a successful
  write. The pin’s `ConfigurationService.writeConfigurationValue` reloads
  the affected configuration after the queued write. Minecode reads all
  scopes together and now retires any earlier read before reloading.
  The initial Git failure did not record which settings read was applied.
* At `677d294b9`, `check check-workbench test-tui -Dtest-filter='shared
  working files'` passed 117 steps and both cases with zero production
  exceptions. `test-workbench -Dtest-filter=SettingsWatcher` passed four
  cases including both watcher tests. These focused runs used `-Dfast-dev
  -j2`. The full TUI suite and installed scenarios predate these fixes.

### Group input checks on 2026-12-17

At `6cb3c8e1c`, `zig build check check-workbench test-tui -Dtest-workers=4
-Dfast-dev -j2 --summary all` passed 2,732 cases with 96 skips, one
failure and zero production exceptions on macOS arm64. This includes
the Git and hover fixes above and window pointer delivery to both diff
gutters and the Settings modal.

The Search Editor context toggle failed at `searchEditorModel.test.zig:183`
in a focused Debug run. The hit was the toggle, but the group listener
redirected the press into results after the target detached during focus.
At `7cea694e2` the results editor receives its own DOM mouse events.
`zig build check check-workbench test-tui -Dtest-filter='search editor'
-Dfast-dev -j2 --summary all` passed 117 steps and both filtered cases
with zero production exceptions. The full batch was not repeated.

### Diff input and language associations on 2026-12-17

These focused Debug runs used macOS arm64, Zig 0.17.1, `-Dfast-dev -j2`
and the same upstream pin. The installed and performance checkpoints
above predate these changes.

* The initial `Diff` batch passed 126 cases, skipped one and failed the
  glyph hover case. The two extension-host cases in this batch used
  `-Dinterop-filter='async content hovers'` and passed. A traced run located
  a missing move after re-enabling hover. A second traced run exposed the
  missing leave. The [group review](workbench-shell-inventory.md#group-pointer-and-tab-dispatch)
  records both causes.
* At `f5540c9bf`, the `files.associations` filter passed three cases,
  including [unmounted registration](workbench-shell-inventory.md#configured-language-associations).
  Both `test-extension-host -Dinterop-filter='public reference commands'`
  cases passed, including selection delivery before the next command.
* At `87b2d9529`, `zig build check check-workbench test-tui
  -Dtest-filter=hover -Dtest-workers=4 -Dfast-dev -j2 --summary all`
  passed all 117 steps, with 76 passes, three skips and zero production
  import exceptions. This includes the previously failing glyph hover.
* At `1f598c5c6`, `zig build test-tui -Dtest-filter=diff -Dtest-workers=4
  -Dfast-dev -j2 --summary all` passed all 93 steps with 140 passes and
  eight skips. The Git Graph test verifies one trusted press in the
  modified editor and one collapse or expansion per disclosure click.
