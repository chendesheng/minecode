# Design and implementation notes

minecode is a path-for-path Zig port of a pinned VS Code tree, rendered in a
terminal instead of a browser. This document is the detailed design,
implementation and porting record: file ownership, event flow, performance
measurements, deliberate terminal adaptations and the remaining gaps. It was
split out of the README so the README can stay a short project page.

Start with [Architecture and boundaries](#architecture-and-boundaries) for the
layer model, then jump to the area you are changing. The porting rules
themselves live in [AGENTS.md](../AGENTS.md), user-facing setup lives in
[Using minecode](usage.md), the current ownership and remaining gaps live in
the [workbench audit](workbench-audit.md) and [view audit](view-audit.md), and
the missing user-facing commands audit lives in
[missing-commands.md](missing-commands.md).

Completed implementation plans and audits are removed after their work lands;
`git log -- docs/` keeps their history.

Editor command registration uses the contribution owners and editor action
registry. Cursor undo is an editor-owned event subscriber; column selection
uses the cursor column-selection state and configuration service. Clipboard
commands share the platform clipboard contract, while the terminal binding
stores the local copy metadata and writes OSC 52. External clipboard input
normally arrives through terminal paste events. Compare with Clipboard
explicitly requests a native text read. Built-in extensions receive the same
contract as `IExtensionContext.clipboard`; the native Helix and Vim `+`/`*`
registers use it. Find and suggest commands target their mounted controllers;
suggestion details focus belongs to the suggestion widget.
Editor default keybindings are declared next to their commands, as upstream's
`kbOpts`: `Editor.ShortcutAction.keybindings` for core editing commands,
contribution shortcut declarations, `Action2.keybindings` for editor actions,
and the clipboard contribution's clip chords. They are registered once in the
ported `KeybindingsRegistry`. The editor keybinding host resolves them after a
focused widget input or DOM text selection had its chance, preserving the
terminal dispatch order; the workbench host resolves workbench and editor-action
defaults. Copy is `Ctrl+C` (upstream's primary chord) with `Ctrl+Insert` kept as
the classic terminal chord. The integrated terminal still receives `Ctrl+C` as
the shell interrupt. TerminalInstance checks the resolved command before
writing to the PTY. A workbench shortcut bubbles to the window resolver.
TerminalConfigurationService subscribes to settings and rebuilds the set
of skipped commands on changes. The default list includes the pinned
contribution IDs and Minecode's existing terminal shortcuts. Suggestions
also require a recognized shell prompt. The wire decoder supplies Ctrl,
Alt and Shift. The Meta branch currently has synthetic coverage only.
Copy feedback is a terminal adaptation. The editor exposes `flashRanges` for
the ranges a successful copy or modal yank consumed. Each editor projects its
own model ranges into inline decorations so splits can share a model and keep
independent feedback. The UI library schedules expiry and requests repaint.
The File contribution opens resource comparisons through the editor service.
Disk and clipboard snapshots use distinct URI schemes. The working side
shares its text model with the open editor. File, folder and workspace
dialogs use Quick Input; Explorer file/folder creation and rename use the
inline input box in the Explorer row. The bulk edit service records the
creation/rename operation for undo.
`NativeWorkspacesService` supplies the recently opened files, folders
and workspace configurations from application storage. The terminal uses
the service directly in place of the Electron IPC proxy. It is available
during initial folder registration. List changes are published after
persistence. Local paths and a single 500-entry list remain adaptations.
Separate file and workspace limits, the Git filename exclusions and full
URI identity rules remain portable gaps. There is no Dock or Jump List
integration. After confirmation, Clear Recently Opened clears the global
list and then the current workspace's recent files. The editor navigation
stacks are separate.

Editor-tab palette and context-menu operations share editor group actions.
Close All Editor Groups uses the shared dirty-editor confirmation and then
collapses the surviving empty groups, keeping one editor group.
Line-operation actions produce atomic model edit batches, retaining upstream
selection mapping and translating character and EOL boundaries to native
UTF-8. The breadcrumb and tree toggles update configuration; the editor
area toggle uses the same maximization service as the panel title action.
Each menu listens to the context it evaluates. An overlay carries its
parent's change emitter alongside the value lookup. Immutable contexts
need no subscription. The terminal delivers changes synchronously, without
the browser menu debounce.
The navigation and reopen actions resolve `IHistoryService` on invocation.
Editor restoration resolves history before opening the editor barrier
even for a fresh window. This is the terminal activation point for the
pin's eager service. The descriptor binds context keys and file, editor
and storage listeners. History releases them before those services close.
The Reopen Closed Editor action registers the upstream Ctrl+Shift+T binding.
History commands operate on the HistoryService's scoped filtered stacks and
update navigation context keys as their entries and current indices change.
The indentation-size and find-match pickers are editor-owned, and detach their
callbacks before an editor/model is destroyed. Find with Arguments changes the
find state and the mounted widget follows its state-change event.
Resource commands share the file-command resource resolver and label service,
and reveal through the registered Explorer view. Focused-part resize and
F6 traversal use the layout service. Terminal profile selection writes
configuration, and the native terminal service resolves it on the next launch.

## Contents

- [Architecture and boundaries](#architecture-and-boundaries)
- [Performance](#performance)
- [Upstream pins and checkout](#upstream-pins-and-checkout)
- [Logging](#logging)
- [File watcher](#file-watcher)
- [Node extension host](#node-extension-host-experimental)
- [Language features and built-in extensions](#language-features-and-built-in-extensions)
- [Extensions management and detail editor](#extensions-management-and-detail-editor)
- [Build, packaging, and CI](#build-packaging-and-ci)
- [Browser demo](#browser-demo)
- [Terminal host and window I/O](#terminal-host-and-window-io)
- [Workbench](#workbench)
- [Tokenizer](#tokenizer)
- [View model](#view-model)
- [TextMate engine](#textmate-engine)
- [Markdown](#markdown)
- [TUI editor](#tui-editor)
- [Editor contributions](#editor-contributions)
- [Editor groups, tabs, and sessions](#editor-groups-tabs-and-sessions)
- [Porting status and roadmap](#porting-status-and-roadmap)
- [Additional ported layers](#additional-ported-layers)
- [Notifications](#notifications)

> The sections are implementation records, not a tutorial. GitHub's outline
> view lists the H3 subsections.

## Architecture and boundaries

`minecode` ports the editor, view/model layers, workbench services and the
extension-host bridge of VS Code into Zig, then replaces the browser only at
the outer edge: a cell-grid DOM/layout/paint library, a terminal event loop,
a native POSIX PTY or Windows ConPTY and libghostty-vt for the integrated terminal, and a Node process
for the real extension host. Upstream files are never modified. Behavior is
ported into `src/vs/...` at the mirrored upstream path, and built-in
extension sources into `src/extensions/...` mirroring `vscode/extensions/...`.

Native command owners use `vs/base/node/processes.zig`. As with Node,
`spawn` returns a `ChildProcess` with piped streams when requested, and
`kill()` reports whether the termination request succeeded. `wait(io)` reaps
the child and returns its exit status. `killAndWait(io)` also handles cleanup
on cancellation and error paths. On Windows, Git, Markdown rendering,
the extension host, and ConPTY attach each launch to its own Job Object before
resuming its primary thread. Explicit cancellation terminates the job,
including descendants launched by wrappers. Normal completion releases the
job handle so helpers with an independent lifetime can continue. Upstream's
shared `vs/base/node/processes.ts` uses `taskkill /T` for Windows tree
termination. The Zig implementation holds the job handle from launch.

The pinned upstream tree is the specification. A similar-looking terminal UI,
a passing test or a smaller shell file is not fidelity on its own. New feature
work follows the upstream owner, service, registry, contribution and lifecycle
structure; a prerequisite contract is ported instead of bypassed with a
special case in the application shell. Unavoidable terminal adaptations are
stated in the file header and the relevant design document.

| Layer | Path | Role | May depend on |
| --- | --- | --- | --- |
| Portable port | `src/vs/`, `src/extensions/` | Editor core, view/view-model/controller, workbench services and parts, built-in extensions | Zig std and the standalone `textmate/` package |
| Terminal host | `src/vs/workbench/electron-browser/` | Desktop composition, readiness loop, native service adapters and remaining input routing | Workbench services and `ui/` |
| Terminal test harness | `src/tui/` | Integration tests, fixtures, golden frames and benchmarks | Production desktop bootstrap and `ui/` |
| UI library | `ui/` | Standalone DOM-like tree, style cascade, box layout, cell renderer, widgets | Zig std only |
| TextMate engine | `textmate/` | Standalone port of `vscode-textmate` | Zig std only |
| Node bridge | `host/` | Bundles and launches the pinned Node extension host; IPC transport | pinned `vscode/` |
| Browser demo | `web/` | Static page that boots the native aarch64 binary on unkernel and renders it with Ghostty | built binary, unkernel, Ghostty |
| Oracle tooling | `scripts/oracle/` | Neovim and Helix cassette recorder/replay for conformance tests | `helix/` for recording only |

Two dependency rules keep the port testable and honest:

- `src/vs/` never imports `src/tui/`. Feature modules and extensions do not
  depend on the concrete Workbench or the native window. Native capabilities
  reach them through narrow interfaces, explicit callbacks and services.
- `ui/` and `textmate/` are standalone packages outside `src/`. They must not
  import anything from `src/`, so both can be tested, benchmarked and reused
  on their own.

The editor composition entry point `src/vs/editor/editor.all.zig` installs the
built-in contributions for each widget, including detached editors, split
views and both sides of a diff. The folding contribution follows model and
language-configuration events, owns its provider requests and window deadline,
and saves its memento through the widget's contribution registry. The terminal
margin reads fold state and dispatches clicks through the attached control.

The standalone packages have their own READMEs:
[`ui/README.md`](../ui/README.md) and
[`textmate/README.md`](../textmate/README.md).

Workbench startup, layout, registries, context keys, parts, notifications and
restoration belong to `src/vs/workbench/browser/workbench.zig`. The native
window and readiness loop live under `src/vs/workbench/electron-browser/`.
The split is tracked in the
[Workbench port audit](workbench-audit.md), the terminal-side substitutions in
[Terminal UI](terminal-ui.md), and the view ledger in [View audit](view-audit.md).

The root context service retains string values and publishes changes only
when values differ, including nested arrays and objects. Binding a key
publishes its default to existing listeners. The focused list supplies
its tree context. Active and visible editor events drive comparison keys.
A Settings modal can therefore have focus while a comparison remains
visible. The terminal shares a command scope across groups and retains
per-group title menu contexts. It also allows swapping the two retained
sides of a read-only Git snapshot.

As in VS Code's `Workbench.renderWorkbench`, workbench parts attach elements
to one document. The host updates the mounted views and calls
`ui.Window.render` once. Layout, stacking, clipping, hit testing and terminal
output belong to `ui/`. The sidebar and panel create
their title areas before their content, following `Part.create`. They share
`CompositePart.showComposite` and `hideActiveComposite` in `PaneCompositePart`,
detaching inactive content and reattaching the same element on return.

The activity bar registers DOM buttons for view containers and overflow.
The sidebar reuses those listeners in the horizontal composite bar. The
registered pane composite service opens the selected view. Sidebar title
buttons own their command and hover state. The status bar
and activity bar share `GlobalActivityActionViewItem` for Manage, with the
menu anchored to the invoking element. The menu offers the two locally
registered settings actions. Status bar labels handle click, Enter and Space.
The part owns hover, focus and the context menu. Its navigation commands
continue through the shared keybinding service. A status input uses the
listeners on its own `InputBox`.

EditorPart reports index changes to groups when the grid changes. The
empty group accepts focus on its mounted container. Compiled extensions
register key handlers in the parent window's registry. The focused text
pane can be either side of a comparison. The terminal editor relays
keydown through ViewController and ViewUserInputEvents before DOM defaults.
A listener can cancel the original event, including Tab traversal.

Each editor group mounts a tab list. Tab labels and close controls are
descendants of their tab. `MultiEditorTabsControl` handles selection, menus,
keyboard navigation and drag start. `EditorDropTarget` uses the element under
the pointer and its bounding rectangle for insertion and delayed activation.
The terminal drag session supplies motion and release outside the tab strip.
The panel title owns its composite and toolbar listeners. Moving focus along
the composite bar leaves the active panel unchanged until Enter or Space.
Terminals supply key-down only, so actions that use key-up upstream activate
on key-down here. Middle-button and context presses use mouse-down.

`ViewPaneContainer` mounts each registered pane body in the shared document.
Focus events update the active pane. Header buttons expose their expanded
state and handle keyboard navigation, resizing, reordering and title actions
through the container. Mouse and wheel events bubble to the mounted body.
Virtualized lists set `data-index` on each visible row and resolve a nested
label or icon by walking up from the event target. The view model owns
scrolling, so the enclosing scroll view leaves wheel events to that listener.
Problems, Output and the refactor preview handle input in their own subtrees.
Apply and Discard use button clicks, including cancellation when the pointer
is released on another control.

`Layout` and `EditorPart` place separator elements over the workbench and
group boundaries. The sash listener retains its split during a drag and
forwards motion to the split model. `ViewPaneContainer` and
`TerminalTabbedView` use the same window listener lifetime for their own
drags. The terminal toolbar, instance list, split handles and emulator panes
are DOM targets. The terminal host supplies process I/O, sizing and mouse
reporting to applications running inside the terminal. Terminal instances
in the panel and editor share the same renderer. It places a block caret
relative to the focused container. The active split supplies the offset.
Code editors publish their primary ViewCursor relative to the focused
editor root after rendering. The same path handles a split, a nested
diff, Multi Diff and the read-only Accessible View. The painter applies
layout offsets and clips once. EditorPart owns group focus and layout.

Keydown travels from the focused control through its composite to the
window keybinding service. A view can consume the event before an enclosing
shortcut runs. Desktop bindings include the terminal aliases for splitting
groups, navigating comparisons and focusing the status bar. Tab commands
share the window resolver and its user overrides. When Tab moves focus,
the active editor traverses its local focus scope before workbench part
navigation chooses the next visible part. Search Editor
listens to its results editor's mouse events and reads the reported click
count on release. The host still decodes terminal input, selects the active
focus scope and delivers unclaimed shell input to the PTY.

## Performance

The TUI targets a reasonable default **Debug** build; no ReleaseFast step is
required for the measurements below.

TextMate uses the upstream `editor.maxTokenizationLineLength` default of
20,000 UTF-16 units in the foreground and background worker. At the limit it
returns an unstyled token and carries the previous grammar state forward.
Wrapped rows share the piece tree’s last visited model line. A retained row
keeps its immutable text while edits invalidate the tree’s reference.

- Workspace watching starts in the `AfterRestored` phase, after the first
  frame, and `fileService.watch` is asynchronous. On macOS the recursive side
  uses FSEvents (constant-time subscribe); Linux and non-FSEvents macOS builds
  run the kqueue/inotify scan on a watcher worker thread. Opening a folder
  therefore no longer walks the whole workspace on the UI thread before first
  paint. The remaining pre-paint costs are theme discovery, workbench setup,
  and Source Control view setup. `main.log`
  records `startup:` stage timings (`workbench-init`, `themes`,
  `workspace-git`, `first-frame`, `after-restored`) for diagnosing them.
- Interactive file and directory workflows use the window-owned `ui.WorkerIo`
  instance (`async_io`) and start with `Io.async`. The fiber stays on the
  window thread and awaits detached work on the backing `Io.Threaded` pool:
  opening a file (read + BOM decode +
  canonical path), expanding an explorer directory, loading image tabs and
  Markdown images, and fetching remote Markdown images. File opens, external file
  reloads, image tabs, themes and keybindings wake the window on completion.
  The window thread installs each result. Explorer listings and watched
  settings files and Markdown image/diagram/math loads use the same wakeup. Startup and session restore use synchronous
  file opens. Settings changes initiate the asynchronous
  configuration/theme/text-file reload flows. Window-initiated settings edits
  are serialized and complete after the updated configuration and change
  event are installed. Bulk file edits and extension `workspace.fs` requests
  suspend while native path operations run on the worker; provider listeners
  and undo bookkeeping stay on the window. External HTTP(S) opens also
  delegate the native opener subprocess to a worker. Startup scans and
  extension-host local-file `openPath` calls still use the synchronous path;
  Explorer single clicks use the async preview open. The foreground TextMate
  grammar and language-configuration loaders still read synchronously at
  catalog reload and language change; the workbench language catalog owns that
  I/O and the editor document only applies the resulting catalog.
- Startup opens files after the sidebar and active editor pane have their
  dimensions. Wrapping uses that pane width on its first pass, and a later
  width-only resize reuses previous break positions. Wrapping reads the model’s cached
  last-visited line. The first-frame log
  includes the active editor's full wrapping pass count.
- Extension configuration contributions are applied as one delta before the
  host reads the effective configuration. The local IPC launcher also passes
  its endpoint through the legacy `--socket` argument so a previously
  installed host bundle can still connect after the upstream IPC environment
  migration.
- The overview ruler is a view part. Changes to its markers, cursor, or geometry
  update its retained rows. Scrolling moves the thumb over those rows.
  JSON/JSONC document synchronization follows model events, so opening a
  different language with the JSON server running leaves the idle UI asleep.
- Edits apply the model's raw changes through
  `ProjectedViewModelLines.applyRawChanges` instead of re-wrapping the whole
  file, matching upstream's incremental view-model update. A keystroke lets
  the token store invalidate from the edited line and tokenizes from the first
  invalid line; it no longer forces a refresh of the whole visible range.
- Scrolling goes through the ported upstream pipeline: the wheel is owned by
  the `EditorScrollbar` view part (`mouseWheelScrollSensitivity`,
  `fastScrollSensitivity`, clamped by the same scroll state), and the vertical
  position lives in a line-granular `ViewLayout` instead of an editor field.
  The layout emits upstream's `ViewScrollChanged`; `ViewLines` reuses the
  overlapping rendered-line window, re-renders only lines invalidated by the
  view events, and paints the retained output. The editor keeps a retained,
  windowed line DOM (only the visible `ViewLine` elements are attached); a scroll
  updates their box geometry and leaves their text nodes alone, an entering
  line gets a new node, and a changed line rewrites only its own runs.
  Layout boxes and clients can retain detached runs. Once their last owner
  releases them, the DOM frees the runs and their node-local storage.
  Text runs share interned paint styles keyed like CSS classes (`mtk*` +
  decoration classes). A scroll no longer rebuilds the whole editor model,
  the line DOM or the workbench chrome.
- The workbench parts and their widgets mount into one window document. The
  status bar, pane titles and editor lines retain their elements across frames.
  View bodies build rows under their assigned parent. ListView and ui.RowHost
  pool visible rows across scrolls.
- The Unicode line-break property tables are decoded at compile time instead
  of rebuilt on every `layoutTree` call, which removes a fixed per-layout cost
  from every surface. The paint path also has an ASCII fast path.
- Color-only ANSI transitions preserve the other rendition attributes and
  border pen. Changing a syntax token's foreground no longer resends the
  same background, and RGB values use bounded decimal encoding rather than
  generic formatting.
- Folding is scheduled like upstream: a 200 ms minimum debounce, coalesced while
  typing, and driven by the main-loop tick. Fold commands and gutter clicks
  still compute immediately.
- Bracket matching queries the model without forcing whole-document syntax
  tokenization. The initial bracket tree scans text or already available
  tokens; subsequent edits reuse unchanged subtrees and seek past them without
  scanning their text.
- Visible-line tokens are forced synchronously for the viewport. An incremental
  scroll tokenizes only the new lines; a jump tokenizes the visible range from
  a guessed start state instead of walking every line from the first invalid
  one. The remaining lines are tokenized by the upstream-shaped threaded
  TextMate worker (one dedicated thread, state/token deltas applied on the
  TUI loop). The ported `DefaultBackgroundTokenizer` remains the fallback for
  disabled async tokenization, too-large models, tests and non-TextMate
  tokenizers. The first open of a language still loads its TextMate grammar
  once per process on the worker.
- Idle maintenance repaints are coalesced: while background tokenization is
  running the main loop repaints at most once per 8 ms (the final delta always
  paints). Folding/bracket-guide passes and input are not delayed. The
  extension-host pump also skips rebuilding the editor-tabs spec list when the
  tab set, active tab and dirty flags are unchanged.
- The retained editor view bounds its box arena at 32 MB; the UI library
  bounds the per-solve layout scratch on the incremental `layoutSubtree` path
  and marks the tree for a full rebuild when it is crossed. Its
  `RetainedViewPartHost.rebuildSubtree` lets `BoxTree.rebuildSubtree` refresh
  the element style and inherited pointer, avoiding a redundant zero-delta
  translation. Both are terminal retained-view boundary adaptations, not
  changes to the ported view pipeline.
- The TUI process uses a stack-trace-free `DebugAllocator` in Debug builds.
  The debug allocator's unwinding used to be 70-94% of active CPU in the
  end-to-end profile; safety checks and the leak report at exit are kept, and
  the test suite still uses the fully instrumented testing allocator.
  To diagnose a runtime leak with allocation stack traces, use
  `zig build run -Dallocator-stack-traces=true -- <folder> [<file>...]`.
- `zig build bench-open` runs the opt-in `benchmark:` tests: open stages, edit
  stage breakdown, one-line/page/wheel scroll frames, a full-workbench scroll
  frame, word-highlight scanning, and the viewport-tokenization contract. Pass
  `-Dbench-file=<path>` to benchmark another file (default
  `src/vs/workbench/browser/workbench.zig`).
- `zig build bench-ui` runs the standalone `ui` library's TermDOM-style stress
  scenarios: startup/first paint, large DOM/box derivation, retained scroll and
  line edits, wrapped paragraphs, flex, cell borders, ANSI encoding and
  focus/hover/hit testing. The runner reports first-iteration and median
  timings, an allocation mode and baseline deltas; there is no JIT warmup, so no
  iteration is discarded. The `Linux (tests)` CI job runs the filtered
  stress tests plus timing/allocation benchmarks and publishes the assembled
  markdown report as an artifact and in the job summary. Its `UI benchmark
  regression` step measures the revision that last updated
  `ui/bench/baseline.jsonl` on the same `ubuntu-24.04` runner and compares
  the candidate against it. The check fails on a median timing
  regression above 50 % (10 µs absolute floor) or a requested-bytes regression
  above 5 %; a new label is reported, a removed or renamed label fails. The
  baseline is recorded by the `Benchmark baseline` workflow (a dispatch uploads
  an artifact, a push to the reserved `benchmark-baseline` branch commits it
  back) and never on a developer machine, because the medians are
  runner-specific. A calibration scenario that does not touch the library
  scales the recorded medians by the current/recorded ratio, so a slower
  GitHub runner does not fail the gate; allocation counts are not scaled.
  `bench-open` stays diagnostic: its default fixture changes with unrelated
  work. See [`ui/README.md`](../ui/README.md).
- The native Helix/Vim command path uses a command-local borrowed text reader,
  avoiding whole-document snapshots in common LF motions. Helix multi-cursor
  grapheme-boundary scans are cluster-local rather than rescanning the
  document.

## Upstream pins and checkout

The upstream tree is embedded as the `vscode/` git submodule, pinned to VS Code
**1.147.0** at commit `e31c2e52f563620846caab877103f630ea361b9c`. That is the
exact tree the port inventory, generated extension-host RPC table and line
counts were taken from. The `1.147.0` release tag points at a different commit
(`8a14f0cc`), so pin the commit, not the tag.

The submodule is shallow (`.gitmodules` sets `shallow = true`), so cloning does
not download VS Code's history and the checkout is pinned to the recorded
commit. Git's submodule initializer may also fetch the current default-branch
tip at depth 1; that tip is not checked out.

```sh
git clone <repo-url>
cd minecode
# Run in a new or existing checkout (normal development):
git submodule update --init --depth 1 vscode third_party/oniguruma ui/third_party/ImageMagick ui/third_party/zlib ui/third_party/libpng ui/third_party/libjpeg-turbo ui/third_party/libtiff ui/third_party/lunasvg
```

Initialize `vscode-textmate/` only for upstream comparisons. The Zig port,
test fixtures and upstream license are checked in under `textmate/`.

`helix/` is a third, shallow submodule pinned to Helix **25.07.1** at commit
`a05c151bb6e8e9c65ec390b0ae2afe7a5efd619b`. It is the source of the Helix
reference cassettes only: it is not a port target, must not be edited, and is
not built locally. Initialize it only when working on the cassette recorder:

```sh
git submodule update --init --depth 1 helix
```

The Helix recording runs in GitHub Actions
(`.github/workflows/record-cassettes.yml`) from that submodule plus
`scripts/oracle/helix/record.patch`. The Neovim cassette recorder is local and
uses only a developer virtualenv. Replay is hermetic:

```sh
zig build test-oracle
```

See [scripts/oracle/README.md](../scripts/oracle/README.md). Both recorders
capture the visible text height and the viewport top-left
(`scroll.top_line`/`scroll.left`), and replay asserts them alongside text,
mode, selections and cursors. Every cassette has a `seed.buffers` array and
`states[].buffers`; a single-document case is a one-item array. Cases with
`kind: "workbench"` seed named buffers and assert the active document, all
buffer texts, split orientation, spatial group order, per-group tab order and
the active tab/group through the real terminal workbench. The editor replay
also asserts the rendered caret and painted selection, not only the raw
`selections` fields, so the block cursor's screen position is part of the
conformance contract. The pinned Helix harness disables LSP, so the
`helix_lsp_*` LSP-action cassettes assert that the key sequence leaves editor
state unchanged; the command mapping is covered by `helixEngine.test.zig`, and
server-backed LSP semantics remain in the extension-host mock-LSP suite. The
Helix pin is coupled to its patch and the committed cassettes; bump them
together.

The reference replay uses the pinned Helix scratch buffer's tab indentation
default. In the application the Helix indent/unindent commands use the active
editor model's indentation options, but preserve Helix's transaction-based
selection mapping rather than replacing selections with entire lines.

Helix line commands share the line calculation from `Range::line_range`.
An exclusive endpoint at column 1 places the final selected grapheme on
the preceding line. Empty ranges stay on their own line. Opening below
uses the line of the preceding grapheme even at an empty EOF point.
Joins map the original selection offsets before changing the document.
`Alt-J` selects each space inserted by the join.

Counted Helix commands consume their count where the pinned commands read
`cx.count()`: viewport scrolling, counted line opening and dot repeats,
window-top/bottom targets, surround nesting, history/buffer traversal and
undo/redo loops. The sticky `Z` prefix clears a pending count like Helix's
sticky keymap node. Undo groups record the final projected selection when
they close, so redo restores the reference's range and direction.

Helix follows `ui::raw_regex_prompt` in `helix-term/src/ui/mod.rs`.
The status input's `on_change` callback drives live previews for `/`, `?`,
`s`, `S`, `K` and `Alt-K`. Each edit and Enter use the selections saved
when the prompt opened. Escape restores them and the saved top view line.
The modal host exposes vertical scrolling only. Minecode clears a preview
on empty input and reports invalid regexes on submission in the status
area. The pinned Helix prompt skips empty updates and uses a popup for
invalid regexes.

Helix prompt previews, committed searches and repeats use the same match
selection logic. The ordered edges of the primary selection determine
where to start, and the editor model handles wraparound. The direction of
`/` or `?` applies only to that prompt. Each `n` or `N` step replaces the
primary selection in Normal mode or adds a new primary in Select mode.

The native Vim engine combines operator and motion counts and distinguishes
an omitted count (`dG`) from an explicit line number (`d1G`). Linewise
operations share a range ending at the last selected line's content.
The register includes a final newline. Deletion consumes the following
separator when available and the preceding separator at EOF. This keeps
the register contents consistent when the file lacks a trailing newline.
Normal-mode numeric edits follow Neovim's default `nrformats=bin,hex`.
Counts also follow Vim for insert-entry commands (the entered text is
repeated when leaving Insert or Replace mode), `S`/`D`/`C`, `J`/`gJ`,
dot-repeat (an explicit count replaces the recorded count), undo/redo and
history steps, screen-line and viewport scrolling, `%`, `g_`, `*`/`#`,
`z` viewport alignment, and Visual `>`/`<`. Visual operators consume an
unused count instead of letting it leak into the next command.

Vim `O` and `o` call the editor's insert-line-before and insert-line-after
operations. The editor positions the cursor on the new line and applies the
language's indentation rules. On Escape, the cursor backs up one character
within the current line and stays put at column one.

Neovim's Visual anchor and active cursor are inclusive. The Vim engine
keeps these endpoints across motions, searches and `gv`, then projects
them into directed, half-open `Selection` values. Character selections
include the active character. Line selections include the final separator
when present. Blocks use visible columns, translated to UTF-8 byte columns
and clipped separately on each row. The Vim cassette harness compares
both logical endpoints and the ranges stored by the editor.

Helix and Vim key sequences are tested primarily through reference cassettes.
The Helix corpus reuses selected Vim seeds with Helix-specific commands and
independently captured selection endpoints. The host stores the primary
selection first. Helix rotation, register paste and sequential numeric edits
use document order and preserve the primary index across that conversion.
Normal-mode paste selects the inserted ranges, while Select-mode paste maps
the original ranges through the edits.
Native Helix tests cover editor integration such as bare cursor positions,
fresh undo history, clipboard state, wrapped lines, comment tokens and
command dispatch. The remaining
unported Helix behavior is the tree-sitter text objects/body motions, shell
pipes, DAP, `Alt-u`/`Alt-U`, Unicode case mapping and the unimpaired `[`/`]`
family; those keys report an explicit unavailable status where they are
mapped. `g.` reads the last change position from the editor undo stack, and
`gw` is an editor-only word-hint overlay. `F4` adds a TUI-specific flat
focus-hint overlay over visible DOM focusable/interactive elements and the
workbench's hit-tested tabs, tree rows and status entries. F4 recognizes
pointer declarations from both class and inline styles, so a fold glyph in
a diff has its own target. Descendants that only inherit the pointer do
not get extra labels. The desktop registers `minecode.action.focusHints`
as an Action2 with a default F4 binding and no palette entry. The overlay
consumes the wheel and restores focus on close. The hints controller
subscribes to window resize on first use and disposes the listener with
the overlay. Only a changed viewport cancels hints. The controller
applies a committed word selection or activates the target. Both simulated
and native presses and releases enter `WindowQueue.dispatchPointerInput`.

Native and cross builds use the `third_party/oniguruma` git submodule by default,
pinned to Oniguruma **6.9.10** at commit
`4ef89209a239c1aea328cf13c05a2807e5c146d1`. Initialize it with
`git submodule update --init --depth 1 third_party/oniguruma` before
building. Linux, macOS and Windows statically link the same pinned sources.
Developers can explicitly select system libonig with `-Donig-static=false`
or by supplying system library paths.

Without an initialized `vscode/` submodule, `zig build` still works with the vendored
grammar and theme fallbacks in `src/support/` (Zig, TOML, YAML and Markdown,
plus Dark+); the remaining upstream syntax/theme assets, language
configurations and the Node extension host need `vscode/`.
The host bundle always reads the pinned `vscode/` submodule; there is no
checkout override, so the protocol table and bundle cannot drift apart.

Bumping the pin is not a routine dependency update: the generated protocol
table and the ported line counts are tied to this commit. Move the submodule
checkout, rerun `node host/generateProtocol.js`, and update this section,
`AGENTS.md` and the pin in `docs/` in the same change.

Notes for the Zig 0.17 port:

- `@cImport` was removed in Zig 0.17, so `oniguruma.h` is translated by the
  build system (`addTranslateC`) and imported as the `oniguruma` module. The
  build searches the standard Homebrew and Linux prefixes for the header and
  library. The editor tokenizer uses the standalone `vscode_textmate` package
  in `textmate/`; Zig/TOML/YAML/Markdown fallback grammars and the fallback
  Dark+ theme are vendored under `src/support/`.
- `std.io` was replaced by the `std.Io` reader/writer interfaces; the app
  receives its `Io` instance through `std.process.Init`.
- `std.ArrayList` is unmanaged in Zig 0.17. The owner supplies the allocator
  for growth and cleanup. Helpers that fill caller-owned lists use the
  caller’s allocator, including when the caller uses a scratch arena.

## Logging

The TUI logs through the ported service in
`src/vs/platform/log/common/log.zig` and `logService.zig` (the upstream
`AbstractLogger`/`AbstractMessageLogger`, `AdapterLogger`, `BufferLogger`,
`MultiplexLogger`, `NullLogger`, `createUnexpectedErrorHandler` and
`format`). `src/vs/platform/log/common/fileLog.zig`
is the terminal host: it keeps one synchronous `main.log` and writes the same
line format as upstream's `FileLogger`:

```text
2026-11-17 03:36:00.568Z [info] workbench ready: 2 tab(s)
```

The file lives in the terminal user data directory's `logs` folder
(`~/Library/Application Support/minecode/logs/main.log` on macOS,
`$XDG_CONFIG_HOME/minecode/logs/main.log` on Linux,
`%APPDATA%\minecode\logs\main.log` on Windows); the upstream
`--logsPath <dir>` switch overrides the directory. Timestamps are UTC because
the terminal host has no time-zone database.
Console loggers, the URI-keyed `ILoggerService` registry and the log-output
picker are not ported: the TUI owns the terminal (alternate screen, raw mode)
and has a single log file instead of per-channel resources.

Because the alternate screen belongs to the TUI, nothing may write log output
to stderr while it is active. `src/main.zig` installs `std_options.logFn` from
`src/vs/platform/log/common/processLog.zig`, which routes `std.log` lines —
including libghostty-vt's parser diagnostics such as unimplemented OSC
sequences — through the same `ILogger` into `main.log`. The file logger's level filters them as usual (its `info`
default drops engine `debug` lines); if no log file is available, engine logs
are dropped while the TUI is running instead of painting over the cell grid.

Crash reports are the exception: `panic` and the SIGSEGV/SIGBUS/SIGILL/SIGFPE
handler leave the alternate screen, re-enable wrapping/cursor visibility and
restore raw mode before the Zig stack trace is printed to stderr. The trace
therefore stays on the normal screen after the editor exits instead of being
written to a discarded alternate screen.

## File watcher

The workspace watcher is the ported parcel watcher, started through the
upstream-shaped async client in `src/vs/platform/files/node/watcher/watcherClient.zig`.
`WorkspaceWatcher` is registered in the `AfterRestored` workbench phase, after
the first frame; `fileService.watch` only queues the request, and the recursive
scan runs on a watcher worker thread instead of the UI thread. This mirrors
VS Code's watcher utility process without an Electron process: the worker
thread is the terminal transport, and the watcher implementation itself is
unchanged. Stopping the watcher cancels an in-progress recursive scan
cooperatively, so quitting does not wait for a large tree walk.

`files.watcherExclude` (upstream defaults plus the user setting) and
`files.watcherInclude` are wired.

The worker waits on native filesystem and control handles until the next
debounce, throttle, snapshot, or suspension deadline. On macOS, CoreServices
delivers FSEvents on a serial dispatch queue. A pipe wakes the worker and a
synchronous queue barrier drains callbacks before stream state is freed.
Recursive subscription takes constant time. The stream compares file birth
times with the watch start time to classify ambiguous modifications. It passes
up to eight literal exclusions to CoreServices and applies the full exclude
list in the worker. Single-file native watches use kqueue on the parent and
target. After subscribing to a visible file outside the workspace, the worker
compares its size and modification time with the version the editor loaded.
A change during registration goes through the normal file-change event.
Builds targeting macOS from a host without the SDK also use kqueue
for recursive watching and preserve the native spelling of Unicode paths.

Linux shares inotify descriptors across overlapping watches and releases them
when the last subscriber detaches. Windows uses 64 KiB overlapped directory
reads and one-shot thread-pool waits to signal a shared readiness event.
Teardown waits for cancellation to complete before releasing the buffer.

Unchanged requests retain their subscriptions when workspace folders or
configuration change. File requests and suspended paths can subscribe to an
existing recursive watcher. Suspended requests without a covering watcher use
a 5007 ms stat interval. Explicit recursive polling uses temporary snapshots.
Changes are reported in the requested path namespace, including symlinked
roots, and coalesced deletions precede additions and updates. The registered file service
shares equivalent requests until the last consumer disposes its handle. The
disk provider owns the native watcher client. Provider registrations forward
watch errors and URI change events to the service. A private extension watch
receives only its own correlated events.

## Node extension host (experimental)

The workbench half of VS Code's extension system is being ported under
`src/vs/workbench/services/extensions/` and `src/vs/workbench/api/`. The Node
extension host itself is reused, not vendored: the launcher in
`host/extensionHost.ts` bundles the module graph reachable from the pinned
tree's `src/vs/workbench/api/common/extensionHostMain.ts` with esbuild, so a
full VS Code `out/` build is not required.
The local transport follows VS Code's IPC endpoint contract: Unix domain sockets
on macOS/Linux and native named pipes on Windows. The Node launcher and WorkerIo
RPC dispatch are shared. The extension startup worker waits for Ready on
the frame queue's condition with an absolute deadline. Cancellation wakes
that wait before joining the worker. After handoff the reader posts the
window task on complete frames and EOF.
Windows CI includes a pinned Node-host startup and
extension activation/RPC interop test. The integrated terminal's Windows
ConPTY worker runs inside the pty host process; readiness and exit cross the
host IPC endpoint and are consumed by the terminal loop. Its native runtime
tests still require Windows verification. The local
extension-description delta dispatches affected points through the registered
ExtensionsRegistry handlers shared by startup and live changes. Configuration
defaults and schemas are registered/deregistered by extension identity before
the host registry delta. Commands, contributed native views and terminal
profiles reconcile their owned registrations. The workbench language catalog
publishes changes to shared editor documents; the TextMate grammar handler
stops the native worker before replacing its definitions and recreates modes
through the tokenization registry's change events. Snippet completion results
own their strings so replacing the snippet cache cannot invalidate a pending
suggestion session. Color/file-icon theme handlers replace their contributed
registries and apply the configured theme through the existing theme service.
The remaining extension-point and activation gaps are recorded in
[`extensions.md`](extensions.md). The local
MainThreadTerminalService owns extension terminal API subscriptions to shared
TerminalService and TerminalInstance events. Extension-owned pseudoterminals
use TerminalProcessExtHostProxy rather than a native process; contributed
panel profiles activate their provider and launch through TerminalService.
The workbench registers task commands at startup. The first command,
extension-host attachment or task status listener creates the window's
`ITaskService` and binds its context keys. Configured `.minecode/tasks.json`
tasks also work without a Node host. The service owns provider fetching and
resolution, task identity, selection, lifecycle subscriptions,
process-ready/exit events for
CustomExecution, terminate/restart/rerun commands and running-task context.
The Restored status contribution owns the status item and build progress.
At Eventually, automatic tasks consult the workspace trust and configuration
services and listen for task configuration changes during discovery. The
terminal uses a dialog for permission and a command to open the task file.
Version 2.0 process/shell tasks load with OS overrides,
workspace/user variables, dependsOn sequence/parallel graphs and build/test
groups; the profile's `User/tasks.json` and the tasks section of a
`.code-workspace` are also read. Commands include Run Task, Build/Test Task,
Rerun Last, Restart/Terminate, Show Running Tasks, Configure Tasks, Open
Workspace/User Tasks and Show Task Log. The tasks output channel is registered
before the service and can be selected from the Output panel.
The task log can reveal an already active channel while preserving editor
focus. Output actions share the channel picker with the mounted view.
Save Output As keeps the channel selected at invocation through the path
prompt. The terminal uses Quick Input for one local destination and
does not implement the native multi-file save dialog.

Terminal logical lines (including wrapped rows) feed the StartStop collector;
the built-in matcher registry covers `$msCompile`, `$tsc`, `$tsc-watch`, `$go`,
`$gcc`, `$jshint` and `$lessc` with the shared MarkerService, so a failing C#
build publishes diagnostics and the next successful build clears them without
touching Roslyn's markers. `dependsOn`-only compound tasks are represented without an execution and
complete through lifecycle events after their dependencies; parallel dependency
graphs start all dependencies before waiting. The service also
converts legacy 1.0.0/0.1.0 command tasks, resolves
interactive `${input:promptString}`/`${input:pickString}` values and emits
task state changes. Running Tasks listens at Restored. At Eventually,
`RunAutomaticTasks` checks the application setting `task.allowAutomaticTasks`
and handles `folderOpen` tasks once. It waits up to ten seconds for a task
configuration change if the first lookup is empty. The service translates
local `tasks.json` file changes into the task configuration event. A terminal
dialog supplies the automatic task choices. The local task system is ready
synchronously and has no reconnection barrier. Selected roots are implicitly
trusted. Requests for other local resources share a pending decision per
canonical path. Restricted mode remains unported.
Single-line and multi-line extension-contributed
`problemPatterns`/`problemMatchers` are resolved from the host descriptions;
background `beginsPattern`/`endsPattern` sequences toggle the task's
active/inactive lifecycle, and `${input:}`/`${config:}` values are resolved by
the task service. Recently run tasks are persisted in profile storage and
offered from the picker, and `applyTo` filters consult open editors. The
workspace/profile task files are associated with a built-in JSON schema for
validation and completion. Native task terminals stay mounted after exit.
As in VS Code's `TerminalProcessManager.relaunch`, each run resolves the
executable, working directory, arguments and environment through the same
path as the initial launch. Minecode does this in
`TerminalService.resolveLaunchOptions` before handing the process to the
local PTY. Shared panels can reuse a terminal across tasks. The terminal
preserves output, shows the reuse message and honors `presentation.clear`
and `presentation.echo`.
A typed `Task` model now parses execution, source, group, presentation and run
options and is consumed by lifecycle/dependency checks, selection/recent
pickers, task identity, matcher/collector selection and
`TerminalTaskSystem.launchConfig`; the JSON DTO remains the extension-host
event/configuration exchange shape. Rerun Last Task re-resolves configured tasks by id when
`runOptions.reevaluateOnRerun` is set (the default), `instanceLimit` permits
multiple concurrent instances, and `runOptions.instancePolicy` is applied when
the limit is reached, including the prompt instance picker. The extension event bridge now uses the typed model for
custom-execution and definition metadata while retaining JSON for the wire
payload. The task model, configuration conversion, problem matchers and
collectors, task service and terminal lifecycle, commands/quick pick/status,
Tasks output channel and extension bridges are ported with tests. Remaining
platform prerequisites outside the task layer are pty-host process reconnection
across window reloads and the browser editor-backed output filter widget and
category list. Output channels now own read-only editor documents and the
Output panel mounts them through the ported read-only editor view, with
TextMate syntax highlighting for `log` channels and explicit channel
`languageId`s, editor selection/copy/wheel handling and upstream smart scroll
through `output.smartScroll.enabled` / `outputView.scrollLock`. Its text filter
(Ctrl+F, Escape clears), per-level log filters, clickable file links, clear,
open active log file, save active output and auto-scroll commands remain
available; filters apply through editor hidden areas and find decorations.
The inline filter widget, parsed log-entry/category filters, compound logs,
output link decorations and raster minimap remain portable gaps.

MainThreadTesting connects extension controllers to the window's shared test
collection, profile service and result service. The Testing contribution
mounts a Test Explorer pane through the same view registry and pane container
as other contributions; collection/result events update its tree and context
keys. Opening a leaf runs `vscode.revealTest` with tree focus preserved.
The command looks up the item in ITestService and reveals directories
through Explorer. For files it passes the original range start to the
opener. The pinned Testing command formats a colon between line and
column, while `extractSelection` only parses a comma there. This opens
the requested line at its first column. Tracking moved tests through
decorations, revealing filtered items and closing error peeks remain open.
Run and failed-rerun actions use the test service's owned
asynchronous requests. The resolved-run cancellation source is keyed by run
ID, so cancellation reaches the original run-handler RPC token and the
extension's test tracker. Execute Using Profile selects a matching non-debug
profile from the shared quick input; the chosen controller/profile and test
IDs flow through the same resolved-run request. Refresh owns cancellable window work, flushes the real
controller diffs, and publishes refreshing context and completion events.
Results contain test/task messages and actual output;
the Test Results panel displays task output and selected messages. Editor
decorations, native TestCoverage results and persistent results remain unported.
The Go extension's separate legacy coverage command instead registers
TextEditor decoration types; the window's CodeEditorService owns those
registrations and tracks their current model ranges. The existing
DecorationsOverlay projects authored background colors into view lines.
The terminal supports RGB/RGBA/hex backgrounds and whole-line/range drawing;
other decoration render options and multiple simultaneous mirrored editors
remain gaps.

The main-thread document actor creates unique `untitled:/Untitled-N` models
through the untitled service and shared text-model resolver, with initial
contents and language IDs retained for the document lifetime. The editor
service opens the already-created resource, so extension reports such as Go's
configured tools report no longer require a fake disk file. Untitled inputs keep their writable model reference and report dirty changes.
For editor associations, an unnamed untitled model supplies its language’s
first registered extension even before an editor is visible. Only filename
matching uses that extension. The editor’s support check receives the original
URI. A comparison can mount two independent untitled inputs. Save As, associated
file locations and changing the encoding of an untitled model remain gaps.

The registered configuration defaults include the upstream editor model
indentation and file-formatting properties used by language-server clients.
These are language-overridable schema defaults, not the detected options of
the active editor. The file settings are exposed to extensions; registration
alone does not implement the corresponding save participants.

The desktop registers Git Base before Git to honor the manifest dependency.
The built-in extension host activates them in registration order and
deactivates them in reverse order. In minimal windows without language
features, the Git Base folding provider is omitted. Git owns
repository discovery, watches, status, the read-only `git:` filesystem
and the SCM and quick-diff registrations. Git Base contributes commit
message folding. The pinned catalog supplies language definitions, grammars
and icons. The native extensions use the same registration path in windows
with and without a JavaScript host. The pager skips Git activation.

Following `extensions/git/src/main.ts`, the Git extension owns the model,
commands and filesystem provider. Minecode constructs them at a stable
address before activation so native actions can borrow them. The pin
constructs the model inside activation. With `git.enabled` off, Minecode
skips discovery and provider registration. Disabling Git cancels discovery
and detaches the active-repository listener. SCMViewService owns the active
repository and pinning policy. On enable the Git model subscribes and
applies the current selection before listening for later changes.

The model scans workspace folders on workers and listens for visible
editors, workspace folders and possible new repositories. As in Git's
`Model.openRepository`, the worker resolves the common Git directory.
Its parent is the trust target before the initial status read. Linked
worktrees and submodules can therefore share a grant while each status
read still runs in its own checkout. The
workbench keeps SCM views available to other providers. `MainThreadSCM`
continues to register independent providers from third-party extensions.
The Changes view resolves the inline group command through
`SCMResourceGroupContext` and passes the clicked group. Git accepts the
native `working` and upstream `workingTree` group IDs. The toolbar has
one inline slot. Resource rows resolve their own menu in group scope,
with room for three inline actions. Git combines untracked and tracked
changes in the working group and supplies a distinct untracked context.
Resource actions currently receive one resource. Git reads
`git.openDiffOnClick` when resolving the default command. The editor
commands `_workbench.open` and `_workbench.diff` accept resource URIs
in the active group. The optional diff label goes on the modified side.
Separate descriptions, column and option handling, untitled resources
and external opener delegation remain open on this path.

The native Git command contribution resolves an explicit resource URI or
the active editor for `git.openChange` and `git.openFile`. Going back to
the same working file preserves the selection. Comparisons can read a
live text model even when no ordinary file tab owns it. The Git smoke
test uses a text file. Notebook comparisons and multi-resource selection
remain open. A discard prompt retains the repository root and relative
path. Confirmation rechecks the repository and Git status before a
restore or permanent file deletion. Both publish disk provider changes.
Trash support remains open.

Queued writes refresh their own repository before ending the operation.
The history provider listens for the operation result, including failures,
before the command completion callback runs. Explicit refresh also emits
an operation result so the Graph can clear its outdated state even when
the ref names have not changed. Completion still reads status and refs
synchronously. Moving those reads off the window remains open.

The native provider carries the SourceControl argument
through its context. For Commit & Push and Commit & Sync the remaining
argument is the post-commit command ID. The observable button responds
to status, operations and configuration. Publish still needs a configured
remote because the provider picker cannot yet publish to a new remote.
Branch-protection prompts and remembering post-commit choices remain open.
The Git repository clears its input after a successful commit, so a
failed hook or canceled confirmation leaves the message available.
The staged, all, amend, sign-off and empty commit actions use the same
commit flow. An amend ends after the commit. Only the explicit push and
sync actions queue transfers after committing. Fetch offers the upstream
remote first when several are configured. Pruning, rebase and follow-tag
commands use the repository operation queue.
Merge and rebase share reference selection with branch creation. The
selected repository's status controls the abort command context keys.
During a merge or rebase the Git action button shows Continue and omits
post-commit choices. A resolved rebase continues with the existing
message using Git's noninteractive editor override. The status model
currently checks the rebase directories instead of loading the full
upstream rebase commit object.

Optional JavaScript dependents load small API adapters. The Git adapter
gets repository snapshots and events from `MainThreadGitExtensionService`.
The adapter revives URIs, dates, buffers and events. Git queries for refs,
branches, commits, blobs, history, patches and statistics run in Zig.
Extensions can edit the SCM input and stage or unstage files. Branch
creation, checkout, stash operations and commits use the repository queue.
The API sends a deferred reply after refreshing status. Host shutdown
detaches outstanding replies while the native queue retains ownership of
its operations. Remote and worktree management, configuration, and some
API options and commands remain incomplete. Git Base
remote-source callbacks run in the JavaScript host. SSH prompts, integrated
terminal Git helpers, third-party history, artifact UI, input validation,
timeline and file decorations remain incomplete.

The built-in Git extension and extension host use `WorkspaceTrustManagementService`
to check canonical local paths. Selected workspace roots confer trust in the
current window. Approving a resource request stores the displayed folder URI
in `content.trust.model.key` at application-shared machine scope before
continuing. Descendants inherit the grant. Cancel stores nothing. The terminal
uses the user data directory as its shared data home. Live changes between
running processes, trust management UI and restricted mode remain unported.
The workspace `saveAll` request resolves through
`IEditorService`, deduplicates modified documents across editor groups and
awaits their ordinary save participants and disk writes before replying. Untitled
Save As remains unsupported rather than reporting a successful save. Cursor
selection mirroring uses the editor's public model-selection event, as in
`MainThreadTextEditor`, and publishes the change before a subsequent
extension command reads `activeTextEditor.selection`.

The bundle must come from the **pinned VS Code 1.147.0** tree (commit
`e31c2e5`): the Zig workbench's generated RPC actor table only matches that
version, and a mismatch makes every handshake call land on the wrong actor.
`host/build.js` refuses any other version instead of producing a bundle that
fails at runtime.

## Language features and built-in extensions

The shared workbench registers delayed language feature and marker
decoration services. Problems and Outline can use those services before
compiled extensions activate. Document symbols follow provider events.
Decorations attach to existing models and follow model creation and
disposal. The desktop's LanguageExtensions owner starts the JSON client
binding, activates providers for normal startup or the first Markdown
preview link, and unregisters them before root service disposal. The
desktop still supplies the settings loader and native resolver.

The native build installs the pinned built-in manifests and declarative assets
under `share/minecode/extensions` beside the `bin` directory.
Startup scans this catalog for languages, grammars, snippets and color themes.
Keep both directories together when moving the editor. `zig build builtin-extensions`
installs the catalog on its own. See the [extension tracker](vscode-builtin-extension-status.md)
for the contributions currently connected to the editor. The markdown language
therefore gets its upstream `<!-- -->` comment rule, bracket pairs, auto-closing
pairs and off-side folding even when the built-in grammar was already bundled.

The editor's `AutoClosingOpenCharTypeOperation` matches the longest configured
opener whose prefix is present at every cursor. JavaScript's `${` therefore
matches only after `$`, leaving `{` available for ordinary blocks. A closing
suffix already supplied by a contained pair is reused. For multi-character
openers, the cursor applies the typed character and any indentation change,
pushes an undo stop, then checks the model version, selections and typed text
before inserting the close. This follows `cursorTypeEditOperations.ts` and
`cursor.ts` using UTF-8 byte columns and a Zig value for the follow-up edit.
The terminal does not deliver browser IME composition events. The language
configuration loader does not yet expose per-pair `beforeText` expressions.

Minecode discovers repository extensions in `.minecode/extensions/` under
each startup workspace folder. The workspace convention replaces upstream's
explicit installation of workspace extension locations. The declarative
registry merges their languages, TextMate grammars, snippets and themes with
enabled installed contributions before resolving grammar injections. Matching
VS Code's `dedupExtensions` (`system < user < workspace`), workspace
extensions overwrite enabled installed extensions with the same ID (while
explicitly disabled installed IDs keep their disabled state), followed by
workspace folder order. The Node host, profile management and configuration
defaults use installed extensions only.

The workbench owns the language catalog. `WorkbenchLanguageCatalog`
(`services/language/common/languageCatalog.zig`) registers the bundled language
subset and the declarative scan's language contributions, resolves each
language configuration (contributed `language-configuration.json`, then the
embedded asset, then the terminal comment/bracket/folding fallback) and
registers contributed TextMate grammars with the tokenization feature. Editor
documents apply it through the editor-owned `LanguageCatalog` contract
(`editor/common/services/languageCatalog.zig`); an editor-only document without
a host catalog stays plaintext. A late extension scan rebuilds the catalog and
reloads it into every open editor, including diff panes created outside the
catalog-aware constructors.

The JSON and Markdown servers are path dependencies with independent test
binaries. Both expose `Server.textDocument()` using the shared
[typed LSP requests](../language-server/lsp.zig). Requests borrow UTF-8
inputs and can pin a document version. Each server owns its open documents.
The workbench owns the worker queues, cancellation and provider registration.
It transfers owned buffers on open and resync, then sends incremental changes
through the same API as standalone consumers. The packages share portable
URI, glob, regex, slug and numeric helpers with the editor. The executable
still compiles the imported Zig modules together. TextMate retains its
line-oriented tokenizer API.

JSON, JSONC and snippets editors use the built-in native Zig port of
`jsonc-parser`, `vscode-json-languageservice` and `json-language-features`
(`json-language-server/`), linked
directly into the `minecode` binary with no Node process or `lib/minecode`
asset. The service activates lazily on the first `json`, `jsonc` or `snippets`
document, running on one `ui.Worker(ServerCommand, Response)` thread with a
server-local `ui.WorkerIo` backed by the workbench's `worker_io`. Commands and
responses cross the worker's non-blocking message channel, and edited document
buffers are transferred in-process as owned UTF-8 text on open/resync and
incremental UTF-8 byte deltas on edits; the service never reads edited
documents from disk. Syntax and schema
diagnostics are pulled after edits and shown as severity-colored squiggle
underlines over their ranges in the editor, in the `Problems` panel view and in
the status-bar counts; `Ctrl-Space` completion (with `textEdit` ranges, kinds
and snippets), hover, formatting, document symbols and breadcrumbs come from
the same in-process service. User settings (`json.validate.enable`,
`json.format.enable`, `json.format.keepLines`, `json.maxItemsComputed` plus one,
language-scoped `editor.foldingMaximumRegions` and `editor.colorDecoratorsLimit`
plus one, `json.schemas`, `json.schemaDownload.enable`,
`json.schemaDownload.trustedDomains`, `http.proxy` and `http.proxyAuthorization`)
are mapped into `JsonServiceOptions` and the trust-gated schema request service
(`http.proxyStrictSSL`, unsaved open schema document lookup and extension-contributed
JSON language participants remain documented gaps). Breadcrumbs and the Outline
pane share a cancellable outline request for a document version. Sticky Scroll
requests ordered provider groups asynchronously. The terminal dispatches
completed JSON diagnostics and outlines on its event loop. `Go to Symbol in Editor`
opens the picker while awaiting the same shared outline. Indentation comes from
the built-in `extensions/json` `language-configuration.json`, loaded by the
workbench language catalog.

The window supplies a typed `markerService` before Ready because tasks
and file configuration are constructed early. VS Code registers a delayed
singleton. Here the window owns the backing storage through disposal of
editor decorations. Problems status and activity resolve the service when
restored and read existing markers before responding to new changes.

`src/extensions/json-language-features/client/src/jsonClient.zig` owns
worker activation, schema changes and settings. The embedded client
invalidates JSON and JSONC files in batches. Per-schema filesystem watchers
remain open. The workbench language service forwards initial and later
rich language requests from each synchronized document. A JSONC to JSON
transition during startup shares the first job. The client remains alive
until editor disposal can cancel pending hover requests.

`services/language/common/jsonLanguageFeatures.zig` tracks open editor
documents from model events (open on JSON-like language, incremental UTF-8
delta when the version advances by one, full replacement on flush/EOL/version
gap, close on language change or document disposal), converts the protocol
results, publishes diagnostics to the marker service and registers completion,
document symbols, document/range formatting and hover with the shared
`LanguageFeaturesService`. JSON hovers compose with other matching language providers; the real
server result replaces the TUI word-under-cursor fallback for JSON documents;
a removed or added provider takes effect through the normal registry change
events. Pending diagnostic and hover requests are cancelled when the document
closes or the client is replaced. The editor keeps only the text model and the
edit application path.

The main-thread extension host and the compiled JSON and Markdown clients
subscribe through `mainThreadDocumentsAndEditors.observeDocuments`. They
receive synchronizable models already in the model service and later model
additions. Language activation separately listens to rich language requests.
Desktop startup registers the settings registry and the workspace together.
The JSON client uses the same registry as Preferences for settings schemas.

The compiled Markdown extension in `extension.shared.zig` binds the
document observer, workspace symbols, file references and link updater.
The workspace symbol registry belongs to Search. Quick Access, the compiled
extension and the Node host share one instance per workbench.
Its adapter consumes workspace changes and the stable configuration
binding. File events use the same canonical resource keys as the models.
The embedded client also receives directory and linked-resource changes
outside the Markdown file glob used in `client/client.ts`.

Markdown editors use a native in-process language service
(`markdown-language-server/`); see [Markdown language features](#markdown-language-features).
Its source map, coverage ledger and terminal adaptations live in the
[service README](../markdown-language-server/README.md).

The generic Sticky Scroll contribution now follows upstream
`StickyModelProvider` ordering: `outlineModel`, then the syntax folding
provider, then indentation. Syntax ranges arrive asynchronously and a valid
empty result stops the chain, while an absent result falls through. Provider
registration/removal and per-provider change events schedule a debounced
update; a monotonic update serial prevents a late reply from replacing a newer
model.

TypeScript and JavaScript editors use VS Code's real
`typescript-language-features` extension when the runtime has been
provisioned. The extension is activated by `onLanguage:<id>` after the document
delta is queued; its own tsserver client provides semantic/syntax diagnostics
(shown as squiggly underlines, overview marks, the Problems view and the workspace count),
`Ctrl-Space` completion, hover, `F12`/`Ctrl-]` go-to-definition,
`Ctrl-F12` go-to-implementation, `Shift-F12` go-to-references, the
`Go to Declaration`, `Go to Type Definition`, `Peek References` and
`Find All References` commands, Open Definition to the Side (configured split
direction), and Peek Definition/Declaration/Type Definition/Implementations.
Each editor owns a lazy references controller. The terminal zone ports the
reference peek widget: a horizontal split with an embedded preview editor and
an asynchronously resolved reference tree (file groups with count badges,
source previews with match highlights, a missing-preview placeholder), a
persisted split ratio and height, the `file dirname - References (n)` heading,
reference decorations tracked through preview model edits, and cross-editor
widget transfer during reference navigation. Peek/Goto References, Show
References/Locations, Find References and provider navigation use the widget
with upstream open/side/goto selection semantics, alternative-command
handling, configuration-driven multiple-result behavior, next/previous,
focus-toggle and close commands, and provider-aware palette preconditions.
The tree-focus commands use a widget-owned `referenceTreeFocus` context key
(in place of the workbench list-service focus and collapse predicates, which
the terminal tree does not register).
Browser tree drag-and-drop and fuzzy tree filtering are the main omitted
browser-only pieces. The separate references-view extension keeps its own
history view. Other language features include
`Ctrl-Shift-O`/`Ctrl-O`/`gO` go-to-symbol, `Alt-F` document formatting and
breadcrumb document symbols. Without the extension bundle, TS/JS tabs keep the bundled
grammar and indentation behavior. The extension host receives the extension's
`contributes.configuration` defaults, so settings such as
`js/ts.format.enabled` resolve like VS Code. Position-bearing RPCs (diagnostics,
completion/hover ranges, formatting edits, document changes and selections) are
converted between the host's UTF-16 code units and the editor's UTF-8 byte
columns. CodeLens providers are mirrored with their real document URIs; the editor
mounts and resolves visible lens commands in model-anchored rows. Semantic
tokens and inlay hints render through model decorations and injected text.
The label menu resolves registered symbol actions against the hint target.
Open Link uses the opener service and preserves one-based UTF-16 selection
fragments until the destination is available. Command links require
explicit opt-in by the caller. Continuous link decoration, colors and call
hierarchy still lack terminal renderers. Multiple results with the configured
peek behavior open in the reference widget (or navigate directly for
`goto`/`gotoAndPeek` preferences). Code actions use the editor lightbulb and
action menu.
Extension configuration writes persist
through the user/workspace/folder configuration service; explicit memory-target
writes are session-only.

The editor core itself stays UTF-8: model text, positions, columns and edit
offsets are byte-based, and core code never converts to or from UTF-16. This is
a deliberate difference from VS Code, whose string lengths and columns are
UTF-16 code units; for example `TextLength` and `TextChange` serialization use
UTF-8 byte lengths. UTF-16 conversion is confined to the extension-host RPC
boundary (the TextMate engine defaults to native UTF-8 byte offsets). Cursor
visible columns are computed over UTF-8 grapheme clusters.

Extensions can also contribute language features through the ported
language-feature bridge: hover, completion, definition, declaration,
implementation, type definition, references, document symbols, code actions and
document/range/on-type formatting register in `LanguageFeaturesService`.
Definition links to provider-backed non-file URIs use `ICodeEditorService`
and the shared text-model resolver, preserving the URI query and target
selection rather than rejecting generated/virtual source locations. The
real Node Quick Diff fixture also verifies navigation to the virtual model.
The upstream model-and-position location commands aggregate and deduplicate
providers through the same Go-to-Symbol owner, resolve unopened documents and
retain the destination's original UTF-16 ranges for public API results and
navigation. `goToLocations`/`peekLocations`/`showReferences` use the shared
terminal reference picker, so a contributed CodeLens can open its real
references instead of dropping the command. The fixture verifies cross-file
selection after a non-BMP character on the destination line.
Diagnostics feed the marker service, which paints severity-colored squiggly
range underlines, overview-ruler marks, the `Problems` panel view and the workspace
error/warning/info status counts. Hovering a squiggle (or `gh` with the caret in
the range) shows the severity and marker message, linked diagnostic code and
related locations in the content-hover popup. Related locations open the actual
resource and reveal their UTF-16 position; the terminal's status actions can be
activated by mouse or keyboard. Editable markers query their full diagnostic
range for quick fixes and transfer the resolved provider set to the shared
action widget without a second query. The View Problem command and F8 /
Shift+F8 navigation use the live marker list and the shared PeekView widget,
including cross-file problem navigation and the registered title menu.
Contributed marker-hover actions use the owning editor's context. The hover
accessible view exposes the current rendered parts, supports verbosity
adjustment and restores focus to its originating editor.
The Problems table uses the label service's workspace-relative file
label for display and text filtering. Tree filtering matches the resource
basename. Source, code and tree resource matches use `matchesFuzzy2`,
with the port's ASCII case folding and UTF-8 byte offsets. Messages and
table file labels use `matchesFuzzy`.
Selecting a problem highlights its code range
in the editor while the Problems view owns focus. Hover, completion, the
navigation actions, breadcrumb symbols and document formatting are wired to the
terminal editor. Code-action providers also drive the shared action widget,
lightbulb and registered editor commands on the focused model, including both
diff panes. Resolved workspace text edits use the URI model and bulk edit
services; edits targeting the live writable editor preserve snippet tabstops
and choice state in the independent snippet controller. Edits to other
resources use the upstream plain-text fallback. Mixed literal and snippet
edits participate in the same workspace undo group. The registered snippet
navigation and acceptance commands use the focused editor's context.
Refactor preview uses checked changes and retained read-only
multi-diff models. Workspace file create/delete/copy/rename operations also
participate in shared undo groups, retaining binary file contents and dirty
working-copy snapshots across native moves. Refactor auto-save uses the
configured `files.refactoring.autoSave` policy and saves only affected dirty
working copies (including unmounted file models). Hover and code-action provider
results support asynchronous cancellation; other
`MainThreadLanguageFeatures` methods remain incomplete.

Extension quick inputs use the registered `MainThreadQuickOpen` actor and
the same native quick-input service as the palette. One-shot asynchronous
picks and validated inputs settle on the owning session's accept, hide or
cancellation; persistent pickers and input boxes emit active, selection,
value, button, accept and hide events back to the pinned host. The terminal
input widget masks passwords before creating text nodes, uses whole-cell
buttons and displays title, prompt and validation text. Ctrl+Space toggles
the active item in a multi-select picker, and Tab traverses its header and
item buttons. Resource-specific icon/label expansion, detailed validation
severity styling and native file/folder dialogs remain incomplete.

Contributed tree views are registered from extension manifests in
`ViewsExtensionPoint`, using the existing view registries, descriptor models
and sidebar PaneView factory. The `MainThreadTreeViews` actor translates the
pinned host's child batches into stable handle-owned items in the shared
AsyncDataTree. Child replies update the view on the dispatcher and pending
requests are cancelled when the tree is replaced or disposed. Visibility
activates `onView:<id>`; context values from `setContext` are owned by the
window context service and drive descriptor availability. The terminal
renders native tree rows, selection, checkbox and expansion state, with
focus commands, item commands, refresh and asynchronous ancestor reveal.
Panel/secondary sidebar trees, view/item context menus, inline actions,
multiple selection, custom moves, rich icons/tooltips, drag/drop and
resolve-node behavior remain incomplete.

Host stderr is written to `<data dir>/extension-host.log` (normally
`<user-data-dir>/logs/extension-host.log`) so it cannot
corrupt the TUI frame. Startup failures that disable the host are logged to
the main log (`<user-data-dir>/logs/main.log`). `test-extension-host` is skipped unless
`host/dist/extensionHost.mjs` and the TypeScript extension fixture are present.
Caret and selection changes the TUI makes itself (click, drag, TUI-handled
keys, find) are pushed to the host with upstream's `source` string so Node
language extensions stay in step. Still missing: the command/menu/keybinding
contribution scanners, configuration writes, full `tabGroups`, the rest of the
built-in command set, and the extension keybinding registry. See [extensions.md](extensions.md) for the port status and the remaining work.

## Extensions management and detail editor

The workbench Extensions contribution drives the registered list panes and
shared input through the workbench services. The gallery uses the compatible
Open VSX API by default. Search, recommendations, Popular and update models are
independent; exact-ID resolution and dependency navigation do not replace the
sidebar query. Queries and management operations are dispatched through
cancellable work owned by the corresponding services, not render-time scans.
The profile selection service records the active version; the management
service validates, verifies and stages VSIX dependencies before publication.
Uninstall removes the profile selections and the user package directories no
profile references. Global and workspace enablement and application-scope
update preferences are persisted through their respective services.

The editor uses the registered extension input and the shared terminal
Markdown renderer. For uninstalled Open VSX search results, the gallery service
resolves missing detail asset URLs against the displayed version and target,
then fetches the manifest, README and changelog without installing the package.
Manifest feature renderers are registered by their upstream
contribution owners and are shared with feature-filter search. List rows and the
detail header measure and clip text through `ui.text`, which uses the pinned
`wcwidth` terminal-cell policy (fullwidth and emoji clusters occupy two
cells), so long CJK names and descriptions truncate inside the row. The icon
and pre-release bookmark occupy separate terminal cells, as illustrated in
[terminal UI](terminal-ui.md#extensions-views-and-editor); browser icon assets
and webview rendering are not ported.

The installed default `package.nls.json` is applied to the in-memory Node-host
manifest using the shared extension NLS traversal. Contributed command
labels, view names, configuration metadata and other values use their actual
localized display strings without altering the signed package. Explicit
command-palette when clauses are evaluated against the current context,
including the task service's real supported-execution registration.
The declarative command extension point registers those localized commands
before activation; invoking one activates its declaring extension, then calls
the real runtime command. Manifest and runtime command registrations keep
separate lifetimes. Language-pack selection and the remaining contributed
menu/keybinding placements are not yet ported.

The local host receives enabled-description deltas where supported and
reports activation timings and logs extension activation/runtime errors by
identifier. Initial and delta host descriptions go through the same
`ExtensionsProposedApi` policy: known proposals only, product grants override
the manifest and explicit launch grants, and third-party packages do not
self-authorize. Full upstream development-product exceptions and the
individual proposed API implementations remain incomplete.
Already-activated extensions that cannot be
removed via a delta require Restart Extensions. Startup-owned language,
grammar, theme, snippet and configuration contributions still require an
editor restart. Full profile/server switching, additional recommendation
providers, runtime error/access telemetry, chat/MCP-specific renderers, trust
and policy integration, and dynamic declarative registration remain portable
gaps. See [Extensions UI and host architecture](extensions.md#current-extensions-ui-port)
and [usage](usage.md#extensions-side-panel) for specifics.

### Open VSX gallery and slim releases

The Extensions workbench and Open VSX gallery are the product's extension
source; there is no separate Minecode gallery, repackaged VSIX set,
release bundle or version-specific index. The pinned VS Code 1.147.0 tree
remains the specification for the editor, host and deterministic development
integration tests. A downloaded extension is a normal user installation, and
its version need not equal the host's version. The separate
[25-extension compatibility plan](open-vsx-compatibility.md) tracks third-party
package qualification.

The registry transport is an intentional product adaptation, not a change to
the extension-management architecture. Open VSX's VS Code-compatible
`extensionquery` does not expose the qualified `vscode.*` extensions, whereas
its [native API](https://open-vsx.org/swagger-ui/index.html) does. Minecode
uses native `/api/-/search` for ordinary searches and `/api/v2/-/query` for
exact identifiers and version metadata. Native responses are normalized to
the same gallery models, version selection, asset and installer contracts.
Search summaries are resolved to full version metadata before installation.
Opening an uninstalled search result also resolves the displayed version and
target's missing manifest, README and changelog URLs in the gallery service;
the detail editor fetches those assets as text without downloading a VSIX.
The compatible query transport is retained for custom compatible galleries
and criteria not provided by native search (exact tags, multiple categories,
and sorting by name, publisher or publication date).

Minecode defaults to `~/.minecode/extensions`. Directory resolution order is
`--extensions-dir`, `MINECODE_EXTENSIONS`, `MINECODE_PORTABLE/extensions`, then
the product default. Portable mode also uses `MINECODE_PORTABLE/user-data`.
The old VS Code extension and portable variables are ignored. Existing VS Code
extensions and their `extensions.json` profile are not migrated, updated or
removed. Explicit overrides can still select another directory. VS Code user
and workspace settings remain compatible.

`src/vs/platform/product/common/galleryExtensions.txt` is the shared inventory
of omitted packages. Default builds, local installs and releases omit the four
gallery-qualified language-feature packages from the manifest catalog and the
executable extensions directory; declarative language basics, grammars,
language configurations, snippets, themes and icons remain bundled. JSON,
JSONC and snippets language intelligence is native to the editor binary, and
TypeScript, HTML and CSS grammars remain available offline.

| Extension | Qualified Open VSX version | Release disposition |
| --- | --- | --- |
| [`vscode.typescript-language-features`](https://open-vsx.org/extension/vscode/typescript-language-features) | 1.95.3 | Download on demand; VSIX includes `deps/typescript` |
| [`vscode.html-language-features`](https://open-vsx.org/extension/vscode/html-language-features) | 1.95.3 | Download on demand; VSIX includes the HTML server's TypeScript SDK |
| [`vscode.css-language-features`](https://open-vsx.org/extension/vscode/css-language-features) | 1.95.3 | Download on demand |
| [`vscode.emmet`](https://open-vsx.org/extension/vscode/emmet) | 1.95.3 | Download on demand |
| `vscode.php-language-features` | 1.95.3 | Keep the pinned bundle: the gallery package declares `engines.vscode: 0.10.0` and fails the normal compatibility check |
| Terminal Suggest, auth, Git Base, task providers, configuration/extension editing, Merge Conflict, Search Result, Simple Browser, custom Copilot adapter | — | Keep current bundled integration; not part of this qualification |

The gallery selects compatible versions using its existing engine, target
platform and channel checks. The versions above describe the tested packages,
not a hard-coded restriction; new versions need runtime compatibility testing,
and older packages need not expose every feature of the pinned tree. The four
omitted language-feature manifests must also be absent from the system catalog,
because a newer pinned system manifest with the same ID would shadow an older
downloaded user extension. They are npm/Node-based user extensions, not native
ports. `zig build host` stages the Node extension host; the TypeScript and HTML
extensions supply their own SDKs when installed. The native test harness reads
the pinned bundles in `host/dist/extensions`; release staging excludes the
optional packages even when built from a full fixture prefix.

Normal native CI exercises the complete pinned development fixture suite on
Linux, macOS and Windows. Optional gallery qualification uses the existing E2E
fixture assertions with `MINECODE_E2E_GALLERY_EXTENSIONS` pointing at unpacked
VSIX payloads. On macOS, Open VSX searches and installed-gallery qualification
passed for all four packages with signature verification enabled, and the
ReleaseSmall package omitted the optional features and shared TypeScript SDK.
The Open VSX payloads have not yet been qualified on Linux or Windows.

## Testing results panel

The registered Test Results panel mounts when the window has results. The
Testing Explorer's Show Output action reveals the latest task. Its result
history uses the shared ObjectTree (tasks, tests, messages and older runs);
selecting entries shows the corresponding live output range or error message,
expected/actual text and stack labels. Test output notifications preserve raw
binary bytes together with test/location metadata and offsets. Tab changes
focus between the history and output; vertical keys scroll the output.
The terminal renderer displays text and filters terminal marker sequences.
ANSI styling/selection, rich markdown/diff/stack navigation, coverage,
editor peek/decorations and persisted results remain portable gaps.

## Contributed panel trees

Custom tree containers declared in the activity bar or panel use the same
registered ViewPaneContainer, descriptor model and visibility events.
PanelPart owns its mounted containers and passes focus/visibility to them;
the terminal renderer and input dispatcher resolve the active registered
container. Webview and secondary-sidebar contributions, moving custom
pane factories across locations and browser-only drag/drop remain unported.

## Extension-originated Run Without Debugging

The window owns DebugService and its live DebugSessions. MainThreadDebugService
registers extension configuration providers and adapter factories, resolves the
configuration, and uses the pinned extension host to create the real adapter.
DAP initialization, launch/attach, configuration completion, custom events,
reverse terminal requests and disconnect are delivered by the adapter stream.
The extension host receives started/active/terminated session notifications;
the Java Test runner exercises this path for a real JUnit run. Session state
and outstanding startup work are disposed with the owning host. Only explicit
non-debug launches are accepted. The debugger UI, breakpoint/variable model,
interactive stepping, custom debug adapter requests and launch configuration
selection are not yet ported.

## Build, packaging, and CI

GitHub Actions (`.github/workflows/ci.yml`) runs two jobs per platform on
Linux (inotify), macOS (kqueue) and Windows (`ReadDirectoryChangesW`).
The test job runs both unit test groups with one `zig build test` and a
shared worker limit. Linux also runs strict Helix and Vim cassette replay,
the UI stress report and the UI and TextMate benchmark checks. In parallel,
the build and E2E job runs `zig build` and `zig build test-extension-host`,
then stages the same executable for both installed `zig build test-e2e`
suites. On a cache miss, the shared extension host job initializes
`vscode/` and bundles the Node host, built-in
extensions and TypeScript SDK. Native jobs initialize their native dependencies
and restore the editor data and host bundles they need from workflow artifacts.
This covers real TypeScript/JavaScript tsserver behavior, native JSON and other
language services, and native extension-host IPC on every platform.
The terminal layer uses the
Windows console API for raw mode, sizing and input polling, and Unicode
console output; the host converts ANSI/UTF-8 frames to UTF-16 for real console
handles and leaves redirected output in UTF-8.

The standalone Zig runner in `scripts/e2e/` launches the staged or
installed binary through the native PTY or Windows ConPTY. It reads the VT
cell grid and synchronized frames, sends terminal input, and checks effects
in isolated workspaces. Raw filesystem notifications retain both sides of
short-lived atomic saves. The script's leading `# platforms:` annotation
selects applicable workflows. CI runs the offline and pinned suites in
separate prefixes. The extension workflows install local VSIX fixtures through
the CLI. Open VSX workflows remain opt-in. Direct extension-host and workbench
state checks live in separate integration binaries.

The fixture sets `MINECODE_E2E_TESTIDS=1`, which enables the UI library's
built-in `Node.setTestId` (`data-testid`) support in the installed binary,
including release builds. Before painting a frame, the terminal host queries
the laid-out test-id rectangles on demand and emits a test-only OSC 777 record
listing visible test-id cell rectangles before the frame bytes; the e2e driver
strips and parses it to resolve `.editor`,
`.picker`, `.status`, `.sidebar`, `.panel` and `.sidepanel.scm*` locators.
Without this environment flag no test-id attributes are allocated and no extra
terminal output is produced. The e2e harness still observes only the rendered
cells for assertions.

`.github/workflows/release.yml` builds the release archives for Linux x86_64,
Linux aarch64 musl, macOS arm64 and Windows x86_64 on native runners, using
`-Donig-static=true` so the binary has no runtime `libonig` dependency. Every
push to `main` produces downloadable, commit-versioned archives and SHA-256
checksums (for example, `0.4.0-g0123456789ab`). Successful main builds
update one rolling `nightly` GitHub prerelease and move its tag to the
published commit. The publisher serializes updates and checks Git ancestry
so an older build cannot replace a newer one. It uploads all new assets
before advertising the new commit in the release title, then removes the
superseded assets. The installer selects only the advertised commit's
archive and matching checksum.
A pushed `v*` tag publishes a stable GitHub release; tagged archives retain
their tag-based names for installer compatibility, while the embedded version
includes build metadata (`0.4.0+g0123456789ab`). The publisher verifies all four
platform archives and checksums before creating either release. Main prereleases
do not replace the installer's default stable release.
Both builds report the full commit on the second line of `minecode --version`.
`workflow_dispatch` builds snapshot artifacts without publishing.

Release packaging installs the runtime-only Node manifest in
`host/runtime/package.json` beside `lib/minecode`. Build-only packages such as
`esbuild`, the telemetry/auth source trees, the Emmet helper and the TypeScript
SDK remain in `host/package.json` for development bundling but are not installed
into the archive. The release workflow uses `-Dgallery-extensions=true` for
both install steps; `src/vs/platform/product/common/galleryExtensions.txt` specifies the language-feature
packages supplied by Open VSX rather than the system catalog.

### Install layout

The executable itself is a single native binary: the editor, workbench, UI,
terminal engine, Oniguruma and the main syntax grammars are linked or embedded
at build time. It is **not a single-file installation**. It resolves two
sibling directories relative to its own location:

- `share/minecode/extensions` — the pinned built-in extension catalog
  (manifests, language configurations, grammars, snippets, themes, icons).
  Without it the editor still opens files with the embedded fallbacks, but the
  full built-in language/theme catalog and its contributions are missing.
- `lib/minecode` — the optional Node extension host and retained executable
  extensions. Default local installs and releases omit TypeScript, HTML, CSS and Emmet
  language-feature packages and their shared SDK; install them from Open VSX
  as user extensions. Full interoperability fixtures use `-Dgallery-extensions=false`.
  Without the host, Node-backed features stay disabled (native JSON/JSONC/snippets
  support remains built into the binary); Node must also be on `PATH` when this
  directory is present.

`share/minecode/extensions` and `lib/minecode/extensions` are not duplicates of
the same layer. The workbench scans `share` for declarative contributions
(manifests, language configurations, grammars, snippets, themes and icons). For
a built-in whose basename also exists under `lib/minecode/extensions`, the
implementation passes that `lib` directory to the Node extension host instead,
because it contains the bundled executable `main` and native assets. `share`
therefore supplies the catalog and editor-facing metadata; `lib` supplies only
the executable extension code. Keeping both lets a minimal install ship the
catalog while leaving the Node-backed features optional.

Keep the `bin/`, `share/` and `lib/` directories together when installing or
moving the editor. A release archive already has this layout.

## Browser demo

**[Open the full minecode workbench](https://chendesheng.github.io/minecode/)** —
the native TUI running on [unkernel](https://github.com/pithings/unkernel), a
real Linux kernel compiled to WebAssembly. The page boots a customized Alpine
aarch64 userland with `git`, Node.js, ZLS and the complete Zig aarch64-linux
toolchain preinstalled, copies the native
aarch64 `minecode` binary into it, performs a shallow `git clone --depth 1` of
`chendesheng/minecode` (or any public GitHub repo passed via `?repo=owner/name`)
over a Wisp WebSocket proxy (allowlisted to GitHub and Open VSX), and spawns
`minecode` on a real pty; Ghostty (`ghostty-web`) is the terminal frontend. The
sidebar, tabs, status bar, Ctrl+P quick open, Git Source Control, Open VSX
gallery downloads (themes, grammars, snippets), file watcher, threads and
integrated terminal are the same native app. If offline or if cloning fails,
the page falls back to a locally initialized sample Git workspace. The native
Node extension host is packaged beside the workbench. Installing the Zig
extension from Open VSX uses the bundled Zig and ZLS executables without
a second toolchain or language-server download. Live installs accept extension
registry deltas after the host is RPC-ready, even while other extensions are
still activating. Newly added extensions with `workspaceContains` activate
if the current workspace matches, or remain lazy until a language event.

The `web/` page uses unkernel's JavaScript SDK. unkernel provides a
real Linux kernel and an aarch64 user-space emulator, so the workbench runs as
a native aarch64 binary rather than a wasm rebuild. The page:

1. boots unkernel's Alpine+Git EROFS image with `createKernel({ net: wispBackend(...), worker: false })`;
2. mounts the aarch64 `minecode` binary, installed extension catalog, Node host runtime and fallback sample workspace over 9p;
3. installs the workbench assets under `/home/user/{bin,share,lib}`, runs `git clone --depth 1 --single-branch`
   into `/home/user/workspace` (defaulting to `chendesheng/minecode`, overridable
   with `?repo=`, `?file=`, `?wisp=`/`?net=0`, with offline local-repo fallback),
   and spawns `minecode` on a pty with `vm.spawn()`;
4. pipes the pty to Ghostty's terminal and sends keyboard, resize and mouse
   input back.

The binary is built in CI:

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSmall -Donig-static=true
```

The Pages workflow then downloads the pinned unkernel SDK and base Alpine image,
runs `web/build-alpine-git.mjs` to repack the EROFS image with `git`, Alpine
Node.js 24, and checksum-verified Zig and ZLS releases installed under
`/opt/zig` and `/opt/zls` (both on PATH). The EROFS image is split into
independently retryable, checksum-addressed HTTP assets so mobile browsers do
not have to fetch one large response. It stages the binary, catalog and
ARM64 extension host runtime in `zig-out/pages/` and deploys the full
workbench at the Pages root.
File and text search use the native Zig and PCRE2 implementation without
requiring ripgrep in the guest.
unkernel is MIT/GPL-2.0 and has no proprietary runtime; Ghostty is MIT.
The page uses [IosevkaTerm Nerd Font](https://github.com/ryanoasis/nerd-fonts/releases/tag/v3.5.1)
(from the Nerd Fonts release) so the workbench's icons render; the 14 MB
Regular face is downloaded/cached in CI rather than checked in.

## Terminal host and window I/O

- Native terminal processes now cross the ported pty-host boundary. The
  workbench starts the hidden `--minecode-pty-host <endpoint>` child, which
  owns forkpty/ConPTY children and serves create/write/resize/kill/dispose and
  data/exit events over a length-prefixed JSON IPC endpoint. The browser-side
  `ptyHostService.zig` owns the host process and `TerminalInstance` consumes a
  host `Process`; the in-process `pty.zig` backend remains only for
  extension-owned PTYs and test seams. Window-reload reconnection of a live
  host is the next milestone; the host currently has the lifetime of its
  workbench.
- The PTY client registers the POSIX socket once on connection and removes
  it when the loop detaches. Its process map routes both data and exit frames
  by ID, including frames read during another spawn. The receiving terminal
  drains buffered output before exit. Reuse cancels the old notification.
- A connected Windows named pipe can signal before it has a frame. Waiting
  directly on the pipe can block the window in a read. The client instead
  schedules a window task that checks `Connection.pendingBytes` with
  `PeekNamedPipe`. It waits 16 ms when idle and schedules another turn
  immediately after a frame. A closed peer reports failure to the host.
- The Windows console input handle has the same readiness trap as the named
  pipe: `WaitForSingleObject` reports it signaled for every queued
  `INPUT_RECORD`, including window-buffer-size and menu records that the VT
  input read cannot turn into bytes. A terminal that did not answer the startup
  DA1 probe (or a ConPTY test host) then blocked in the frame read. `pollInput`
  and `pollInputWithHandles` now peek the console queue, keep key-down and
  mouse records, drain non-data records, and wait again until the deadline.
  Redirected stdin keeps its historical signal semantics, and terminal focus
  remains driven by the VT focus sequences rather than console records.
- `ui.WorkerIo` is the thread-affine implementation of Zig 0.17's
  `std.Io` for owner-thread async tasks (both the window thread and dedicated
  worker threads via `ui.WorkerIo.Thread`). Its fibers yield on waits and resume
  on their owner thread; detached reads, decodes and process work use its
  concurrent backing pool. The shared `ui.MessageChannel` / `ui.MessagePort` /
  `ui.Worker` layer on top of it provides Node.js-style non-blocking
  `postMessage` (ring buffer plus strict-FIFO overflow), tracked-backpressure
  `postMessageBlocking`, and zero-copy `Shared`/`Transfer` handles; the JSON,
  TextMate, diff and search workers all use it instead of hand-rolled
  mutex/condition queues. Clock reads use the injected window I/O without
  starting a worker or suspending a fiber; independent workers and standalone
  packages receive their own I/O explicitly. Tests use the test runner's I/O.
  The native wake callback integrates with the
  existing window dispatcher. The extension reader also wakes that dispatcher;
  completion and document symbols use deferred results, while navigation,
  references and formatting await RPCs in window fibers. File save commands,
  extension document saves and close confirmation run the extension save
  participant before snapshotting the model and delegating the disk write.
  Working-copy saves and search replacement use the same executor; account,
  task and terminal-completion RPCs no longer recursively pump the transport.
  The resource-aware `editor.formatOnType` setting triggers the registered
  formatter on typing, with canceled stale results and detached minimal edits.
  The built-in in-process JSON language service also delivers results through
  the same window dispatcher, including deferred completion and window-fiber
  cancellable formatting, using typed native UTF-8 queues rather than pipes or
  LSP framing. The extension-host transport queues owned outbound frames for an
  ordered native writer, so pipe/socket backpressure does not block the window.
  Disposal interrupts blocked transport operations and joins its readers and
  writers. Snippet
  `RELATIVE_FILEPATH` obtains its label from the current workspace through
  the local-file subset of `ILabelService`, without reading the current
  directory. Custom/remote label formatters are not yet ported.
  Standalone test compatibility and remaining unported upstream contracts are
  noted in the [extension system documentation](extensions.md#158-zigzls-language-features)
  and [view audit](view-audit.md).

The `ui/` package has its own README: [`ui/README.md`](../ui/README.md)
covers the DOM tree, style cascade, box layout, paint pipeline, widgets,
focus/input, images, pointer shapes, examples, benchmarks and tests. Its
integration with the terminal host and the browser-to-cell substitutions is
in [terminal-ui.md](terminal-ui.md).

## Workbench

### Desktop startup and terminal input

DesktopMain creates the window-scoped service collection and initializes
application, shared, profile and workspace storage before constructing
the portable Workbench in place. Each unavailable SQLite scope logs its
error and keeps its in-memory store. The desktop loads user settings and
attaches native listeners before Ready.
Workbench.startup resolves services, starts contributions and editor
factories, creates the context-key handler, parts and notifications,
builds the layout and restores
editors. DesktopMain then creates NativeWindow through the returned
instantiation service. NativeWindow observes completed shutdown and tracks
wait files for external editing and paging. The terminal document is ready
synchronously. Its host loop joins input handlers before desktop teardown.

A delayed dependency or `ServicesAccessor.getDelayed` schedules a task on
the service owner's window idle queue. The typed handle can subscribe to
events before activation. A concrete lookup activates the service and
cancels pending idle work. The owner detaches early subscriptions and
cancels idle work on disposal. Direct `accessor.get` still requests an
instance. The CodeLens controller can now bind to a disabled diff pane
without opening the cache during construction.

The desktop sends each decoded key to the document. The focused
element receives keydown before the window binding listener. Reloading
keybindings invalidates the resolved rules and preserves the subscription.
The editor view forwards the event through ViewController. A modal
extension can cancel it there. A native control default substitutes for
the browser's separate input event. Text and diff panes run their editing
defaults once after bubbling. Tab uses the editor container's focus mode
and hands off at the last stop in the part. Multi Diff header controls
activate on keydown because the terminal does not report keyup.

FindController selects the Find or Replace input after seeding the query,
as in `FindController._start` and `FindWidget.focusFindInput`. The terminal
mounts overlays on demand. If the field is not connected yet, the controller
flushes the mounted view at reveal so a second key in the same read reaches
the input. Navigation commands that open Find without requesting focus
continue to leave it with the editor.

The first frame and later frames use the same window presentation path.
Editor view events drive repaint. EditorPart resolves the mounted group
under the pointer. EditorGroupView converts terminal cells into the
pane’s coordinates, preserving focus for wheel input in another group.
Sidebar and panel presses reach mounted controls. The terminal sash
uses immediate hover feedback. Linked sash hover and the upstream
delay remain open.

PaneCompositePart retains the body across hides, including its listeners.
The sidebar and panel register view containers and mount them when shown.
Opening a composite focuses its body unless a child already holds focus.
A left press moves focus between views before the target action runs.
Sidebar and panel list keys use the focused document path. Escape reaches
the editor-focus binding after local filters and outside Zen mode and
terminal focus. Terminal tabs can explicitly unmount their native surface. Dialogs capture
window events and the window keybinding service receives bubbling keydowns.
The terminal InputBox handles editing chords and lets unused shortcuts
bubble from a mounted field. Direct calls without a DOM event still consume
unrecognized chords. The SCM Graph leaves unhandled characters to the
window without changing selection. A status prompt receives focus when
activated and keeps the same input node when the label is painted.
Paste belongs to the receiving editor. It uses the decoded event payload
and forms a single undoable edit even if focus changed after paste start.
Each editor group retains its own Shift-click selection anchor.
Selecting tabs in another split leaves the first group's anchor intact.
Closing the anchor releases it. Group-relative tab switching and the
modal extensions' explicit force-close operations use GroupActions.
`IWindowService.closeActiveGroup` runs the normal group close and requests
`workbench.action.quit` when the last editor was closed; the explicit force
close from `:q!` does the same after its synchronous close.
Editor and panel tab drags use window pointer capture in place of browser
drag events. The editor drop target listens to each source group's
`onWillMoveEditor` before the destination opens. Copies and same-group
reorders skip that event. Closing or replacing a tab releases its drag
before disposal. Copied terminal editors get independent instances.
The terminal service uses the default profile and split working
directory setting. The one-shot
copy launch configuration from `TerminalEditorInput.copy` is still
unported. Remaining native pointer and view callbacks are tracked in the
[workbench audit](workbench-audit.md#terminal-boundaries-and-remaining-portable-gaps).
The window queue
delivers Escape cancellation to the captured drag owner and releases
pointer capture on blur. An open context menu installs its own window
capture and blur listeners and releases them before running its action.

The window’s top layer identifies modal input for the native menu and
dialog widgets. Other overlays use a viewport sibling or a direct child
of the workbench marked with `data-overlay`. A Settings pane mounted
directly in the same container still uses pane coordinates. The breadcrumb
picker and Accessible View use ContextView. It renders the delegate on
show and subscribes to container layout until dismissal. File, outline
and tree find interactions request one picker update at the next paint.
Accessible View updates its toolbar on provider, focus, layout and theme
changes. Its embedded editor participates in editor rendering.
A picker can own focus before
the title row exists. Mounting that row leaves the picker focused.
The notification center and toasts share a focusable list. Only opening
the center, focusing a toast or clicking the list takes keyboard focus.
Blur clears list focus so a later dismissal leaves the new target alone.
Otherwise dismissal returns focus through the active group. The list
subscribes to main container layout, then schedules one update on layout,
model, focus or theme changes. A link action passes its URI to
`IOpenerService` with command handling enabled. Literal text stays inert.
Enter and Space both activate a focused link.

Quick Input registers presentation while visible and gets split direction
from configuration. Quick Pick descriptions and SCM history items use the
platform hover delay and the window deadline queue. Once the Graph hover
is visible, moving directly to another history item skips the delay.
Keyboard invocation shows it immediately. Leaving the row, clearing the
graph or clicking cancels pending display. The Graph hover still uses a
plain-text view without Markdown, avatars, nested hovers or commands.

The retained terminal editor element and the panel tabbed view send input
to the same live TerminalInstance. The VT encoder replaces browser xterm
input handling and resets its held button on focus change. The Markdown
preview body receives key, wheel and pointer events. It maps window cells
to its virtual rows and sends completed links and source clicks to the
current preview delegate, replacing the extension webview message transport. The preview receives clipboard
access from its manager. Search Editor focuses the query on opening and
receives events through the mounted form before the next paint. Expanding
the pattern inputs emits a height change and updates the results inset
immediately. Resize and theme changes lay out the form. Result scrolling
remains with the editor. In the sidebar, composite layout positions the
query form. Height and Replace changes place newly visible fields before
focus moves. Edits, focus, option and Replace All state update existing
controls. Result rows still use their separate presentation path.

The Problems body creates the view the first time the panel mounts it.
The view uses the label service for workspace-relative paths, the file
service for sibling exclusions and the editor service for preview and
pinned opens. List selection and focus drive the range highlight.
Quick fixes wait for a matching text model. Retiring a marker cancels
its request and detaches any open Quick Pick. The terminal still uses a
picker in place of the browser action menu and supports local file opens.

The Problems panel mounts a one-row `FilterWidget` on demand. Its retained
`ui.InputBox` owns editing, mouse selection, focus and caret placement.
Layout, reveal and theme changes place it. The window deadline queue
delivers the last input after 300 ms. A marker refresh or a switch between
tree and table uses the previous applied options until that event.
`MarkersView` supplies the filtered count. Tree updates set
`problemsVisibility` when at least one marker matches. The table leaves
that key alone, as in `MarkersTable.toggleVisibility`. The terminal
filter commands use `view.workbench.panel.markers.view.visible` so an
empty result does not disable them. The badge is hidden below
50 columns, when it would crowd the input or when all diagnostics match.
The terminal keeps Enter to return to the list and Escape to clear and
return. Tab moves from the query to More Filters. The toolbar subscribes
to the view-scoped menu and opens the grouped actions through the context
menu service. The checked state follows severity, active-file and exclusion
options. Screen reader announcements remain open.

The window hit-tests native mouse input. Embedded diff editors share
the window event path. Multi Diff handles scrolling and item activation.
The diff widget handles its own controls, and each editor uses the
original target with viewport-relative cells. Settings uses the original event
on its body. Native buttons and checkboxes activate on matching release,
even if a paint reconstructed the control between samples. The search
toolbar preserves focus when clearing the query.

Menu refresh evaluates visibility and enablement. The context menu and
floating menu request accelerator labels when presenting an action. This
follows `ContextMenuHandler` and `FloatingMenu` in the pin. The terminal
adapts the global and active-editor resolvers into a single label lookup.
The popup copies the label so a binding change cannot invalidate visible
text.

The panel sends keydown to the active mounted body. A hidden Problems
filter retains its text while Debug Console owns input. Clearing a status
entry returns focus to the status bar container, where another Escape can
focus the editor. Image Preview and Extension Details listen for keyboard
and pointer input on their bodies. The image viewer reads focus during
the press before the group activates in the bubble phase. Its message
button targets the preview's own input
through `reopenInTextEditor`, including when another group is active.

### Contribution ownership

The [workbench audit](workbench-audit.md#contribution-ownership) lists the
workbench registrations by phase. Shared composition binds services and factories once
per window. The registry runs Starting and Ready synchronously. The window
dispatcher substitutes a 50 ms idle slice for the browser idle deadline and
forces a turn after 500 ms for Restored and 3 s for Eventually. Restored
contributions finish before Eventually begins. The registry releases created
instances at shutdown while their services are still alive.

Word wrap, Settings and Quick Diff controllers follow the code editor
lifetime. Active pane and control events update context keys and image status.
The terminal contribution registry creates a separate suggest contribution per
terminal. Each lazily opens its own extension completion session. The terminal
picker still presents one list at a time. The extension bridge currently
supports a single aggregate provider and explicit requests.

Desktop composition attaches the embedded JSON extension after native
window creation. Model registration replays synchronized documents
that are already open. The extension uses the workspace trust service and
reconfigures validation on a grant. Markdown and JSON register providers
before the desktop publishes language services. On shutdown the desktop
detaches listeners and providers before closing editor controllers, then
releases the workers.

The window registers the snippets extension point before activation. The
delayed `ISnippetsService` reads the current catalog on construction and
invalidates language entries on replacement. At Restored, or immediately
on a later lookup, the point replays its current manifests. Local resources
go through `IExtensionResourceLoaderService` and the URI file service.
A native file read can yield to a manifest update. The service detaches
pending reads on replacement or disposal. An obsolete read returns no
items. The provider captures the line and trigger before the read.
The window's completion registry replaces the browser's global snippet
provider slot. Gallery resource loading, user and workspace snippet files,
resource filters, usage and enablement, code actions and Tab completion
remain gaps.

Quick Access keeps the terminal picker across showings. Its controller
instantiates the file, command and symbol providers from descriptors and
cancels the previous run on a prefix change. The file search worker and
workspace symbol registry stay available independently of picker visibility.
The Help and View providers remain unported.

Testing views consume provider, capability, refresh and result context keys
owned by the test and test result services. Creating a result publishes
the running key before the start event. Completing the last live result
clears it before the completion event. The workbench registers a delayed
Git service per window. The existing built-in Git extension transport
remains separate from the service's optional delegate.

### Tabs, groups, and drag and drop

- Multi-file editing uses the ported workbench editor-group model
  (`src/vs/workbench/common/editor/editorGroupModel.zig`), the editor part,
  group view and pane layers (`src/vs/workbench/browser/parts/editor/`), a
  terminal tab strip (`src/vs/workbench/browser/parts/editor/multiEditorTabsControl.zig`) and a terminal breadcrumb bar
  (`src/vs/base/browser/ui/breadcrumbs/breadcrumbsWidget.zig`,
  `src/vs/workbench/browser/parts/editor/breadcrumbs{,Model,Control,Picker}.zig` with
  the outline service under `src/vs/workbench/services/outline/`). Workspace
  folder changes update the path on the existing model. Relative CLI paths
  remain available for relative workspace roots. File pickers own their
  path inputs until dismissal. Each tab keeps
  its own `Editor`, `View` and lazy editor contributions; only the active view is
  composited under the two chrome rows, so switching tabs preserves scroll
  position and decorations. Tabs show the active theme’s file icon, preview italics, a close glyph
  and a dirty dot; tab hover, borders, the last-pinned separator and the
  active-tab top border use their theme ids (the top border only when the
  terminal supports cell borders), right-click opens the terminal tab context
  menu (Close, Close Others, Close to the Right, Close Saved, Close All,
  Pin/Unpin, Split Right, Split Down)
  instead of closing or
  activating a tab; pinned tabs share the single row rather than using a
  separate pinned row. With the default label format, same-named tabs show
  the shortest path that distinguishes them. Short, medium and long formats
  follow `workbench.editor.labelFormat`. Clicking the leading ellipsis lists
  the clipped tabs in an anchored menu,
  `workbench.editor.tabCloseButton` off/left/right controls the close cell,
  `workbench.editor.tabSizing` fit/shrink/fixed sizes the strip,
  `workbench.editor.showTabs` none/single hides the row and reclaims it for
  content, the close cell and middle click close it, and `Ctrl-W` closes the active tab. A dirty tab first opens VS Code's save confirmation
  (Save / Don't Save / Cancel): Save writes and then closes only if the buffer
  is clean, Don't Save discards the changes, and Cancel or Escape leaves the
  tab open. Editor groups own confirmation and save/revert decisions through
  the file-dialog service. Extension modal messages share the dialog queue;
  arbitrary button counts are supported using a focus-visible compact row.
  The dialog is
  modal, names the file, dims the rest of the workbench and hides the caret;
  short terminals collapse its vertical buttons to one row.
  Double-clicking a preview tab pins it; double-clicking a pinned
  tab toggles the group's expanded (whole-editor-area) state, matching
  upstream's default `doubleClickTabToToggleEditorGroupSizes: 'expand'`.
  Explorer single clicks open a preview editor, while Enter, quick open, CLI
  paths and session restore open pinned; editing a preview pins it.
  On a foreground text-file open, the group focuses its editor after the
  input is ready. The group service tracks the active split and each group
  model tracks its active editor. Focusing the visible editor element sets
  the `editorTextFocus` context key. Find takes focus in its own input and
  returns it to that editor when closed. Explorer single-click previews
  preserve tree focus.
  `Ctrl-W` closes the active tab, `Ctrl-PgUp`/`Ctrl-PgDn` switch tabs, `Alt-1..9`
  activates a tab by position, `Ctrl-S` saves and `Alt-Q` starts the lifecycle
  shutdown. The ported native `WorkingCopyBackupTracker` registers upstream's
  final before-shutdown veto and shows the save confirmation for all modified
  copies (Save All / Don't Save / Cancel); Cancel or a failed save vetoes the
  shutdown, otherwise `onWillShutdown` persists the window state and the host
  closes after `onDidShutdown`. Closing the window does not close the editors.
  Empty groups
  collapse out of the split tree when their last tab closes. Pane dividers are
  draggable sashes. Editor drags preview the destination side of a split or the
  insertion position in a tab strip.

### Outline view

- The terminal Outline side panel (`src/vs/workbench/contrib/outline/browser/outlinePane.zig`)
  lists the active document's symbols through the ported `IOutlineService` and
  `DocumentSymbolsOutline` tree snapshot. It mirrors upstream's Outline view:
  hierarchy indentation and twisties, selection and Enter-to-reveal,
  Collapse All / Expand All, Follow Cursor, Filter on Type, Sort By
  Position/Name/Category title actions, and problem count/rollup badges from
  the marker service. The shared registrations provide a delayed
  `IOutlineService` for creator registration and a separate
  `OutlineModelService` for the document symbol cache and deadlines.
  A breadcrumb row can mount before startup and resolves its registry
  when creating the model. The desktop model factory takes the owner’s
  window queue. Standalone fixtures supply their own clock.
  The pane follows the active editor service and
  control changes. A text diff supplies its modified editor. Multi Diff
  and custom navigation adapters remain separate gaps. The pane detaches
  on hide and on pane or control disposal. DocumentSymbolsOutline uses
  the shared model service’s debounce delay for content changes and a
  150 ms timer for cursor changes. Marker and configuration events update
  existing outlines without requesting symbols again. Providers without
  a change event still refresh on editor line events.
  It is the Outline view of the Explorer view
  container, stacked under the file tree with its own collapsible section
  header, matching upstream `outline.contribution.ts`; `outline.focus` expands
  and focuses it. Following `outlineViewState.ts`, the pane restores
  `outline/state` from workspace storage before subscribing to changes.
  Follow Cursor, Filter on Type and sort order use the machine target.
  Tree expansion and selection are transient. Typing in the pane filters
  symbols directly.

### Breadcrumbs

- For a local file, the breadcrumb control uses the primary input's resolved
  file URI even when the launch argument was just a filename. The model walks
  up to the containing workspace folder or, outside a workspace, through all
  parent folders including the user directory and Windows drive. VS Code's
  `getUriHome` applies only to matching resource label formatters. The local
  label service does not yet support these contributed formatters.
- Breadcrumb resource resolution follows upstream
  `EditorResourceAccessor.getOriginalUri`/`getCanonicalUri` with the primary
  side of diff editors. Untitled resources follow
  `breadcrumbs.showInUntitledFiles` (default `false`) and have no file path
  segments; other schemes are shown only when the file service has a provider
  for them. The control hides itself and collapses the breadcrumb row when the
  active resource is unsupported, so multi-diff source URIs
  (`multi-diff-editor:`, SCM source schemes) do not show a placeholder
  breadcrumb or an empty picker.
- The row uses `>` separators and the Explorer's Nerd Font file icon. Each
  editor group keeps one persistent breadcrumb control. The control forwards
  focus changes only on transitions, so initial editor focus preserves the
  pending scroll to the last breadcrumb. Disabled breadcrumbs ignore clicks.
  Hover applies only when the item is neither focused nor selected.
  The outline-root ellipsis carries its outline and opens its symbol tree.
  The picker projects the shared tree into a ScrollView with viewport-relative
  sizing, themed icons, single-click opening, and twistie-only symbol expansion.
  Disclosure controls resolve the shared right/down icon pair through the
  platform icon presenter (including Sticky Scroll and contributed trees).
  `focused.selected` uses `breadcrumb.activeSelectionForeground`, and separators
  inherit `breadcrumb.foreground`. The widget also exposes the upstream
  `onDidSelectItem`/`onDidFocusItem`/`onDidChangeFocus` events. Workspace roots
  follow the upstream multi-root/single-folder rule.
  Clicking a folder or file opens an anchored terminal tree under the segment.
  It is the ported `BreadcrumbsFilePicker` over the shared `AsyncDataTree`:
  directories expand and collapse inline with the Explorer's twistie behavior,
  lazy-loading their children, and a file activates on Enter. Clicking a symbol
  opens the ported `BreadcrumbsOutlinePicker` over the same outline tree,
  revealing the clicked element. This replaces the earlier quick-pick fallback.
  The visible picker tree registers with `IListService` while the popup is open
  and the workbench sets `breadcrumbsPickerFocus`, so the shared VSCodeVim
  `list.*` bindings (`h`/`j`/`k`/`l`/`o`, `g g`/`G`, `Ctrl+D`/`Ctrl+U`) and
  `keybindings.json` overrides reach it like any other ported list; keys the
  tree does not handle bubble to the global resolver.
  The terminal uses a continuous rounded frame in place of the browser context
  view's border and CSS pointer.
  Symbol segments are supplied by the ported `IOutlineService`/`IOutline`
  plumbing. The real TypeScript extension registers a document-symbol provider
  for TS/JS files; other languages still show only the file path until an
  extension provider is registered. `Ctrl+Shift+.` focuses/selects the last
  segment and `Ctrl+Shift+;` focuses it; Left/Right navigate, Enter/Down opens
  the tree, Space reveals and Escape returns to the editor. Terminal
  substitutions: the browser chevron/codicon is `>`, the file icon theme
  supplies Nerd Font glyphs, the context view is an anchored cell overlay
  with a box-drawing frame. Overflow follows upstream’s horizontal scroll/reveal
  behavior using ScrollView; the single-cell row omits the visual scrollbar
  but supports wheel and keyboard scrolling. Items use the upstream 80%
  viewport width limit, with UI text ellipsis for overlong labels. The picker
  rows use the same text ellipsis, so a file or symbol name that cannot fit
  ends in a trailing `…` instead of a hard cut. The right-aligned editor-type
  dropdown (`breadcrumbsControl.ts`, `editorTypePicker.ts`,
  `EditorResolverService`) is ported for switching between Text Editor,
  Markdown Preview and Image Preview (and configuring
  `workbench.editorAssociations`). Image preview tabs now show the file-path
  breadcrumbs row and dropdown too. Breadcrumb
  drag-and-drop, tab context menus/actions toolbar and the symbol-kind filters
  are not ported.

### Explorer

- A terminal Explorer sidebar (`src/vs/workbench/contrib/files/browser/views/explorerView.zig`) sits left of the editor
  area over the ported `ExplorerModel`
  (`src/vs/workbench/contrib/files/common/explorerModel.zig`). It lists the
  workspace folders lazily, directories first, expands/collapses with
  `Right`/`Left` or a click, moves with `Up`/`Down`, and opens a file on
  `Enter` or a click through the same cross-group `openPath` path as the tab
  model. In a single-folder workspace the folder is the tree input, so its
  children are the top-level rows; a multi-root workspace shows root rows and
  expands the first five roots, matching the Explorer view's default. Deeper
  directories resolve only when expanded. Directory listings resolve symbolic
  links to the target file type, mirroring upstream's
  `DiskFileSystemProvider.readdir`: a linked directory renders and expands as a
  directory, files under it open through the link path, and a dangling link
  stays an unknown entry with its `SymbolicLink` flag. Filtering now runs
  through the upstream-shaped `FilesFilter`
  (`src/vs/workbench/contrib/files/browser/views/explorerViewer.zig`): it
  evaluates `files.exclude` per workspace root, applies `!` exceptions and
  keeps the folders that lead to an exception visible. An excluded file
  and its ancestors can remain visible under the closest workspace root
  while that file is active in any editor group. Inactive tabs do not
  affect the filter. The view subscribes to changes in visible editors
  and exclusion settings. Entries matched by
  `.gitignore`/`.ignore` are hidden through the ported `IgnoreFile`
  (`src/vs/workbench/services/search/common/ignoreFile.zig`), including nested
  ignore files and `!` negations; the ignore files themselves stay visible.
  VS Code's default `**/.git`, `**/.svn`, `**/.hg`, `**/.jj`, `**/.DS_Store`
  and `**/Thumbs.db` patterns still apply, and `explorer.excludeGitIgnore`
  controls the ignore-file filtering. The TUI default for that setting is on,
  unlike upstream's off default, because the Explorer hid ignored entries
  before the configuration service existed; workspace settings can turn it off.
  The sash-reset preferred width delegates the scrollbar column to
  `ui.ScrollView.optimalWidth`, so the widest visible label is not clipped when
  the tree overflows.
  The Explorer body now builds visible rows as `ui` DOM elements under a
  `ui.ScrollView` through the `DomRenderer` template contract. Row structure
  and clipping come from the ported
  `explorerviewlet_css.zig` sheet. Overflowing names display an ellipsis
  without changing the fixed indentation or icon columns. Extensions uses
  the same template contract with retained row/template pooling; SCM changes
  and SCM history use the template contract inside their scroll views. Selection,
  hover, keyboard and
  wheel hit testing remain in the list/tree range map.
  An open editor keeps an otherwise excluded file and its parent folders
  visible. `explorer.autoReveal` is honored, and
  opening or activating a file selects it in the Explorer without moving focus;
  directory twisties toggle on click while the rest of the row only selects.
  A one-cell scrollbar appears when the list overflows, and the selection is
  dimmed while the Explorer is unfocused. Its slider uses the theme's
  `scrollbarSlider.background` color (via the shared `ui.ScrollView` drag and
  track-press handling), like the breadcrumb picker. `explorer.sortOrder` is honored for
  `default`, `mixed`, `filesFirst` and `type` (`modified` falls back until
  mtimes are collected), and ignore/exclude filtering now runs through the tree
  filter instead of pruning the model. `explorer.compactFolders` is honored
  (default on): a lone child chain such as `src/vs/editor` renders as one
  compressed row, expands/collapses as one node, and resolves the compressed
  child through `autoExpandCompressedChildren`. Rows paint Nerd Font folder and
  file glyphs from `src/vs/workbench/services/themes/browser/fileIconThemeData.zig`: VS Code's SVG icon
  themes have no terminal image layer, so the Nerd Font glyph is the terminal
  adaptation of `workbench.iconTheme` (a Nerd Font must be configured in the
  terminal). Tree indent guides follow `workbench.tree.renderIndentGuides`
  (`none`, `onHover` or `always`; default `onHover`) and
  `workbench.tree.indent` is measured in cells (default 2, unlike upstream's
  pixel unit). Sticky scroll is ported from the generic tree (not an Explorer
  special case): as the file tree scrolls, the folder ancestors of the first
  visible row pin above it, and overflow chains collapse into one compressed
  row through `CompressibleStickyScrollDelegate`. Pinned rows use a distinct
  header tint (`sideBarStickyScroll.background`, then
  `sideBarSectionHeader.background`, then a derived shade) and, on terminals
  that speak the cell-border protocol, a bottom border drawn as a cell
  attribute on the last pinned row, so the separator costs no extra row.
  Terminals without cell borders underline the bottom pinned row instead (also
  with no extra row), so the separator stays visible; the probe result is
  logged in `main.log` as `cell borders: supported=...`.
  `workbench.tree.enableStickyScroll` (default on) and
  `workbench.tree.stickyScrollMaxItemCount` (default 7) are read when the
  Explorer is created. `Tab` focuses the sticky widget (the TUI key for
  upstream's DOM tab order), Up/Down move between pinned folders,
  Enter/Space reveal the folder in the tree, Left collapses it, and
  `Escape`/`Tab` return to the list. Clicking a pinned row reveals and selects
  that folder in the tree (and focuses the list), matching upstream's
  `handleStickyScrollMouseEvent`; clicking its twistie also toggles it.
  Selecting a row that is already visible keeps the scroll position, and the
  auto-reveal that follows opening a file only scrolls when the row is outside
  the visible, non-sticky area. The one-cell
  divider lets the side bar grow until the editor groups or the visible bottom
  panel reach their minimum width. The side bar holds at 10 columns, then snaps
  closed when the drag crosses half its minimum. Reverse the drag or pull the
  edge beside the activity bar to reopen it. `Ctrl-B` restores the width from
  the start of the drag. Double-click the divider to fit the active view.
  `Escape` returns focus to the editor. The generic VS Code list/tree view is
  being replaced in layers under `src/vs/base/browser/ui/list` and
  `src/vs/base/browser/ui/tree`: `rangeMap`, the virtualized `ListView`,
  `ListWidget`, the index/object tree models and a terminal `AbstractTree`.
  The Explorer now renders through that
  `CompressibleObjectTree`/`CompressedObjectTreeModel`/`AbstractTree` path,
  whose child updates follow upstream's branch-local
  decompress/splice/recompress algorithm instead of rebuilding the loaded
  tree, and whose unit-height list splices keep the item array and range group
  in place instead of rebuilding the whole projection.
  `ObjectTree`, `CompressibleObjectTree` (co-located in `objectTree.zig` like
  upstream), `IndexTree`, the synchronous `DataTree`, the asynchronous
  `AsyncDataTree`/`CompressibleAsyncDataTree` state machine and
  `CollapseAllAction` (`treeDefaults.zig`) are ported. Tree models emit
  upstream `on_did_splice_rendered_nodes`, `on_did_splice_model`,
  `on_did_change_collapse_state` (buffered via `EventBufferer`) and
  `on_did_change_render_node_count` events so `AbstractTree` applies O(Δ)
  incremental list splices and retains selection/focus/anchor traits across
  collapse/expand without full rebuilds; `CompressedObjectTreeModel` uses a
  direct `T -> *Model.Node` map without a duplicate `RawNode` mirror tree;
  `AsyncDataTree` wraps `ObjectTree` directly while `CompressibleAsyncDataTree`
  wraps `CompressibleObjectTree`, batching recursive refreshes into a single
  top-level projection. The Explorer tree now
  loads root and descendant listings lazily through the async data tree:
  `ExplorerDataSource` requests directory children on the workbench async Io,
  applies them on the poll tick, returns already-resolved children through the
  synchronous fast path, and resumes `explorer.autoReveal` after each applied
  listing. Identity-aware smart splicing is ported through the object and
  compressed tree models. Remaining portable gaps are file drag/drop
  (`ITreeDragAndDrop`), `TFilterData` generics, full ARIA accessibility, the
  compressed-label navigation controller (per-segment focus/hover), and
  separating `TreeRenderer`/`ComposedTreeDelegate`/`Workbench*Tree` from
  per-consumer DOM renderers. The
  side-bar divider is draggable; that is part-size resizing, not Explorer file
  drag/drop.
- The Explorer implements the upstream file-operation commands and
  preconditions: `explorer.newFile` / `explorer.newFolder` (Command Palette,
  registered Explorer menu contributions and title actions), `renameFile`
  (`F2`; the upstream macOS `Enter` binding is registered while the terminal
  tree keeps `Enter` for open/toggle),
  `deleteFile` (`Shift+Delete`, and `Delete` when the resource cannot be
  moved to trash) and `moveFileToTrash`. The Explorer view binds the upstream
  resource context keys (`explorerResourceIsFolder`, `explorerResourceIsRoot`,
  `explorerResourceReadonly`, `explorerResourceParentReadonly`,
  `explorerResourceMoveableToTrash`) plus `foldersViewVisible` from selection,
  focus and read-only configuration changes. `validateFileName` and
  `extpath.isValidBasename` are ported with the upstream empty/whitespace,
  duplicate, slash, invalid-character, reserved-name, trailing-dot and length
  rules. New file, new folder and rename use the ported inline input box
  (`src/vs/workbench/browser/parts/views/inlineEditInputBox.zig`) rendered in
  the Explorer row instead of a Quick Input session: `IEditableData`,
  `NewExplorerItem`, the Explorer edit state, the prefilled prefix/suffix
  selection, `F2` prefix/extension/all selection cycling, live validation,
  Enter/Escape handling and focus-move accept/cancel follow upstream.
  Terminal adaptations: `ui.InputBox` replaces the browser input element,
  validation messages wrap over the rows below/above the edited row instead
  of a context view, and blur commits synchronously rather than through a
  `timeout(0)` turn; the browser input context menu cases are not applicable.
  New file/folder entries use bulk edit with the upstream undo labels and
  retry prompt, rename edits the open editor tabs through the working-copy
  move flow, and delete uses the upstream dirty-working-copy, read-only,
  irreversible and restore-confirmation messages plus
  `explorer.confirmDelete`, `explorer.enableUndo` and
  `explorer.confirmUndo` defaults. The deletion "Do not ask me again"
  checkbox is not part of the terminal dialog contract, and the disk provider
  does not advertise Trash capability, so
  `moveFileToTrash` is unavailable from the default Explorer keybindings.
  Selection fallback, model/tree refresh after create/rename/delete and the
  Vim `a`/`r`/`d` Explorer keys are covered by mounted workbench tests. The
  terminal tree does not yet mount a right-click context menu for the
  registered Explorer menu items.

### Settings, themes, and keybindings

- `SettingsEditorContribution` asks `PreferencesService.createPreferencesEditorModel`
  to match the editor URI to a configured user layer, the workspace file or
  an active folder's settings. The editor owns the resolved model. Changes
  to the editor model, workspace state or profile paths replace the renderer.
  `SettingsEditorModel` uses the JSONC parser's UTF-8 spans for model ranges,
  including language overrides and the workspace file's nested `settings`.
  `UnsupportedSettingsRenderer` publishes unknown keys as unnecessary hints.
  `WorkspaceConfigurationRenderer` owns unsupported workspace properties.
  Both use the marker service, so hovers and severity counts follow the
  ordinary editor path. A shared 200 ms window deadline refreshes the
  renderers after edits and default changes. Disposal cancels pending work
  and removes each owner's markers. The edit cog is a cursor-line glyph
  for editable boolean and enum settings. The separate mouse edit widget,
  remote and non-default profile rules, managed policy source, restricted
  mode trust actions and MCP migration actions remain unported.

- The configuration service (`src/vs/workbench/services/configuration/browser/configurationService.zig`)
  resolves defaults, the VS Code profile's user settings, the terminal's own
  user settings, the workspace file's `settings` block and each folder's
  `.minecode/settings.json`, in that precedence order. Desktop startup
  initializes the service before Ready even when the user settings path list
  is empty. The first editor and the empty-window command palette see the
  same defaults. Multi Diff reads the registered `noCards` default when no
  variant is configured. The service uses the ported
  `ConfigurationModel`/`ConfigurationRegistry` and accepts JSONC comments and
  trailing commas. The profile layer is the VS Code stable `User` directory
  (`~/Library/Application Support/Code/User` on macOS, `~/.config/Code/User` on
  Linux, `%APPDATA%\Code\User` on Windows). There is no environment override,
  matching upstream. The terminal layer is the TUI profile's
  `<user-data-dir>/User/settings.json`, using upstream `userDataPath.ts`
  precedence: `MINECODE_PORTABLE` → `<portable>/user-data`, `VSCODE_APPDATA` →
  `<appdata>/minecode`, `--user-data-dir <dir>`, then the platform
  application-data directory (`~/Library/Application Support/minecode`,
  `$XDG_CONFIG_HOME/minecode`, `%APPDATA%\minecode`).
  `src/vs/platform/environment/node/userDataPath.zig` owns the discovery. The
  configuration service watches each settings layer. User keybindings
  have their own watcher. Replacing the profile paths or workspace keeps
  the settings service alive, joins outstanding work against the previous
  sources and reloads the models. Folder observers receive their event
  after configuration initialization. The service reports changed keys
  and overrides, including removed values. "Preferences: Open User Settings
  (JSON)" in the command palette opens the terminal layer and creates it when
  missing.
  The Settings UI and JSON use the preferences service's preferred group.
  With `workbench.editor.useModal` set to its default `some`, the editor
  service opens a shared `ModalEditorPart` over the main editor grid.
  `off` uses the main group. Switching between the UI and JSON from
  within the editor preserves its group. The modal has its own registered
  group view and keeps the underlying tabs mounted. It is excluded from
  saved grids, recent group IDs and editor mementos. Closing uses the normal
  editor confirmation flow. The title offers move to main, maximize and
  close. The terminal uses a one-row header and cell edges, with 8 × 16
  cell metrics for the browser's pixel constraints. The default size is
  80% of the available window. Position and size survive reopening in the
  window. Profile persistence, auxiliary windows and the browser's
  modal sidebar and header context menu are not ported. The `all` mode
  covers normal path and registered pane opens, with tabs for multiple
  editors. Specialized open paths such as diffs retain their existing routing.

  The Settings editor is registered through the
  `EditorPaneRegistry`/`EditorPaneDescriptor` (`editorPaneRegistry.zig`), the
  terminal equivalent of upstream's editor-pane registry (`Ctrl+,` and
  `workbench.action.openSettings`). The terminal input adapter decodes
  modified printable ASCII reported by CSI u and xterm modifyOtherKeys
  into ordinary key events, allowing `Ctrl+,` to reach this registration
  without enabling extended keyboard mode. Settings builds its catalog from the
  configuration registry, renders the upstream TOC/group/setting list with the
  user/workspace/folder target selector, filters with the local search
  provider and debounces the query on the window deadline queue.
  The search header renders the count, clear and filter product icons in
  that order. Each icon has a three-cell target when space permits.
  Clear uses the live input to determine enablement and replaces any pending
  query. The Settings search Escape binding and the palette command share
  that operation. The global Escape binding defers to the input while
  suggestions are visible so the first press dismisses the popup.
  When tag filters leave no matches, **Clear Filters** removes words
  beginning with a Settings suggestion prefix and keeps the search terms.
  `settingsSearchMenu.zig` builds the right-aligned context menu from the
  current query. Language suggestions use the document's workbench language
  catalog and extension suggestions use registered configuration contributors.
  Feature filters match core Settings table-of-contents patterns.
  The pane edits bool/enum/number/string settings through the configuration service. A row
  context menu (`Shift+F9` or right-click) offers Reset Setting, Copy Setting
  ID, Copy Setting as JSON and Copy Setting as URL. Writes
  go through the new JSONC-preserving `ConfigurationEditing` path, so comments,
  key order and indentation in the target settings file survive. Language
  override blocks resolve through `override_identifier` and can be selected
  with `@lang:`.
  Independent `ui.ScrollView` viewports clip the category and settings trees.
  Editor option metadata follows the upstream `editorOptionsRegistry`:
  supported public options declare schemas in `editorOptions.zig`, and
  `editorConfigurationSchema.zig` collects them with the model properties.
  Computed/internal options and unimplemented effects are not advertised.
  The registry preserves JSON enum values (including mixed booleans and
  strings), defaults, descriptions and bounds through the Settings model and
  JSON schema. The settings enum renderer builds a DOM `Select` with labels
  and commits the original typed value by selected index. The registered
  pane handles the closed control. The popup mounts at the document root,
  so the terminal host dispatches pointer events on it in window coordinates
  before routing input to the panes underneath.
  The boolean renderer uses a terminal DOM checkbox input with the upstream
  Toggle keyboard behavior. Settings and Quick Pick resolve the same Nerd Font
  icons through the theme, with Unicode ballot boxes in plain mode.
  With a horizontal activity bar, the Manage gear sits in the status bar
  instead of reserving a title-bar row. Both gear locations open the same
  workbench menu, anchored to the gear rect: above the status-bar icon and
  beside the rail gear, so the popup does not cover it. The gear (and the rail
  activities) highlight on hover like the upstream action bar.
  The category tree retains the counts for every group matching the query and
  target. Selecting a category filters the results and keeps its siblings
  available. The initial selection is Commonly Used. Section headings use the theme’s header foreground and one blank row underneath
  to distinguish them at a fixed terminal font size. Hovering a setting highlights
  its row. A focused row keeps its own background.
  Configured settings use the current target’s modified indicator along the
  left edge. Text and numeric inputs resolve their Settings-specific theme
  colors. Scalar maps have Item and Value columns. Arrays and file patterns
  use lists, with a shared primary button for adding entries. Pattern edits
  write the selected scope’s overrides and preserve inherited defaults.
  Remaining configuration-editor gaps:
  - the built-in schema catalog covers the editor model/whitespace/eol options,
    Workbench activity bar/status bar/tips/notifications/editor tabs/panels/
    side-bar/tree, the terminal settings the TUI evaluates, files/explorer,
    search and SCM/Git; it is still far from the full upstream catalog, though
    extension-contributed descriptions/enums are preserved by the extension
    point;
  - complex values use a JSON editor. Multiline strings still use the
    single-line terminal input. Browser list drag-and-drop and enum-valued
    object property dropdowns are still missing;
  - settings JSON editors get a gutter cog for registered top-level keys and a
    warning marker for unknown keys, refreshed on edit; clickable cogs,
    unsupported-setting code actions and the default-settings
    filesystem provider are not ported. The cursor command
    `workbench.action.openSettingsFromJson` substitutes for the cog;
  - `workbench.action.openDefaultSettings` renders the registry defaults as
    read-only JSONC in the Settings tab; upstream's side-by-side split editor is
    not ported;
  - settings sync, policy/managed settings, workspace trust, profiles and the
    remote/application targets are not available (their services do not exist
    in the terminal workbench);
  - the keybindings editor remains unported; keybindings are edited as JSON.
  Policy, application, remote and profile scopes remain absent, as do
  trusted-workspace filtering and restricted settings.
- Color themes are discovered from the enabled declarative extension catalog:
  the pinned built-ins (including all ten `theme-defaults` themes) followed by
  user extensions in scan order (later scan order wins for duplicate theme
  ids). `src/vs/platform/environment/node/userDataPath.zig` resolves the extensions path with
  upstream's `--extensions-dir`/`MINECODE_EXTENSIONS`/`MINECODE_PORTABLE`
  behavior, and `extensionsScannerService` loads each enabled extension's
  languages, grammars, snippets and `configurationDefaults` as well as its
  themes. The
  setting value is the contributed theme `id` (falling back to its label) and
  `workbench.colorTheme` defaults to `Dark 2026`; the preferred dark/light/HC
  theme settings and `migrateThemeSettingsId` legacy ids are honored.
  `ThemeService` loads JSONC themes and `include` chains from the extension
  root, applies `workbench.colorCustomizations` (flat and `[theme]`-scoped),
  `editor.tokenColorCustomizations` (`textMateRules`, flat and theme-scoped) and
  the flat semantic rule map, and fires a change event. The TUI rebuilds the
  token theme from the active `ColorThemeData`, so syntax colors switch live
  when the settings file is saved. `src/vs/workbench/browser/themeColors.zig`
  resolves color ids to terminal cells (alpha composited over
  `editor.background`, with the previous literal as fallback); the editor
  current-line highlight is wired through it. The remaining UI chrome
  (status bar, tabs, activity bar, side bar view contents, search/SCM,
  terminal panel, quick picker, markdown preview) still uses the original
  terminal palette and is the remaining full-UI theming work; the side bar
  title/header/footer rows now resolve `sideBarTitle.*` and
  `activityBarTop.*`. `workbench.iconTheme` selects a contributed file icon
  theme; `FileIconThemeData` maps the theme's glyph names to Nerd Font cells.
  The Color Theme, File Icon Theme and Product Icon Theme pickers are ported
  from `contrib/themes/browser/themes.contribution.zig`: they list installed
  themes grouped like upstream (light/dark/high-contrast groups, pinned default
  themes first, `None`/`Default` entries), preview the highlighted theme after
  the upstream 200 ms debounce, restore the previous theme on cancel and write
  the selection with the upstream target rules (`auto` resolves the existing
  workspace/user setting). Theme loads for preview/selection are synchronous on
  the TUI thread. The `Preferences: Color Theme` command keeps the
  `Ctrl+K Ctrl+T` chord; `selectIconTheme`, `selectProductIconTheme`,
  `toggleLightDarkThemes`, `tryNewDefaultThemes` and the marketplace-browse
  fallback (opens the Extensions view search) are registered beside it.
  Selecting file-icon "None" persists an explicit JSON `null` through the
  theme settings writer, because this port's JSONC editor otherwise treats a
  null value as removing the property. Contributed product icon themes are not
  loaded (the terminal cannot load custom icon fonts), so that picker offers the
  Default theme only. The marketplace picker preview
  (`MarketplaceThemesPicker`/`getMarketplace*Themes`),
  `workbench.action.previewColorTheme` (gallery-webview glue command) and
  `workbench.action.generateColorTheme` (needs an untitled editor with generated
  contents) are not ported; the "Install Additional ..." entries open the
  Extensions view instead.
  The terminal host reports a dark scheme for
  `window.autoDetectColorScheme` (no portable OS color-scheme API). Without the
  `vscode/` submodule the built-in theme files are unavailable; the workbench
  keeps the `vs-dark` fallback entry active and installs the bundled Dark+
  syntax theme through the legacy loader.
- User keybindings are read from the VS Code profile's `keybindings.json` and
  then the TUI profile's `<user-data-dir>/User/keybindings.json` (later entries
  win). Use the upstream `--user-data-dir <dir>` switch to relocate the TUI
  profile; "Preferences: Open Keyboard Shortcuts (JSON)" opens its file. The ported
  `KeybindingParser`/`keybindingIO` read the upstream array format (JSONC,
  platform `key` variants, chords, `when`, `args`, `systemWide` and
  `-command` removals), and the resolved items are passed to the workbench
  keybinding hosts: user bindings resolve before defaults, removals subtract
  the matching default rules from the global, tab, status-bar, search and
  editor hosts. Editor defaults are no longer a hand-written shortcut table:
  core command and contribution declarations register their `kbOpts` next to
  the owning command, and the window registers them once into the ported
  `KeybindingsRegistry`. The editor host resolves that registry with the shared
  context, after focused widgets and DOM selections; the workbench host keeps
  the workbench and editor-action defaults. The single-registry filter is a
  host adaptation: upstream resolves editor defaults first inside one window
  service, so unifying the two dispatch entry points remains tracked work.
  The read-only **Open Default Keyboard Shortcuts (JSON)** action serializes
  the resolved items of both hosts through the ported
  `KeybindingIO.writeKeybindingItem`/`OutputBuilder`; command `args` are opaque
  in the port and the upstream unbound-commands footer is not generated yet.
  The generated text is cached with the virtual input, so it refreshes on the
  next window load rather than through `onDidUpdateKeybindings`.
  The shared `ContextKeyService` sets the focus keys
  (`editorTextFocus`, `editorFocus`, `listFocus`, `inputFocus`, `sideBarFocus`,
  `statusBarFocus`, `terminalFocus`, `inQuickOpen`, `inFilesPicker`, the
  Explorer/Search/SCM viewlet keys and a small `resourceScheme`/read-only set);
  unknown keys stay undefined and therefore false. User items whose command is
  not registered in the terminal's command table are ignored with a log entry
  instead of swallowing the key, a documented terminal deviation from VS Code's
  command-not-found error. The file is watched and the hosts rebuild on change.
  Not ported: extension-contributed `contributes.keybindings`, the Keyboard
  Shortcuts editor, `keyboard.dispatch`/layout settings, command arguments
  consumed by commands (they are parsed and carried on the item only). The
  VS Code `list.*` navigation ids are registered as a small bridge that
  synthesizes the corresponding list navigation for the focused Explorer,
  Search or Source Control view (`focusUp/Down/First/Last/PageUp/PageDown`,
  `collapse`, `expand`, `toggleExpand`, `select`); Explorer file-operation
  commands for new file/folder, rename and delete are registered; copy, cut and
  paste and the refresh/collapse toolbar commands remain unported. A focused
  side bar view now passes keys it did not
  handle to the global resolver before consuming them, so `listFocus` bindings
  work on the real input path. The native Vim contribution ships VSCodeVim's
  list bindings as always-on defaults
  (`src/vs/workbench/contrib/vim/browser/vimListKeybindings.zig`) gated on
  `listFocus && !inputFocus` and the Explorer/Search/SCM/multi-diff view focus
  keys. The same file also ships the Vim Explorer file keys `a`
  (`explorer.newFile`), `r` (`renameFile`) and `d` (`deleteFile`) gated on
  Explorer focus and the upstream root/read-only/trash preconditions. In
  Search, the query field keeps text input. The results tree
  passes unhandled keys to the resolver and uses visible row depths to
  find the parent for `list.collapse`. `list.toggleExpand` toggles groups
  without opening a match.
  `list.triggerTypeNavigation` is a terminal adaptation: the host paints
  a one-row input over the side bar title and the focused list exposes its
  visible labels and selection through `ListTypeNavigation` (Explorer and
  Outline today). Prefix matching mirrors upstream's invisible type-ahead, and
  `listSupportsKeyboardNavigation` is unnecessary because the command only
  starts for lists that provide the callbacks.

- TUI job control is the one window action with no upstream counterpart.
  `workbench.action.suspend` (**Suspend**) is registered in
  `src/vs/workbench/electron-browser/desktop.contribution.zig` and bound to
  `Ctrl-Z` with `!terminalFocus`, so a focused integrated terminal keeps the
  chord for the process running in it. Only POSIX builds register the action.
  It routes through `IHostService.request_suspend`; the native window installs
  that continuation from `src/vs/workbench/electron-browser/desktop.main.zig`, writes the interactive-screen
  reset, restores the shell's termios and stops the process group with
  `SIGTSTP`. After `SIGCONT` the window re-enters raw mode and the alternate
  screen, applies a pending resize and calls `ui.Frame.invalidate()` so the
  next frame encodes every cell instead of diffing against content the
  terminal no longer holds. The ported Helix engine forwards its upstream
  `C-z` binding to the same command instead of consuming the chord. The chord
  overshadows the editor's upstream `Ctrl-Z` undo; Undo remains in the command
  palette and both commands stay user-rebindable.

- Native Vim and Helix set the active editor's cursor style through the
  compiled-in extension API (`IEditorService.setActiveCursorStyle`), a native
  adaptation of VS Code's `TextEditor.options.cursorStyle` update. The editor
  owns the temporary, host-scoped override; the terminal configuration adapter
  retains the resource's configured style and publishes the usual
  `ViewConfigurationChangedEvent` to `ViewCursors`. Active-editor and disposal
  events move or release the override without changing user settings.
  `IEditorService.setActiveCursorColors` is the matching native extension for
  terminal cursor cell colors (primary and other cursors separately). When a
  block primary cursor has a host color override, the terminal paints it as a
  cell instead of the hardware cursor so the foreground and background colors
  are not overpainted; secondary cursors use the other color. Helix Select mode
  supplies hardcoded colors from its `runtime/themes/gruvbox.toml` scopes
  `ui.cursor.primary.select` (`#fe8019` on `#3c3836`) and
  `ui.cursor.select` (`#d65d0e` on `#3c3836`) and clears them in other modes.
  The Helix status entry uses the default labels from Helix's
  `ModeConfig` (`NOR`, `SEL`, `INS`). It shows `NOR` on a newly activated
  editor before the first key creates its engine.
  The built-in extensions publish pending keys as a second status entry.
  For `:` and Helix's search, select, split, keep and remove prompts, the
  mode entry mounts the engine's `ui.InputBox` after a fixed prompt label.
  The native extension API lends the widget to `StatusbarPart` for layout
  and focus. When an extension adds a view to the Activity Bar, the
  workbench requests a frame without taking
  focus from the prompt. The engine handles submit and cancel and reads the
  same input value used by headless replay. The status bar releases the
  widget and returns focus to the invoking element if it still owns focus.
  This is a native extension capability. The Node status bar protocol is
  unchanged. Helix registers a disposable label formatter on `EditorStatus`.
  It uses the primary selection's document order as in Helix
  `statusline::render_selections`. The existing `status.editor.selection`
  entry keeps its subscriptions, Go to Line command and visibility setting.

- Storage follows the ported `base/parts/storage` layer
  (`src/vs/base/parts/storage/common/storage.zig` and
  `src/vs/base/parts/storage/node/storage.zig`): a `Storage` cache over an
  `IStorageDatabase`. WORKSPACE-scope values use SQLite through the
  `zig-sqlite` package, in
  `<user-data-dir>/User/workspaceStorage/<id>/state.vscdb` (`ItemTable`,
  `PRAGMA user_version = 1`, write-behind flush and a `state.vscdb.backup`
  fallback). The workspace id hashes the ordered folder resources, or the
  `--session` path for an empty window, matching the layout and view storage.
  PROFILE (`User/globalStorage/state.vscdb`) and APPLICATION
  (`User/globalStorage/application.state.vscdb`) scopes use SQLite as well;
  their former JSON state files are imported once and renamed `.migrated`.
  `MigratingStorage` is ported (lazy per-key migration with a marker) but the
  terminal keeps the one-shot import instead. APPLICATION_SHARED uses
  `<user-data-dir>/sharedStorage/state.vscdb`. Profile/workspace switching,
  cross-window propagation and the periodic flush-when-idle scheduler remain
  unported.
  Storage flushes on window focus loss and during shutdown
  (`WillSaveStateReason.SHUTDOWN`), when services such as `HistoryService`
  persist their state.

### Workspace watcher

- The file watcher (`src/vs/platform/files/...`) ports the VS Code service and
  the Linux/macOS/Windows backends: `common/files.zig` and
  `common/watcher.zig` for change/request contracts, coalescing, pattern
  normalization and filters; `baseWatcher.zig` for correlation,
  suspend/resume and retry; `parcelWatcher.zig` plus the in-tree
  `parcel/watcherLib` for recursive watching; `nodejsWatcherLib.zig` for
  non-recursive watching; and `watcher.zig`/`watcherStats.zig` for the
  universal watcher and diagnostics. The Linux backend uses inotify, macOS
  uses the ported FSEvents backend for recursive requests and kqueue for
  non-recursive requests (kqueue remains the cross-compile fallback), and
  Windows uses overlapped `ReadDirectoryChangesW`. Brute-force
  snapshot polling backs the polling mode. The `@parcel/watcher` N-API binding,
  JS wrapper, prebuilds and Electron IPC watcher clients are not ported. The
  terminal uses `UniversalWatcherClient`, a worker-thread adaptation of
  upstream's watcher process; `WorkspaceWatcher` (port of
  `src/vs/workbench/contrib/files/browser/workspaceWatcher.ts`) owns the
  `files.watcherExclude`/`files.watcherInclude` requests and is instantiated in
  the `AfterRestored` phase. `EditorService` watches visible out-of-workspace
  resources, including both sides of a diff, and releases their watches when
  they leave view. In an empty workspace the Git model discovers repositories
  from visible file editors when `git.autoRepositoryDetection` allows it.
  External changes reload clean open editors
  and marks SCM dirty; Explorer and Search still do not refresh on external
  changes. Settings and keybinding file watches use the same registered disk provider.
  Their owners debounce reloads on the window dispatcher. A native text-file
  save checks the resolved file's modification time and size immediately
  before replacing it. The terminal detects same-length rewrites when the
  timestamp changes. A raw-content hash distinguishes a harmless touch or
  identical proposed content from an actual conflicting edit.
  A conflict raises a notification and leaves both versions available.
  The upstream Compare and Overwrite notification actions remain unported.
  `zig build test-watcher -Dwatcher-only=true` runs the watcher-only suite;
  `zig build check-watcher -Dwatcher-only=true -Dtarget=x86_64-windows` and
  `zig build check-watcher -Dwatcher-only=true -Dtarget=aarch64-macos` type-check the other
  platform backends without the POSIX TUI.

### Activity bar and side bar

- Empty panes retain one message node per part. Opening a pane without
  a mounted view can show a no-folder or unavailable-view message.
  Registering the body or attaching the terminal service dismisses it.
  The browser instead offers a drop target when no composite is active.
- The sidebar title displays the active list's type-navigation query or
  tree find input. `AbstractTree` publishes the new pattern before it
  refilters. Its find view updates after projection and focus changes,
  including a terminal match ordinal. `listSearch.Controller` releases
  its view listener on blur, close and disposal. The breadcrumb picker
  forwards the visible tree's events. The terminal uses one retained
  title across these modes and measures its query box for the caret.
  The list retains keyboard focus. Upstream uses a separate tree find
  widget and keeps list type navigation invisible.
- Each composite bar item owns a `ViewContainerActivityAction` from
  `src/vs/workbench/browser/parts/paneCompositeBar.zig`. It reads the
  first badge description on creation and subscribes to changes for
  its own container. Reordering preserves that subscription. Removal
  releases it. The terminal activity rail and horizontal sidebar show
  a superscript digit or a marker for larger counts. Panel tabs display the text
  supplied by the activity. These views no longer fetch descriptions
  from the service during paint. The horizontal bar can show badges
  on every visible item that fits the viewport.
- `activityService.zig` supports container, view and global activities.
  Search shows a dot when matches are present. The Search panel has
  the exact count.
- `activitybarPart.zig` switches between the Explorer, Search, Source
  Control and Extensions containers. Explorer is wired to the file tree,
  Search to the workspace
  text-search panel, Source Control to the git SCM view and Extensions to the
  local extension inventory described in [Using minecode](usage.md#extensions-side-panel). `Alt-1..4` switches containers
  while the side panel has focus. There is no Settings container: upstream's
  Settings entry is the `workbench.actions.manage` activity-bar gear, an
  action whose Settings item opens the same floating editor. The Settings editor itself is ported (see the configuration
  section) and opens through `Ctrl+,`, the command palette, and the
  `workbench.action.openSettings` menu registration. The painted activity-bar
  gear, one cell above the rail's bottom edge, hosts the global
  `workbench.actions.manage` menu with the ported Settings and Keyboard
  Shortcuts actions. With the activity bar at the top or bottom, the same menu
  is hosted by a status-bar gear next to the notification bell.
  The model owns order, visibility, the active container and compact width.
  Containers are registered in the ported view-container registry
  (`src/vs/workbench/common/views.zig`). Extension-*contributed* containers and
  views are still unsupported; the Extensions container itself is a built-in
  contribution. Live Explorer/Search file-change integration, context menus
  and drag-and-drop for tree views are not ported.
  `workbench.activityBar.location` (`default`/`top`/`bottom`/`hidden`),
  `workbench.activityBar.autoHide` and `workbench.activityBar.compact` are read
  from settings (workspace `.minecode/settings.json` or the user setting files).
  For `top`/`bottom` the rail is hidden and the activity items move into the
  side bar as a one-row icon composite bar in the header/footer. The active
  icon uses the theme foreground instead of a text underline. Closing the
  side bar (`Ctrl-B`) keeps the rail visible and clickable, so an activity
  entry reopens the side bar.
- The primary side bar is a ported pane-composite part
  (`src/vs/workbench/browser/parts/sidebar/sidebarPart.zig`), the same way as
  the panel. Layout uses a quarter of the initial client width capped at
  300 logical px (37 columns) and applies a saved size when present. SidebarPart
  enforces its minimum of 170 px (10 columns). The part owns the
  active viewlet, its title row and its
  toolbar actions; the row is built with the `ui` DOM (`Document` painted
  through a `Window`) exactly like the panel title, and the view pane
  containers render below it without their own section headers. The Search
  title toolbar runs `Clear Search Results` (`x`) and `Toggle Search Details`
  (`…`); the Source Control overflow manages the Changes and Graph views. Right-click a
  pane header for view visibility and movement. The Commit dropdown and the
  Changes, Graph and Outline overflow buttons open anchored native menus.
  The Explorer title toolbar exposes **New File...** and **New Folder...**;
  Refresh Explorer and Collapse Folders in Explorer are not ported. `Ctrl-0`
  focuses the side bar,
  `workbench.action.closeSidebar` closes it,
  `workbench.action.toggleSidebarVisibility` toggles it and
  `workbench.action.previousSideBarView`/`nextSideBarView` cycle the visible
  containers. Gaps include extension-contributed view title menu items,
  `focusActivityBar` (the rail has no keyboard
  focus model), `workbench.activityBar.iconClickBehavior`,
  the toggle-activity-bar-visibility action (the configuration service has no
  `updateValue`), the right-hand side bar position, the
  `workbench.sidebar.activeviewletid` workbench-storage persistence and browser boundary
  sash classes.

### Zen mode

- Zen mode ports `workbench.zenMode.contribution.ts` and the `toggleZenMode`
  transition from `layout.ts` (`src/vs/workbench/browser/workbench.zenMode.contribution.zig`
  and `Layout.toggleZenMode`). `Ctrl-K Z` toggles it and
  `Escape Escape` exits while active; the palette has `View: Toggle Zen Mode`
  and, only while active, the three editor-tab actions (`Hide Editor Tabs in
  Zen Mode`, `Show Multiple Editor Tabs in Zen Mode`, `Show Single Editor Tab
  in Zen Mode`). Entering hides the panel and primary side bar, then honors
  `zenMode.hideActivityBar`, `zenMode.hideStatusBar` and
  `zenMode.hideLineNumbers`. `zenMode.showTabs` overrides
  `workbench.editor.showTabs` only while zen mode is active (the terminal keeps
  its existing none/single/multiple strip behavior). `zenMode.centerLayout`
  uses a cell-based port of `CenteredViewLayout` (the upstream 19.09% side
  margins, with `workbench.editor.centeredLayoutAutoResize` disabling centering
  for multiple groups or a side-by-side diff); `View: Toggle Centered Layout`
  also works on its own. Leaving zen mode restores the previous panel and side bar visibility, applies
  the configured status bar visibility, clears the temporary
  line-number override, restores the configured tab mode and re-centers or
  un-centers the editor as the transition requires. The `inZenMode` and
  `isCenteredLayout` context keys are available to user keybindings. Not
  ported: `zenMode.fullScreen` (the TUI cannot full-screen its host terminal
  window) and the auxiliary-bar branch (the terminal has no secondary side bar).
  `zenMode.silentNotifications` enables Do Not Disturb only if zen mode owns
  the filter transition, reacts to setting edits, and restores the pre-zen filter.
  As in upstream `LayoutStateModel.load`, the primary side bar defaults to
  hidden in an empty workspace and visible in a folder or workspace. Stored
  workspace-level visibility overrides that default unless layout is reset.
  A workspace remembers zen mode, its exit state, panel and side bar visibility,
  the active sidebar/panel containers and editor centering. Setting
  `zenMode.restore` to false restores the layout
  that preceded zen mode. Panel width and height, alignment and side bar width
  use profile storage; workspace storage retains the panel position.

### Panel

- The panel (bottom by default) is a ported pane-composite part
  (`src/vs/workbench/browser/parts/panel/panelPart.zig`) with a one-row
  composite bar inside a rounded outline matching the sidebar. The glyph
  fallback reserves border cells when there is room for the title and content.
  Tabs use uppercase text labels by default, as in VS Code.
  `workbench.panel.showLabels: false` switches to icon-only tabs, where the
  checked tab uses `activityBarTop.activeBackground`. The active tab keeps
  `panelTitle.activeForeground`; when the terminal advertises cell borders it
  also paints the upstream `panelTitle.activeBorder` as a one-cell top stroke.
  Problems, Output, Debug Console and Terminal are registered at the upstream
  `ViewContainerLocation.Panel` with orders 0/1/2/3
  (`markers.contribution.ts`, `output.contribution.ts`,
  `debug.contribution.ts`, `terminal.contribution.ts`), so they share the
  bottom panel title. Problems, Output and Terminal have unconditional
  descriptors. Upstream gates Debug Console on `CONTEXT_DEBUGGERS_AVAILABLE`.
  Minecode keeps its read-only REPL visible because debugger availability
  is still unported. `PaneCompositeBar` follows active descriptors for
  `hideIfEmpty`, including contributed containers. Hiding a view or emptying
  its contents leaves the descriptor active. Refactor Preview follows
  `refactorPreview.enabled` through the shared context service. Opening the
  Terminal view creates a panel terminal through `TerminalViewPane` body
  visibility initialization when no group exists, or hides the panel on
  first startup when `terminal.integrated.hideOnStartup` requests it.
  Debug Console, Output and Refactor Preview use typed constructors on
  first reveal. Switching keeps their mounted state. The preview
  contribution owns the completion subscription for its current session.
  The views service receives body visibility and focus from panel views
  and shared containers. It sets `view.<id>.visible` before the public
  event and clears `focusedView` only when the corresponding view blurs.
  The context service retains generated names for the window lifetime.
  Container visibility follows pane open, hide and close. The focused
  list supplies its own Explorer, Search or SCM bindings. A Search field
  can therefore keep the container visible without enabling list actions.
  The active editor group and tab menus resolve resource schemes from
  the primary input. A static Markdown preview reports its view type on
  the retained file pane. Image previews report the built-in editor's
  compatible view type. Dynamic custom editor registration and the full
  per-group browser context hierarchy remain open.
  Search registers a merged single-view body. Explorer and Extensions
  create their trees and lists on first reveal. The Extensions search
  header supplies the container-level lookup. Shared panes resolve the
  current view on demand, even after a workspace or provider change.
  `Ctrl-J`
  toggles the panel, `Ctrl-Shift-M` opens/focuses Problems, `Ctrl-Shift-U`
  toggles Output, `Ctrl-Shift-Y` toggles Debug Console and `Alt-Shift-T`
  toggles the terminal container. Composite tabs are draggable: a press arms
  the drag, a three-cell move starts it, the insertion line uses
  `panel.dropBorder`, hovering another tab for 800 ms activates it, and a drop
  pins/moves the tab and saves the order under the profile
  `workbench.panel.pinnedPanels` key like `PaneCompositeBar`. The restored
  order survives a restart. Debug Console opens a read-only, no-session REPL
  shell (`contrib/debug/browser/repl.zig`); interactive debugging and its
  evaluation/history/filter actions remain unported. Cross-location/view drags,
  the composite overflow switcher and pin/unpin title menus are not ported.
  Panel position (top/bottom/left/right), alignment
  (center/left/right/justify) and maximization follow Layout commands and
  context keys, with separate remembered width and height. The title bar
  exposes Maximize/Restore (when supported) and Hide Panel actions. Floating panels
  require browser window infrastructure.

### Source Control

- The native Git extension supplies the groups and
  resources, including the configured treatment of untracked files.
  `SCMViewService` selects visible repositories in discovery order and honors
  `scm.repositories.selectionMode`. Provider registrations are batched for
  the next window turn. A handle that disappears before delivery cancels
  its addition. Explicit selections take effect immediately.
  The Changes view subscribes to visible
  repositories and their inputs and groups. Resource events queue updates
  for the affected repository on the window dispatcher. Membership changes
  detach listeners and retire rows synchronously before Zig releases borrowed
  provider or group pointers. Selection persistence and name/path sorting
  of repositories remain unported.
  The tests and diff benchmarks use the same Git activation path as the app.
  The first Source Control open constructs Changes and Graph together.
  The view descriptor service owns the model and restores its saved state
  before the views exist. Repository tracking, context keys, status and
  Quick Diff continue while the sidebar is closed.
  The SCM contribution (`scm.contribution.zig`) owns
  the Changes/Graph views, SCM service and quick-diff controllers. Each
  Git repository registers its source control, listens to its input and
  owns the two Quick Diff registrations for visible repositories. Views
  observe existing repositories and service events. Unmounting a view
  preserves the draft input and provider registrations. The SCM sidebar
  (`src/vs/workbench/contrib/scm/browser/scmViewPane.zig`) ports the Changes
  view: with one repository the resource groups sit at the top level, while
  `scm.alwaysShowRepositories` adds the repository header (whose count follows
  `scm.providerCountBadge`). Each group has a twistie, its label and a count
  badge. Change rows follow the active `workbench.iconTheme` for file and
  folder icons, including hiding them when the theme is disabled. They use
  Git name and badge colors, the dimmed repository-relative directory in list mode,
  strike-through for deleted files and the faded row state. `scm.defaultViewMode`
  (list/tree), `scm.defaultViewSortKey` (path/name/status) and
  `scm.compactFolders` (tree mode) are honored. The Changes overflow and the
  `Source Control: View as List/Tree` and `Source Control: Sort Changes by ...`
  commands switch modes and sort keys. The commit message and action button
  scroll with the file rows. The commit input is multiline and word-wrapped:
  `Enter` inserts a newline and grows the box within `scm.inputMinLineCount`
  and `scm.inputMaxLineCount` (1..50, defaults 1 and 10). The input shows the
  branch-aware placeholder (`Message (Ctrl+Enter to commit on "branch")`),
  formatting the provider's `{0}` template with the `scm.acceptInput`
  keybinding label like upstream `SCMInputWidget`, with the split Commit
  button below it. Its dropdown opens Commit, Commit (Amend), Commit & Push,
  and Commit & Sync. A clean branch can show Publish Branch or Sync Changes.
  Action-button titles keep the upstream `$(sync~spin)` markup; the terminal
  label builder renders `~spin` markers as retained circle `<spinner>` nodes
  and caches the label nodes per title/theme so the sidebar's per-frame render
  does not reset the phase. Switching back to `$(sync)` removes the spinner and
  restores the static glyph. `Ctrl-Enter` or the primary button commits. Staged changes are committed
  as-is; otherwise `git.enableSmartCommit` or the
  `git.suggestSmartCommit` Yes/Always/Never prompt stages the
  working/untracked changes (`git.smartCommitChanges` `all`/`tracked`) and
  commits them. With nothing to commit the input offers "Create Empty Commit",
  and `git.enableCommitSigning`/`git.alwaysSignOff` are applied to the commit.
  `git.showCommitInput`, `scm.showActionButton`, and the terminal
  `scm.showInputActionButton` setting are honored.
  `Up`/`Down`/`Home`/`End`/`PageUp`/`PageDown` move the selection; while the
  multiline input is focused, `Up`/`Down` move between its lines and
  `Home`/`End` move to line boundaries. `Left`/`Right`/`Space` collapse and
  expand groups and folders, `Enter` or a
  click opens the change, `r` refreshes and `Escape` returns to the editor;
  the mouse wheel scrolls and rows paint hover/selection backgrounds. Tree
  guides follow `workbench.tree.renderIndentGuides`. File rows show inline
  Open File, Stage, Unstage and Discard actions as applicable. Discard asks
  before restoring tracked files or permanently deleting an untracked file.
  Gaps include input validation/history, hover tooltips, multi-selection,
  the tree filter/find, drag/drop and auto-reveal. The status bar is projected from the active
  provider's `statusBarCommands`. Hosted commands retain the extension's
  arguments.
  A checkout entry (`⎇ branch` plus `*`/`+`/`!`
  markers, or tag/commit glyphs) opens the branch/tag quick pick
  (`git.checkout`), and a sync/publish entry (`↻`/`⇧`, with
  `behind↓ ahead↑` when an upstream is configured) runs `git.sync` or
  `git.publish`. While syncing, `~spin` markers in the status entry render the
  same animated `<spinner>` component as the action button. Both commands are registered in the command palette.
  Checkout lists local/remote/tag refs per `git.checkoutType`, skips
  `origin/HEAD`, reuses a local tracking branch for a remote ref and otherwise
  creates one with `--track`; its `+ Create new branch...`,
  `+ Create new branch from...` and `⏏ Checkout detached...` rows run
  `git.branch`/`git.branchFrom`/`git.checkoutDetached`, sanitizing the typed
  branch name with `git.branchPrefix`/`git.branchWhitespaceChar` and dropping
  tags in detached mode. A dirty worktree offers the upstream
  Stash & Checkout / Migrate Changes / Force Checkout choices, and
  `git.pullBeforeCheckout` fast-forwards the target first. `git.sync` honors
  `git.confirmSync` (including "OK, Don't Show Again"),
  `git.rebaseWhenSync`, `git.fetchOnPull`, `git.pullTags`, `git.autoStash`
  and `git.followTagsWhenSync`; a branch whose patches are already upstream
  (`git log --cherry`) asks Always Pull / Pull / Don't Pull and honors
  `git.ignoreRebaseWarning`. `git.enableStatusBarSync` hides the second
  entry. The SCM activity controller renders the commands as `status.scm.0`,
  `status.scm.1`, ... and re-reads them when the active provider's metadata
  changes; with more than one repository it also renders `▣ <provider>`
  (`▣*` when pinned). The `scm.setActiveProvider` picker offers Auto
  and every non-hidden repository, even outside the current view selection.
  Auto unpins the repository. The picker owns its display text while open
  and ignores a selection whose provider has been removed. Repository
  icons in this picker remain unported. Codicons are single-cell glyphs. The terminal checkout picker
  keeps its command rows above the
  filtered refs instead of moving them below, and Force Checkout deletes
  untracked files without a trash step. Blocking Git work does not run on the
  window thread: `Repository` owns the ported `operation.zig`
  `OperationManager` plus a FIFO, runs one request on a `WorkerIo` backing
  worker, and posts the completion through the window queue. Blocking
  operations port upstream `Git.exec` (`vscode/extensions/git/src/git.ts`):
  they wait until the child exits and its pipes close, with no command
  deadline, because network transfers and hooks are silent for long periods
  (Git suppresses transfer progress when stderr is a pipe). They are
  interrupted only by cancellation: the terminal-only `git.cancelOperation`
  command or repository disposal kills the child and unblocks the operation
  fiber. A remote that never answers therefore stays in the running state
  until cancelled, as it does upstream. The Git operation owns a random
  local endpoint and passes a per-operation token to native helper modes of
  the executable. The helpers send Git prompts to Quick Input and wait for
  the commit editor to close. Only the current repository's canonical
  `COMMIT_EDITMSG` is eligible. Cancellation detaches the UI and interrupts
  pending IPC before releasing the operation. These helpers apply to
  extension-launched Git, leaving terminal environments unchanged. The
  status bars
  project the running checkout/commit/sync state with a loading glyph,
  disabled command and the upstream `Checking Out Branch/Tag...` /
  `Committing Changes...` / `Synchronizing Changes...` tooltips; the
  `operationInProgress` context key gates commands. Read-only status
  refreshes remain synchronous and keep a bounded probe deadline
  (`Git.Options.timeout_ms`) so a wedged probe cannot freeze the window
  thread. The
  `git.branchProtection` settings provider (`branchProtection.zig`) is ported:
  protected branches show the `⚿` lock in the status entry and the checkout
  picker. Remaining gaps include branch-protection providers contributed
  through the Git extension API (and their `git.branchProtectionPrompt`
  commit flow), remote source publishers, and the unsaved-document save
  prompts of the smart-commit/stash flows. The activity badge follows
  `scm.countBadge` (`all`/`focused`/`off`). Git history queries use the CLI delegate in
  `src/extensions/git/src/historyProvider.zig`.

### Source Control Graph

- The Source Control Graph (`workbench.scm.history`) is a second section of the
  SCM container. `src/vs/workbench/contrib/scm/browser/scmHistory.zig` ports the
  swimlane/color/reference/view-model generation, and `scmHistoryViewPane.zig`
  renders it on the `ui` DOM: one cell per swimlane, commit subjects/authors,
  ref badges, `●`/`◉`/`◎`/`◌` circles and orthogonal
  `│`/`─`/`╮`/`╭`/`╯`/`╰`/`┼` lanes (no diagonals; the terminal adaptation
  follows lazygit's cell-connection model). Lane/edge colors are keyed to the
  swimlane column (`scmGraph.foreground1..5`), including the commit circles, so
  a column keeps one color even when swimlanes shift. Named refs and
  incoming/outgoing nodes use their reference color on the circle.
  Commits start collapsed. Expanding shows changed files in list or compressed
  tree mode. The inline `workbench.scm.action.graph.viewChanges` action
  creates a repository and revision source URI for Multi Diff without
  expanding the row. It requires a parent or resolved merge base. Minecode
  passes this source to IEditorService in place of the internal browser
  command. The graph supplies its existing merge base for synthetic rows.
  Selecting a changed file opens the original and modified provider URIs.
  DiffEditorInput joins pending model references before the worker compares
  their text. A superseding request cancels both resolutions. Additions,
  including in the first commit, and deletions open a single revision.
  Clicking the `Load More…` row pages older commits in. Pagination keeps loaded commits and requests only the next
  page (`skip` and `limit`), using the existing WorkerIo executor for a detached
  Git read; completion publishes on the window. Growing the list preserves
  the current scroll offset independently of the selected commit, clamping it
  only when the viewport or content bounds require it. Initial history pages
  use the same executor. As in VS Code's `AsyncDataTree.updateChildren`, a
  refresh keeps the current rows clickable until the replacement page arrives.
  Switching providers clears the previous graph immediately. Ref resolution
  and cursor reveal remain synchronous. `scm.graph.pageSize` (50),
  `scm.graph.pageOnScroll` (true), `scm.graph.badges` (`filter`),
  `scm.graph.showIncomingChanges`/`showOutgoingChanges` (true),
  `scm.defaultViewMode` (`list`), `scm.compactFolders` (true) and
  `git.commitShortHashLength` (7) are honored. The title actions select
  All, Auto or one or more references, reveal the current commit, fetch, pull,
  push or publish, and refresh. The Graph overflow switches list/tree.
  The reference picker opens busy and reads Git refs on the window's worker
  executor. Closing the picker detaches its completion and cancels the read.
  The shared quick pick retains the query during loading, groups refs by
  category in provider order and displays the provider icon and description.
  The Git provider applies `git.branchSortOrder` and `git.commitShortHashLength`.
  Checked references start above their groups on reopening. All and Auto
  each exclude every other choice. The graph accepts only checked IDs,
  including those hidden by the query. Dismissal and an empty selection leave
  the current filter intact.
  Background ref changes while scrolled show "Outdated".
  View sections are 1-row headers split into weighted bodies (Changes/Graph
  40/40) with a draggable sash when both sections are expanded. A left click
  on the header (or its chevron) toggles the section and
  clicking a title action runs it without toggling, matching upstream's pane
  header click listener. Pointer motion over a header never changes the
  expansion state; the `ui` library's paint-only `HoverStyle` tracks the
  pointer and highlights the title action, like the browser's `:hover`
  background. With one visible view the header merges into the
  container title.
  Hovering a commit opens a plain-text summary in a rounded popup.
  Graph "Open Changes" opens one virtualized multi-file diff for the selected
  commit, resolving every changed resource on the native worker. Individual
  history rows still open single-file diffs.
  Changes and Staged Changes can open a live multi-file diff, and middle-click
  on a changed resource reveals its corresponding diff without taking SCM
  focus. The optional changed-files list follows the current visible diff.
  Not ported: drag/drop, chat, clipboard copy actions and some Git write
  operations (checkout/cherry-pick/push/publish); one repository per
  workspace so the repository picker is hidden; hover is plain text without
  avatars/markdown/command links; page fetches are capped at 20 per call.
  The commit dropdown offers Commit, Commit (Amend), Commit & Push and
  Commit & Sync. Multi-repository selection and artifacts remain unported.

### Quick diff

- Quick diff is applied as `TextModel` decorations with the upstream
  `dirty-diff-*` classes and overview-ruler entries. Added and modified
  lines paint a left half block (`▌`) in their theme color. Consecutive rows
  form a continuous bar. A deletion paints a small triangle (`▸`) on its
  anchor row. Secondary and patterned decorations use dimmed colors.
  `QuickDiffWorkbenchController` in `quickDiffDecorator.zig`
  attaches a `QuickDiffDecorator` per visible file editor, skips diff tabs,
  and acquires a resource/options-keyed model reference from the window's
  `QuickDiffModelService`. Split editors and the peek share that model; its
  content, provider and Git status events schedule the upstream 200 ms
  debounce. Git status refreshes on file changes and resumes when the window
  regains focus. The original URI models resolve through the same text-model
  service as ordinary diffs. The shared native editor worker receives
  immutable snapshots and publishes versioned results to the decoration listeners. It honors `scm.diffDecorations`,
  `scm.diffDecorationsIgnoreTrimWhitespace` (including `inherit`) and
  `scm.diffDecorationsGutterPattern`. Clicking a change marker (when
  `scm.diffDecorationsGutterAction` is `diff`) and Alt-F3/Shift-Alt-F3 open or
  navigate the retained SCM change peek. Alt-F5/Shift-Alt-F5 go to the next or
  previous change; Escape closes the peek and Ctrl/Cmd-K F2 toggles its focus.
  The peek embeds the normal inline diff editor over the working document and
  the provider’s original URI, has a resizable model-anchored zone, and offers
  a baseline picker for overlapping visible providers. Its registered Git
  actions stage an individual change into the index or revert it and save the
  working document, preserving all other changes.

### Diff editor

VS Code constructs the original and modified code editors in sibling elements of
one document. Minecode passes the owning terminal window’s dispatcher to both
constructors before contributions are installed or models are attached. This
applies to ordinary and restored diff tabs, multi-file diffs and quick diff.
The implementation follows the pinned diff widget; remaining differences are
noted below.

- The diff editor view (`src/vs/editor/browser/widget/diffEditor/` plus
  `src/vs/workbench/browser/parts/editor/textDiffEditor.zig`) opens a
  side-by-side comparison from a changed SCM resource. Both sides retain
  their real resource text models: `diffEditorViewZones.zig` inserts
  model-anchored whitespace to align changed blocks, wrapped lines and other
  view zones. Alignment gaps repeat `╱` in `diffEditor.diagonalFill` over the
  editor background. The terminal cell dimensions determine the angle and
  spacing. `diffEditorDecorations.zig` paints `line-insert`/`line-delete`
  and `char-insert`/`char-delete`; the center gutter shows
  `│`/`+`/`~`/`-` and highlights the current block; dragging it resizes the
  panes. Diffs cover `HEAD ↔ working tree`, `HEAD ↔ index` and
  `index ↔ working tree` (untracked = empty ↔ working, deleted = working side
  empty); title labels name both refs. `Alt-Down`/`Alt-Up` navigate,
  `workbench.action.compareEditor.swapSides` swaps panes and
  `refreshDiff` re-snapshots. Binary and oversized files use an empty side;
  text goes through the shared UTF-8/BOM-marked UTF-16 decoder. Missing and
  binary original resources are distinguished during URI model resolution.
  A missing git binary, `git.enabled=false` or a non-repository leaves the
  editor untouched. Git revision and index resources use distinct read-only
  virtual URIs. Available working-tree files use the
  same editable document, undo history, dirty state and file save/revert
  behavior as an ordinary file editor. Refresh never overwrites unsaved
  working-file changes. The modified side determines the diff input's dirty
  state; swapping preserves the underlying resource identities. Hunk or
  selection revert is one undoable edit and is disabled while the diff is
  stale. File-to-file diff inputs restore from the session, sharing the same
  documents as restored ordinary file tabs. Both sides’ selections, model
  scroll anchors and collapsed unchanged regions are stored in the group’s
  diff resource memento. Virtual Git revision inputs have no upstream
  serializer and therefore are not included in session restoration. Moved
  blocks are surfaced as model decorations, gutter connectors and Compare controls
  in side-by-side mode only; the active comparison aligns both moved ranges.
  Hide-unchanged uses the upstream unchanged-region range model, direct model
  hidden areas, and model-anchored disclosures with keyboard support, tracked
  ranges across edits, and lower-edge scroll anchoring during reveal.
  Each document's diff view model publishes the tracked unchanged regions
  and the new diff together. It transfers visible lines across edits and
  context or minimum-line changes, including when the previous set of
  hidden ranges was empty. This continues while the document is offscreen.
  Both panes use `onDidChangeCursorPosition` to reveal selection endpoints
  outside content flushes. Replaying the cursor on the first frame of a
  recycled multi-diff pane leaves the file's collapsed regions intact.
  Attaching a model preserves the cursor. A fresh text comparison without
  saved state and explicit navigation to the first change call
  `revealFirstDiff`. A pending reveal ends when the diff arrives or the
  widget detaches the model.
  The code editor forwards outgoing view-zone and content-size events.
  `DiffEditorEditors` reports the greater content height of the two panes
  and their combined width plus the overview ruler. A multi-diff template
  listens once to this event. Foreign zone changes and changes to wrapping
  or line height schedule alignment on the next window turn. Standalone
  editors without a window dispatcher apply the change synchronously.
  Symbol breadcrumbs use the shared outline service and reveal the selected
  symbol from the bottom of the hidden range.
  `renderSideBySide: false` inserts original deleted code in view zones above
  the real modified model, with token and inner-character decorations. Both panes share editor input dispatch and own independent
  find, hover and other editor contribution controllers. Scrolling the focused
  pane synchronizes the other pane. Minecode measures
  `diffEditor.renderSideBySideInlineBreakpoint` in terminal columns. The
  default is 80 columns. As in VS Code, automatic layout switches to inline
  at or below the breakpoint and keeps deleted text visible.
  VS Code's `DiffEditorOptions.setWidth` can retain a temporary inline
  override after a continuous resize starts narrow and ends wide. Minecode
  keeps that override only during the gesture. When the pointer is released
  or the 200 ms resize timer expires, `DiffEditorWidget.resetWidthBasedLayout`
  reapplies automatic layout at the final width.
  Diff line indicators and margin classes follow `renderIndicators`; line
  and character backgrounds use the active theme. The registered whole-line
  character variants highlight pure insertions and deletions, and multiline
  character ranges fill through the end of a continuing row. Refresh retains both
  resource inputs, models, mounted views, split, cursors and scroll state. Git snapshot resolution and diff computation run on
  the editor worker; identical content/options reuse a bounded result cache.
  The advanced Myers algorithm uses upstream's dense signed-diagonal arrays,
  and diff-specific wrapping/folding options are applied before mounting either
  model.
  Model-content events debounce a new diff by 200 ms and computation-option
  changes schedule immediate work. Presentation-only changes retain the mounted
  views and models; obsolete results are detached, including on disposal.
  The combined overview ruler uses one cell per lane. Its slider shares the
  modified editor's viewport height, half-row edges and drag hit area, including
  when a horizontal scrollbar occupies the last row. The split sash supports
  double-click reset. `diffEditor.wordWrap`
  overrides the configured editor wrap mode, with the hidden original always
  unwrapped. The editor renderer supports layout whitespace, including scroll
  and hit-testing; diff-specific delegates and alignment use that same view
  layer. Experimental true-inline mode uses injected deleted text and
  strikethrough; empty character ranges render a one-cell marker. The accessible
  diff viewer uses grouped unified review rows (F7/Shift-F7), arrow-key line
  navigation, and Enter to reveal the selected source. Updating a diff
  refreshes the groups while retaining the current row. The accessible-only
  option and explicit user commands independently control visibility.
  Cursor-based Revert requires modified editor text focus. Toolbar Revert
  takes its mapping from the selected hunk. The retained editor title
  and gutter menus expose undoable block/selection revert, Git hunk and
  selected-inner-change staging without rewriting the working file, and the
  moved-code and accessible-viewer title actions. The two legacy review
  command aliases forward to the same registered viewer actions. Gutter
  commands resolve the captured pair of real resource URIs, independent
  of which diff has focus; legacy margin revert buttons are available when
  the gutter menu is disabled. Inline deleted-code controls copy original text,
  reveal original line numbers, support selection, and apply undoable revert.
  The editor configuration node contributes all 20 public `diffEditor.*`
  properties to **Text Editor → Diff Editor** with language overrides.
  The registry excludes `experimental.verifyDiffSampleRate` as upstream
  does. Settings uses its normal checkbox, numeric and enum controls.
  The nullable original line number preference uses **Edit in settings.json**
  to preserve inheritance. The diff pane applies the shared `clampedInt`
  conversion to numeric values before converting the breakpoint to cells.
  Both package algorithm choices retain their configured names and fall
  back to the built-in advanced provider without the JS or Wasm runtimes.
  Dropdown details render Markdown as wrapped text in the terminal.
  `diffEditor.codeLens` enables CodeLens rows in both panes (off by default);
  the normal editor contribution owns their model, viewport resolution,
  command picker and clickable commands. Both real side documents are kept
  in the extension-host model set regardless of which pane has focus. The
  public `vscode.executeCodeLensProvider` command supports both resources and
  its resolution budget. The diff helper offers a whitespace-only-change
  button and a computation-time limit prompt; both update the effective
  modified-resource configuration. The legacy collapse-unchanged setting
  migrates at the workbench's Eventually phase, preserving JSONC comments
  and language overrides. Alt-F1 opens the registered diff accessibility help
  in a retained read-only editor; Alt-F6 disables its verbosity hint. The
  terminal has no browser accessibility tree, screen-reader detection or
  browser audio signals.
  Multi-file diff uses a compressed virtual scroll layout, separately owned
  real document and diff models, and pooled retained file headers. Only
  viewport-intersecting or focused items hold mounted editor controls.
  The Graph comparison distinguishes added/deleted sides from binary
  resources, provides sticky file headers, collapse/expand-all and
  Alt-F5/Shift-Alt-F5 navigation across files. View mode is editor-local.
  Each pooled template retains its diff widget and two code editor widgets;
  model-specific Views and registrations detach on eviction. A direct model
  replacement also retains the unchanged side's View. Model references and
  selections survive eviction.
  Live SCM group and history sources use the registered source resolver and
  preserve surviving document identities as resources change. Explicit
  file pairs resolve without Git, including unsaved working models and encoded
  files. The optional experimental changed-files list supports a compressed
  folder tree or flat list, responsive split width, profile-persisted
  visibility/mode/position, focus and accessibility help. The file header
  resolves scoped actions from the registered menu and forwards the target
  resource URI. The retained disclosure and toolbar support keyboard focus
  and roving action navigation. **Toggle Tab Key Moves Focus** enables
  bidirectional traversal through headers, real diff panes and the optional
  file list, with the normal status-bar indicator. Resource/language
  `editor.tabFocusMode` combines with the global toggle, and native widget
  focus scopes hand off to the adjacent pane instead of wrapping internally.
  Unchanged-region, sash,
  overview-ruler and inline deleted-code selection drags retain window
  pointer capture when the pointer leaves the pane. Both source-backed and explicit
  inputs restore through the normal session serializer. The Developer layout-debug command opens a
  live JSONL report in a side editor, including geometry edits.
  Single and multi-file diff resources share the URI model resolver, including
  asynchronous model-reference acquisition, cancellation and live provider
  updates. The extension host mirrors offscreen documents and sends typed
  diff/multi-diff Tabs API events with actual group move and close operations.
  Quick Diff providers return original URIs only; the shared model resolver
  owns the baselines and the peek reuses their documents. Asynchronous
  extension-host Quick Diff and virtual text providers use the same model
  references; the model-service lifecycle mirrors even unmounted baselines,
  and the source-control diff-information API receives versioned mappings.
  Virtual document updates compute minimal edits on the worker and cancel
  superseded or disposed-model requests. Pooled child editors retain their
  Find, word highlighting, Sticky Scroll, CodeLens, Hover and Suggest
  contribution instances, detaching model-bound requests and view nodes.
  Working-tree diffs expose **Stage Block** in the gutter. In staged diffs,
  **Unstage Selected Ranges** intersects the modified-side line selections
  with the HEAD-to-index changes and writes the result to the index. A right
  click on diff content resolves the editor context menu for that pane.
  Git is registered as a read-only, case-sensitive filesystem provider:
  raw buffers, stat, merge-stage and submodule resources, and exact change
  events use the shared file service. Multiple workspace repositories and
  configured initialized submodules and linked worktrees register independent
  SCM and Quick Diff sources. Git URI reads in empty windows discover the
  containing repository and capture initial status on the worker before
  publishing it; submodule/worktree scans and workspace-folder additions use
  the same capture. Direct synchronous filesystem stat and initial workspace
  startup retain their synchronous paths. SCM active-repository selection
  follows active editors, tree focus and pinning; workspace-folder removal
  releases independent providers unless visible text editors or a remaining
  workspace ancestor retain the repository.
  Workspace edits from either real inner editor support active-editor snippet
  sessions and shared undo/redo, including asynchronously reopening closed
  affected text models. Refactor preview uses the registered multi-diff source,
  retained checkboxes, grouping-specific tree state and scoped actions.
  The native diff provider falls back to the built-in advanced computer for
  optional JS/Wasm package algorithms, which are not bundled in this port.

### Search

- The Search panel is a terminal adapter (`src/vs/workbench/contrib/search/browser/searchViewTerminal.zig` and
  `src/vs/workbench/contrib/search/browser/searchWidget.zig`) over the upstream-shaped portable view:
  `src/vs/workbench/contrib/search/browser/searchView.zig` owns the query
  lifecycle, messages, focus state and replace flow;
  `searchResultsView.zig` owns the data source, ordering, row labels and
  accessibility labels; `searchCompare.zig` ports the comparers;
  `searchActionsBase.zig`, `searchActionsNav.zig`, `searchActionsTopBar.zig`
  and `searchActionsRemoveReplace.zig` hold the action helpers/runners; and
  `src/vs/workbench/services/search/common/queryBuilder.zig` builds the text
  query. The Search descriptor mounts its body on first reveal.
  Search Editor can use the workspace search service before the first
  sidebar search. Switching composites keeps the form and results alive.
  Workspace replacement releases both view and service. A later reveal
  can reuse the active container. The terminal keeps the `search` alias
  for stored activity state. Moving the view across locations remains
  open. `Alt-F` opens the panel. Click the chevron or press `Ctrl-R` to
  toggle Replace. The ellipsis below the inputs opens the include/exclude
  fields (`Alt-D`). `Tab` moves through the fields and controls, and
  `Ctrl-Down` / `Ctrl-Up` move between inputs.
  Matching options are `Alt-C` (case), `Alt-W` (whole word), `Alt-R` (regex)
  and `Alt-P` (preserve case). Results show file icons, directory descriptions,
  right-aligned count badges and inline replace/dismiss actions on hover or
  focus. The result tree follows `workbench.tree.renderIndentGuides` and
  marks shortened previews and labels with ellipses. **Open in editor** opens
  a pinned Search Editor with its own query, case/word/regex options, context
  line count, and include/exclude filters. Its query form mounts in the pane's
  document above the results. Enter or the title action runs the
  query in place. Submitting a nonempty query updates the in-memory
  Search Editor configuration and tab name before the search starts.
  An empty submission leaves the previous results and name in place.
  Tab names use the trimmed query and the upstream UTF-16 length limit.
  The generated results show source syntax and match
  highlights. Enter or double-click opens a result at its source location.
  `Enter` opens a match or toggles a folder/file. `Left` / `Right`
  collapse or expand, `Delete` dismisses, and `Alt-Enter` replaces the
  selection while Replace is active. The Replace All icon and `Ctrl-Alt-Enter`
  open a Replace/Cancel dialog. Search applies all targeted matches as one
  workspace edit and saves the affected text working copies. One Undo in an
  affected editor restores the changes across files. Match highlights and the struck-through
  original text and inserted replacement use theme colors from the port of
  `searchview.css`. The terminal uses one-line input boxes and cell-sized
  spacing. The replace toggle stays on the search row; upstream centers its
  16px icon over the whole search+replace block, and a cell grid cannot center
  a glyph between rows. The search option toggles and the replace/exclude
  buttons are `ui.Icon` controls: the library sizes each glyph with its icon-width policy
  (Nerd Font private-use artwork is two cells), so the widget never
  substitutes a wcwidth cell count for the control width and only paints the
  active, focus and hover backgrounds. The whole-word underline is drawn only for the plain fallback;
  a resolved codicon already contains its own. Results stream incrementally and follow
  `search.defaultViewMode` (list by default), `search.sortOrder` (`modified`
  falls back to path order because the terminal search service does not collect
  file stats), `search.collapseResults` and `search.showLineNumbers`; a single
  workspace root is transparent and list mode flattens files, matching
  upstream. **Open in editor** sits beside the count when space permits.
  A capped result snapshot preserves the limit notice in the editor.
  `files.exclude` and `search.exclude` are honored through
  `src/vs/workbench/services/search/common/search.zig` and the ported glob
  expression, including `false` entries, `!` exceptions and `{ when: ... }`
  sibling clauses; `search.useIgnoreFiles`, `useParentIgnoreFiles`,
  `useGlobalIgnoreFiles` and `search.followSymlinks` are read by the query
  builder. The Zig workspace worker walks each root using zlob and compiles
  each query once with the bundled PCRE2 library. It uses JIT where supported.
  The window supplies immutable snapshots of open editors, which the worker
  searches first. An open editor suppresses its disk result even when its
  current content has no matches. The worker sends typed per-file matches,
  preview ranges and context lines over the bounded result queue. Single-line
  regexes search individual lines. Multiline regexes search the decoded file
  and map byte offsets back to lines. Cancellation is checked between subjects
  and inside regex matches using PCRE2 callouts. PCRE2 retains its default
  match-work limit. The worker skips binary files and honors the query's file
  size limit. Open buffers default to a 10 MB limit. Not ported: explicit `files.encoding` conversion,
  extension-provider/remote text search, AI/notebook results, Search Editor file persistence and peek,
  only-open-editors and SCM changed-files modes, multi-selection, context
  menus, drag/drop, clipboard actions, search history and view-state
  persistence, compressed folder chains, and `./`/absolute search-path
  expansion or per-folder settings. The AST-level `fixRegexNewline` rewrites are not
  ported. Workspace folders are searched sequentially, not in parallel. The
  filesystem is not watched; edits to the active editor schedule a debounced
  re-search instead.

### Opening a folder

- Folder opening follows the workspace model: a directory argument stat'd from
  the CLI becomes a `Workspace` folder through
  `src/vs/platform/workspace/common/workspace.zig` and
  `src/vs/workbench/services/workspaces/common/workspaceContextService.zig`.
  `ExplorerModel` builds its roots from `getWorkspace().folders`, so opening a
  folder shows that folder as the Explorer root and starts with an empty
  editor group; files on the command line still open as tabs. Opening only
  files uses an empty workspace, as upstream does. A path-less command line
  appends `.` and therefore opens the process working directory as the folder;
  that is a terminal-launch default, not upstream `code` behavior (which shows
  an empty window), and `--session` keeps its own restore fallback without
  adding the directory.

### Window startup and shutdown

- The terminal host supplies the window document and initial services, calls
  `Workbench.startup()`, then opens command-line files. Startup mounts the editor
  part before the first frame. Shutdown follows upstream's
  `ILifecycleService` sequence: `onBeforeShutdown` vetoes (the ported native
  working-copy tracker contributes the final veto and save confirmation), then
  `onWillShutdown` joiners, then `onDidShutdown`; the host leaves its input loop
  only after that sequence completes. The window saves its session, history and
  layout before it delivers the did-shutdown event and releases the terminal.
  The workbench contribution registry creates Quick Diff at `Restored` and
  disposes it on `onDidShutdown` while editors and their services are live.
  Direct native teardown disposes the same instances. The window releases
  root singleton services after the editor panes, then releases their storage.
  DocumentSemanticTokensFeature listens to the theme service. It clears
  tokens immediately on a theme change, releases the provider result and
  requests a full result with the new styling. The terminal theme event
  carries no borrowed theme. Styling reads the active theme on demand.
  Viewport semantic tokens schedule work on scroll and read configuration at
  the scheduled deadline. Scrolling preserves outstanding range requests.
  The terminal joins pending file saves before the final veto reads dirty state.
  A failed write or a newer unsaved edit still prompts for confirmation.
  The native backup tracker now flushes modified working copies on reload or
  quit when Hot Exit is enabled. It first waits for configured shutdown
  autosaves, and vetoes shutdown on backup errors. When Hot Exit is disabled
  or backup storage is unavailable, it takes the confirmation branch.
  Developer: Reload Window uses the same lifecycle with a reload reason and
  reconstructs the workbench from a snapshot of its current workspace,
  editor part and layout. Persistent terminal reconnection remains unported.
  Editor groups mount their active panes beneath the editor part’s grid. Directional
  focus chooses the most recently active group sharing the requested edge. At the
  outside edge, focus wraps within the same row or column. The group focus actions
  register Ctrl+1 and the Ctrl+K, Ctrl+Arrow chords with the keybinding service.

### Empty editor group

- An empty editor group centers a cell-art watermark. The sole empty group
  also shows Show All Commands, Toggle Terminal, and Find in Files with the
  current terminal keybindings. Click a row or use Tab, the arrow keys, and
  Enter or Space. `workbench.tips.enabled` controls the shortcut rows. In a
  short pane the rows take priority over the artwork. Empty split groups show
  the watermark alone when it fits. The terminal uses a fixed set of tips and
  cell artwork in place of the browser's randomized tips and SVG letterpress.

### Editor rendering and status bar

- The editor is rendered through the library (`src/vs/editor/standalone/browser/terminalEditorView.zig`): text,
  syntax colors, configured ruler columns (`editor.rulers`), a one-row scroll
  shadow after scrolling, `marginClassName` gutter row tints and marker-cell glyphs for
  the known diff/edit/comment line classes (the marker cell is reserved while
  such a decoration exists), glyph-margin glyphs (compacted 1-3 cell lanes with
  a themed `●`/`▲` mapping for the known glyph classes, reserved only while a
  glyph decoration exists) and their `glyphMarginHoverMessage` tooltip cells,
  right-aligned line numbers (inactive/active colors from
  `editorLineNumber.*`; the column follows `editor.lineNumbers`,
  `editor.lineNumbersMinChars` and the digit count), wrapped-line markers,
  `renderLineHighlight: gutter|all`, focus-only highlighting via the forwarded
  editor focus, selections
  (the theme `editor.selectionBackground` with dimmed covered text), the current
  line and a hardware cursor. The workbench status bar is a
  full-width bottom row built from the ported
  `StatusbarModel`/`StatusbarPart`/`StatusbarService`
  (`src/vs/workbench/browser/parts/statusbar/`) and the ported editor-status
  controller (`src/vs/workbench/browser/parts/editor/editorStatus.zig`):
  entries use upstream alignment/priority/compact rules and resolve the
  `statusBarItem.*` kind/hover colors (including the compact-group hover pair),
  the bar builds a one-row flex `ui` surface
  (left items grow and right items are row-reverse), with one cell of outer
  padding on both sides, and the right side
  shows selection, indentation, encoding, EOL and language. Clicking an entry
  focuses it and runs its command: selection opens Go to Line/Column, and the
  other values open the indentation, encoding, EOL and language pickers
  through the ported quick-input service
  (`src/vs/platform/quickinput/browser/quickInputService.zig`).
  The terminal-only `workbench.hint` entry starts empty on the right.
  StatusbarService keeps its last complete message when formatting would
  exceed 256 bytes. This persistent entry is independent of the timed
  status messages displayed by NotificationsStatus.
  Arrow keys, Home/End, Enter/Space and Escape navigate while focused,
  `Ctrl-Alt-S` toggles editor/status focus, and the `Focus Status Bar` command
  is in the palette.
  The controller projects the active code editor into
  `IEditorStatusTarget` itself (`createTarget`); the editor widget no longer
  imports the status contribution. The workbench uses its status-bar part; the
  editor view no longer renders a built-in fallback status string.
  The bar's terminal adaptations are documented in
  [terminal-ui.md](terminal-ui.md): codicons are plain glyphs, `~spin` markers
  and active progress use the built-in `<spinner>` element, text ellipsis is
  the clipping line's marker, focus is an underline, the tooltip is plain text, hidden
  entry state is in memory; Escape dismisses the hover tooltip, a right-click
  opens a menu with status-bar and entry visibility actions. Extension-owned entries also
  offer Manage Extension. Overlay widgets and a single-line terminal input box
  (`ui/src/widgets/inputbox.zig`) are in place, and the find bar is wired: Ctrl-F opens
  find (a single-line selection seeds the query), Ctrl-R opens the replace row,
  Enter/Shift-Enter go to the next/previous match, Escape closes, Tab switches
  between the find and replace inputs, Up/Down recall previous find/replace
  strings. Each editor applies `editor.find.cursorMoveOnType`,
  `findOnType`, `closeOnResult` and `loop` from its configuration.
  `seedSearchStringFromSelection` (never/always/selection),
  `autoFindInSelection` (never/always/multiline), and the find and replace
  history settings also follow per-language overrides.
  Alt-C/Alt-W/Alt-R toggle match case,
  whole word and regex, Alt-P toggles preserve case, Alt-L limits the search to
  the current selection(s), Alt-Enter selects all matches, and Ctrl-Alt-Enter
  replaces all. The bar shows clickable replace-toggle, previous, next, close,
  match position/count, `Aa`/`ab`/`.*`/`Sel`, preserve-case, replace-one and
  replace-all controls (clicks do not take focus; the keyboard keeps its key
  map), and its bar/input/toggle colors resolve the `editorWidget.*`,
  `input.*` and `inputOption.*` theme ids (the terminal fallback keeps the dark
  defaults). While find is open, `editor.find.addExtraSpaceOnTop` adds a real
  model-anchored view zone above line 1, with the bar's 1-2 cell height. The
  spacer scrolls with the editor content, while the overlay stays fixed; the
  upstream selection-overlap rule determines whether opening adjusts the
  scroll position. Both diff panes own independent zones and contribution
  view state. Find/replace history is kept per widget. The browser accessibility tree and macOS shared find clipboard
  (`globalFindClipboard`) are not available; terminal clipboard support is
  host-owned. The
  find, search and quick-open inputs share the completed `InputBox` editing
  behavior: Shift selection, Ctrl-A, word-wise movement/deletion, undo/redo,
  mouse drag selection and caret-follow horizontal scrolling. The focused
  input uses the terminal’s native blinking bar cursor.

### Quick open

- Quick open is wired through `src/vs/workbench/browser/quickaccess.zig`: `Ctrl-P` opens
  "Go to File" with recent editors first and workspace files as the query is
  typed, and typing `>` switches to the command selector. Recent editors come
  from `HistoryService`'s workspace-scoped `history.entries` storage (up to 200
  entries, saved on will-save-state), so opening another folder never lists the
  previous folder's files. Resources matching `files.exclude`/`search.exclude`
  stay out of the list, and deleted files/folders are pruned when the file
  watcher reports them; an open file picker refreshes when that pruning
  removes entries. `workbench.editor.navigationScope` chooses the
  default, per-group or per-editor navigation stacks, and changing it starts
  fresh stacks, as upstream does. Back and Forward reopen a file in the
  recorded group even when another split already shows it. Mouse
  back/forward navigation is not wired
  because terminal pointer events do not report back/forward buttons. The command selector
  opens with the upstream `F1` binding. The terminal also supports `Alt-P`
  because a plain terminal reports `Ctrl-Shift-P` as `Ctrl-P`.
  Ctrl-N/Ctrl-P select the next/previous item (the terminal form of the macOS
  quick-pick bindings), Up/Down and PageUp/PageDown move by one or a page,
  Ctrl-Home/Ctrl-End jump to the ends, Enter accepts, Escape or
  an outside click closes, the wheel scrolls the list, and clicking a row
  accepts it. A rounded frame encloses the input and results. File and command
  groups are labeled on their first row. A row keeps the browser icon-label
  line: name, description and detail share one clipped line, so a long name
  keeps the row and the trailing text ends in the UI text ellipsis. The
  keybinding keeps its fixed column; item buttons and row actions appear on
  the hovered or focused row (or when a button is always visible). Selected
  and hovered files offer
  Open to the Side, and recent entries offer Remove from History. Commands
  display their resolved shortcut as keycaps. The gear opens the keyboard
  shortcuts JSON file with Find set to the selected command ID. Go to File uses the Zig directory walker for the upstream
  `ISearchService.fileSearch`: opening the picker starts one listing per
  session, honors `files.exclude` and `search.exclude`, `.gitignore`/`.ignore`,
  `search.useIgnoreFiles`/`useParentIgnoreFiles`/`useGlobalIgnoreFiles`, and
  `search.followSymlinks`. The listing and filter/sort work run on a background
  worker thread; keystrokes never walk or score the checkout on the event-loop
  thread, and the cached raw paths serve every later keystroke in that session.
  Results are capped at 512 per query (200,000 cached paths per session), and
  matching uses the ported `fuzzyScorer.scoreItemFuzzy`
  label/description/path scorer, including its path-identity, label-prefix and
  match-compactness boosts (Unicode words are scored per codepoint and word
  filters fold ASCII + Latin-1 case, so the emoji/UTF-8 highlight alignment from
  #113404 and the Japanese/Umlaut word cases match upstream); the scorer cache
  is not used by the picker. macOS Unicode normalization remains unported.
  Symbol (`@`), go-to-line
  (`:`), link and help providers, and absolute/relative path queries are not ported. Command
  history is in memory for the session.

### Shared document and layout

- Visible text editors and the two sides of a diff share the workbench's editor
  document and layout tree. The split grid positions the group elements, and
  each group mounts its active editor below the title. The port registers the
  grid, split, group and editor viewport styles on that document. Tabs and
  breadcrumbs are retained DOM roots under each group's title node. Separators,
  terminal-backed previews, editor panes and their child views are mounted DOM
  surfaces too; the owning `ui.Window` is the only layer that paints the shared
  cell frame and presents it.

### DOM widget migration

Quick Open mounts its absolutely positioned widget directly under the workbench
container. It retains its input node across result updates and window resizes.
The window document owns focus and delivers blur and focus events as the picker
opens and closes. Settings Search, split text editors, the extension details
pane, the accessible view and the status bar also mount into this document.
Breadcrumbs and drag feedback use the same window for painting.

Explorer, Source Control, Extensions, Search results, panel views, diff editors
and previews also mount under their part or tab. The terminal emulator, image
protocol and native borders contribute cells to the same frame.
[DOM view bodies](terminal-ui.md#83-dom-view-bodies) describes mounting and
disposing a view body.

### Mouse input

- Mouse input is wired through the library: SGR reports in mode 1003/1006 become
  `ui.MouseEvent`s, `Window.elementFromPoint` hit-tests the box tree, and a
  press focuses the element under the cell. The terminal loop stamps
  `MouseEvent.detail` with `ui.ClickTracker` (same cell/button within 500 ms).
  Window blur resets the sequence. A left double-click is detail 2 and a triple click detail >= 3, and the
  document emits the separate `dblclick` event after even click counts.
  Selectable text and one-line inputs select a word on detail 2 and a
  paragraph on detail >= 3, with a drag extending by that granularity.
  In the editor, left-click places the
  caret, Shift-click extends, dragging selects (a selecting drag is not a
  click), the wheel scrolls three view lines in the pane under the pointer
  without moving the caret or changing keyboard focus, and the
  right-edge overview-ruler/scrollbar column accepts click and thumb drags.
  Idle motion drives hover in the find bar: the option toggles and `All`
  highlight, clicking them runs the action without stealing input focus, and
  clicking an input places its byte caret. Clicking the editor blurs the find
  bar so the keyboard returns to the editor. Mouse pointer shapes use the
  kitty/xterm OSC 22 protocol: editor text and Markdown content show the I-beam,
  Markdown links, widget buttons/rows, tabs, status/activity/panel entries,
  quick-pick rows show the hand, dialog buttons show the hand (cell hit test),
  pane/sidebar sashes show
  `ew-resize`/`ns-resize`, and editor drags show `grabbing`, `copy` or
  `no-drop` according to the target. Leaving the app
  restores `default`. The shape is resolved from the inherited
  `ui.Style.pointer` field by hit testing. Activity bar, editor tabs,
  breadcrumbs, breadcrumb picker, terminal tabs, notifications, quick pick,
  view rows and DOM chrome declare their pointers on the DOM nodes; the
  remaining direct-painted chrome (sashes, placeholders, context menu, dialog)
  maps its existing hit tests. Drag the panel divider along its sizing axis to
  resize the panel. The sidebar, panel and editor sashes highlight with
  `sash.hoverBorder` on hover and during a drag. Terminals without OSC 22 ignore
  the pointer sequence.
  Tabs, activity overflow, sidebar views, terminal and status-bar entries use
  owner context-menu actions. Tab and sash double-click behavior follows the
  corresponding parts. Horizontal wheel/Shift+wheel
  scroll the line content when it overflows; both wheel axes are consumed by
  the editor's scrollable element, including over its gutter and scrollbars.
  The bottom horizontal scrollbar accepts track clicks and thumb drags
  without moving the caret.

### Keyboard and focus

- Keyboard events and focus are library features: nodes take listeners, the
  active element receives keys, and Tab/Shift-Tab move through focusable nodes
  (`Element.focusable` / `Element.tab_index`). See
  [`ui/README.md`](../ui/README.md) and [terminal-ui.md](terminal-ui.md) §4.4.

### Text clipping and wrapping

- Rows and labels keep their upstream text and let the UI library clip it. The
  browser model is a plain inline line (text nodes and `span`s) inside a block
  with `overflow: hidden` and `text-overflow: ellipsis`; the container's
  `white-space` decides the flow (`pre` for the single-row chrome, `normal` or
  `pre-wrap` where the browser wraps). The marker is display-only, takes the
  containing line's paint, and the DOM text is never pre-sliced. Widgets no
  longer carry private cluster walkers or append their own `…`.
- Converted surfaces: quick-pick rows, the Problems and Outline tree rows, the
  breadcrumb picker rows and editor-type button, search file/match rows, status
  bar items, Extensions list rows and detail-editor header lines, SCM view rows
  and history subject/author/ref badges, editor tabs and the tab drag image,
  the bulk-edit preview rows and the multi-diff file list. The extension detail
  README body is the deliberate exception: its per-run column spans feed the
  text-selection projection, so it keeps the shared cell walker
  (`ellipsizeText`). Non-UI truncation (Git short hashes, test previews, search
  replace confirmation) is unchanged.
- `ui` blockifies an inline-level child of a flex container (CSS Display §2.7)
  before deriving its boxes, so a flex label's text run and inline spans form
  one inline formatting context; previously the block layout treated each text
  child as its own line, which hid the author line and skipped the marker.
- The Markdown renderer builds `table`, `thead`, `tbody`, `tr`, `th` and `td`
  elements following the structure of marked's `Renderer.table`. The table
  formatting context in `ui/src/layout/table.zig` measures a temporary DOM.
  It returns cell fragments for scrolling, link hits and plain-text selection.
  Only visible rows are mounted in the pane. They retain the measured widths
  even if the widest cell or the entire header is offscreen. Hover layout
  keeps the 24-cell column cap and 96-cell total cap because the hover does not
  know its width; the participant clips a table still wider than the box. The
  preview re-lays every parsed table at its content width: each column starts
  at its max-content, shrinks toward its min-content when the table is too
  wide, and receives a proportional share of the surplus so the table fills the
  pane. Each cell wraps at its column width using the UAX #14 opportunities a
  browser table cell uses (words stay whole, hyphens permit a break); a word
  with no break opportunity overflows and is clipped by the shared marker.
  Every wrapped line carries the logical row's block metadata, alignment and
  header paint, so preview scroll sync and hover geometry are unchanged.


## Tokenizer

- The syntax-tokenizer stack from `vscode/src/vs/editor/common/model/tokens`
  and `textModelTokens.ts` is ported and wired into `TextModel`:
  tokenizer state tracking, incremental edits, background tokenization,
  attached views, token events, language switching, semantic-token overlays,
  and `getWordAtPosition`/`getWordUntilPosition`.
- Ported tests: upstream `lineTokens.test.ts`, `tokensStore.test.ts`,
  `model.modes.test.ts`, and the default-word cases from `model.test.ts`.
  The threaded path is covered by
  `workbench/services/textMate/test/browser/backgroundTokenization.test.zig`
  and the `MonotonousIndexTransformer` port tests.

### Bracket-pair colorization

- Bracket pairs are parsed by the ported 2-3 tree AST
  (`src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/bracketPairsTree.zig`): compact lengths, dense immutable
  bracket-id sets, bracket tokenizer, parser, and text/bracket/pair/invalid/list
  nodes.
- Edits are mapped through `beforeEditPositionMapper`, combined across queued
  changes, and parsed incrementally using `nodeReader` subtree reuse. The
  parser falls back to a full rebuild when no reusable node is available.
- `TextModel.bracketPairs()` exposes `getBracketPairsInRange`,
  `getBracketsInRange`, matching/enclosing/navigation helpers, and
  unmatched-closing detection. The upstream non-AST fallback matcher is ported
  as well; it is used for documents above the AST length limit. The AST
  is built lazily by visible bracket-guide and colorization queries, subject
  to upstream’s maximum supported document length. The native Vim and Helix
  engines query this AST for `%`/`mm` and bracket text objects; the tokenizer
  resolves language configurations through the same resolved configuration
  service the fallback matcher uses, including the built-in plaintext default.
- `ColorizedBracketPairsDecorationProvider` turns colorized brackets into
  `bracket-highlighting-N` / `unexpected-closing-bracket` decorations, honoring
  `bracketPairColorizationOptions`. The view resolves them before decorations,
  and the AST's change event invalidates the resolved decoration cache. Dirty AST ranges are updated when queried, as in upstream.
- Colorization is enabled by default, matching
  `EDITOR_MODEL_DEFAULTS`/upstream. `editor.bracketPairColorization.enabled` and
  `editor.bracketPairColorization.independentColorPoolPerBracketType` are read
  from settings. The TUI paint boundary maps `bracket-highlighting-N` to
  `editorBracketHighlight.foreground1..6`, skipping transparent/missing entries
  and cycling the rest exactly like upstream's theme participant; unmatched
  closing brackets use
  `editorBracketHighlight.unexpectedBracket.foreground`. When the active theme
  does not define the ids (the default themes do not), the scheme-specific
  upstream defaults are used.
- `BracketPairsTree` owns the initial and token-aware ASTs and their separate
  edit queues, as upstream does. The first AST consumes available tokens, or
  the fast tokenizer if there are none. Both trees initially share a root;
  token changes affect only the token-aware tree and content changes affect
  both. Queries flush pending changes incrementally while displaying the
  initial tree. Background completion releases the initial reference and emits
  the change event, rather than forcing a full reparse. Unchanged subtrees
  are shared with explicit ownership; the tokenizer reads lines lazily and
  skips reused nodes.
- Language configurations are registered on `LanguageService` with
  `registerLanguageConfiguration` and promoted on first use into the ported
  `LanguageConfigurationRegistry`, which implements upstream priority merging,
  the default `plaintext` contribution and change invalidation.
- `LanguageService` also carries the language registry: id/alias/mimetype
  contributions (generated `text/x-<id>` mimetypes, first-mimetype-wins),
  extension/filename/filename-pattern and first-line detection, sorted
  language names, and `createById`/`createByMimeType`/`createByFilepathOrFirstLine`
  selections that re-emit when languages are registered. The TUI editor
  registers its bundled language table (extensions per language) on the service
  at startup and resolves file paths through the ported language associations
  (the old hard-coded extension map is gone). `workbench/services/language/common/languageService.zig`
  ports the workbench registration surface, including `files.associations` →
  configured associations. Each shared document owns its registration
  strings. The workbench applies patterns on model publication and settings
  changes, including to documents without a mounted editor.
- The language-support helpers are ported: rich bracket grouping and
  forward/reversed bracket search (`RichEditBrackets`, `BracketsUtils`),
  `ScopedLineTokens`, electric-character matching, and `OnEnterSupport`
  (`languages/supports/onEnter.zig`, wired into the resolved language
  configuration with the upstream `onEnter.test.ts` cases). The resolved
  configuration also exposes `getBrackets`/`getElectricCharacter` backed by the
  ported `RichEditBrackets`/`BracketElectricCharacterSupport`.
- The TUI paints TextMate syntax colors for supported file extensions.
- Bracket-pair decorations remain model-level only; the TUI does not paint
  inline decoration classes yet.
- Not ported: tree-sitter tokenization, font-token annotations, and custom
  `wordPattern` language configurations.
- Background tokenization is ported from the upstream workbench path, not
  just the fallback: `ThreadedBackgroundTokenizerFactory` owns one
  `ui.Worker(Command, TokensAndStates)`, `TextMateWorkerTokenizerController`
  keeps the renderer state store and pending edits, and the worker streams
  serialized token blocks and state-stack deltas back over the message channel
  (the terminal stand-in for `postMessage`). Edit text is one refcounted
  `ui.SharedBytes` shared by the controller's pending change and the worker
  command, and full-document buffers are transferred with `ui.Transfer`;
  the worker adapter wakes on edits instead of sleeping through its debounce
  interval. The renderer applies deltas on its main loop and shares the
  compiled token theme as an atomic `ui.Shared(ThemeSnapshot)` instead of
  upstream's serialized `$acceptTheme` copy. TUI startup
  enables it with `Workbench.enableAsyncTokenization`; tests keep the
  synchronous `DefaultBackgroundTokenizer` unless they opt in. The default
  tokenizer remains the fallback when async tokenization is disabled, the
  model is too large for syncing, or the tokenizer has no TextMate grammar.

## View model

- Ported the portable view-model decoration core: glyph-margin lane
  assignment, the coordinates-converter interface with its identity
  implementation, model-decoration visibility filtering, and the inline /
  injected-text decoration computers.
- The TUI uses a reduced port of `viewModelLines`: wrapped model-line
  projections, view-line prefix sums, view/model conversion, incremental line
  mapping, hidden model-line ranges, and the guide queries
  (`getViewLinesIndentGuides`, `getViewLinesBracketGuides`,
  `getActiveIndentGuide`) with upstream's wrapped-line blocking/filtering.
  Folding uses the hidden ranges to project a smaller view (see below); view
  zones, decorations, and the browser-facing `viewModelImpl` rendering stack
  are not ported.

## TextMate engine

The engine is the standalone [`textmate/`](../textmate/README.md) package,
wired into the editor through
`src/vs/editor/common/model/tokens/textMateTokenizer.zig`. The package README
is the authoritative source map, UTF-8/UTF-16 contract, language-asset record,
test ledger and background-tokenization integration note; this document does not
duplicate it.

## Markdown

### Markdown language features

- `markdown` documents get a native in-process language service for document
  symbols, breadcrumbs, Outline, Go to Symbol, heading/link folding,
  section-aware Sticky Scroll, document links and `editor.action.openLink`,
  definitions, references, rename, document highlights, smart selection, path
  completions, hover, workspace symbols, link-definition code actions and
  Markdown validation markers. No Node runtime or language-server process is
  needed.
- The service runs in a lazy `ui.Worker`; the window dispatches results and
  converts UTF-8 byte ranges to editor ranges. Document-local work uses the
  per-version parse/TOC/link cache; cross-file definitions, link targets,
  references, rename and validation resolve through the worker workspace
  adapter (open documents take precedence over disk).
- `markdown.findAllFileReferences` is a Markdown editor command backed by the
  same workspace link cache; it shows the found links through the generic
  `editor.action.showReferences` picker at position 1,1. The
  `markdown.suggest.paths.includeWorkspaceHeaderCompletions` setting is
  resource-scoped with the upstream `onDoubleHash` default, and
  `markdown.editor.filePaste.videoSnippet`/`.audioSnippet` are resolved per
  document and passed to the native paste/drop snippet builder.
- Validation is debounced, publishes through `MarkerService` under the
  `markdown` owner, and is gated by the resource-scoped `markdown.validate.*`
  settings (disabled by default). Workspace symbols feed the existing quick
  access registry; file moves update links through the shared working-copy
  file-operation and bulk-edit paths, honoring
  `markdown.updateLinksOnFileMove.*`.
- The GitHub slug algorithm, HTML `id` TOC entries, definition/reference link
  identity and all pinned `vscode-markdown-languageservice` 0.5.0 tests are
  ported. The full source map, coverage ledger and adaptations are in the
  service README.
- The persistent workspace cache is invalidated by the existing filesystem
  watcher per resource; diagnostics reuse the manager stat/link state; the
  extension host revives third-party document-link providers; copy/cut/paste
  and synthetic drops run through the portable paste/drop controllers with
  in-memory clipboard metadata; and `markdown.links.openLocation=beside` opens
  a side editor group.
- Paste/drop media and file items use the portable copyFiles path to generate
  destinations and return `WorkspaceFileEdit` creation edits with contents;
  the shared bulk-edit service performs the writes. After an edit, the
  editor anchors an insert button at the end of the tracked range. It opens
  the shared action widget with a checkmark on the applied edit. Moving the
  cursor outside the range, changing models or closing the editor releases
  the session. Explicit Paste As still uses Quick Input. The scoped paste
  and drop widget context keys and shortcuts remain open.
- Remaining terminal boundaries: there is no OS file-drag source, the system
  clipboard is text-only (no HTML/rich formats), external file renames reach
  the watcher as create/delete events rather than rename events (as in
  upstream), and the workbench has no restricted-mode trust service so
  `is_trusted` is true.

- Hover markdown is parsed by the pinned `taggon/markdown-zig` package
  (commit `85bcc67`, MIT), a CommonMark + GFM parser that produces mdast. The
  terminal renderer in
  `src/vs/editor/common/markdown/markdownTerminalRenderer.zig` maps that
  tree to a shared `markdown.Dom` builder used in the preview, extension
  editor, hover, completion details and editor messages. It mounts paragraphs,
  headings, nested/ordered/task lists,
  block quotes, fenced and indented code, thematic breaks, GFM tables,
  emphasis, strikethrough, inline code, links/autolinks and images. Fenced
  code blocks are tokenized with the same TextMate grammars as the editor; the
  fence info string resolves through common aliases (`js`, `ts`, `py`, `sh`,
  ...), a fence without a language falls back to the editor's language, and an
  unknown language renders as plain code. The document preview and extension
  details request each fence's grammar on first use and refresh when the
  grammar loads or the token color map changes. Preview and extension-detail
  code-block backgrounds resolve `textCodeBlock.background` from the active
  theme; hover code spans stay transparent so the widget surface shows
  through. Glyph hover passes the hover foreground as the default prose color
  (`ParseOptions.text_color`); structural colors (code, links, headings) keep
  their fixed palette.
- Terminal substitutions: actionable editor-hover links show the underlined
  label with the destination retained as metadata (file and HTTP(S) links
  use the shared opener, including file line/column fragments). Their
  destinations do not affect the popup's measured width. Other schemes appear as plain labels; noninteractive consumers outside
  editor hover can retain the readable URL suffix. Hover images
  show their alt text; tables render as box-drawing grids with width-capped
  columns; one blank line separates sibling blocks in place of browser margins;
  tabs expand to four spaces. MDX, math and frontmatter are disabled; command
  URI activation requires the upstream trusted Markdown contract and is not
  enabled here.
- The UI inline formatting context wraps prose, mixed images and text,
  and code. Keycap padding participates in line layout as inline edges.
  A wrapped quotation generates one opening and one closing quote across
  the visible fragments. Blockquotes, thematic breaks and heading separators
  use UI-generated strokes. Footnote references use superscript links to the
  definition's block anchor. The terminal uses the normal text baseline.
- The Markdown renderer preserves the list and item hierarchy of marked's
  `Renderer.list` and `Renderer.listitem`. Each projected line keeps a
  reference to its item, so visible rows can reconstruct their `ul`, `ol`
  and `li` ancestors even when scrolling into the middle of a list. These
  nodes use `display: contents`. The first visible marker row uses
  `display: list-item` with the original ordinal and gutter. The virtual
  document reserves those columns for wrapping, selection and link hits.
  The HTML parser scopes implied `li` end tags to the nearest list.
- Markdown task markers and HTML checkbox inputs carry their checked state
  through wrapping and mount as disabled `input type="checkbox"` elements.
  This mirrors `marked`'s `Renderer.checkbox` and the input handling in
  `markdownRenderer.ts`. The UI's default glyph supplies the cell width and
  plain-text projection. Literal brackets in text and code stay unchanged.
- Raw HTML is rendered from the sanitized tag set instead of dropped. The
  renderer parses each `.html` fragment with the terminal `html.zig` parser and
  maps VS Code's `basicMarkupHtmlTags` list (plus checkbox `input`s) onto its
  DOM projection. Inline elements retain their text attributes: `b`/`strong` bold,
  `i`/`em`/`cite`/`dfn`/`var` italic, `code`/`samp`/`tt` the inline-code color,
  `kbd` the `keybindingLabel` background/foreground with one cell of padding,
  `mark` the browser yellow, `del`/`s`/`strike` strikethrough, `ins`/`u`
  underline, `small` dim, `q` typographic quotes, `a href` the Markdown link
  style and destination metadata, `img` the image/alt path, `br` a row break,
  and `ruby` its base text. Block tags reuse the
  existing layout primitives: `p`/`div`/semantic containers as paragraphs,
  `h1`–`h6` headings with the `id` anchor, `hr`, `blockquote`, `pre`,
  `ul`/`ol`/`li`, `dl`/`dt`/`dd`, `details`/`summary`, and
  `table` with `thead`/leading-`th` header detection and cell alignment. Unknown
  tags keep their children; `script`, `style`, `template`, `noscript`, `iframe`,
  `object`, `embed`, `svg` and `math` are dropped with their content.
  The hover mirrors `domSanitize.ts`/`markdownRenderer.ts`: a `style` attribute
  is honored only on `span`, and only for `color`/`background-color` (hex or
  `var(--vscode-*)`); the theme resolver supplies the variable values. The
  preview also applies `color`, `background-color`, `font-weight`,
  `font-style`, `text-decoration`, `text-align`, `display:none` and
  `white-space: pre` from `style`, plus the `align` and `bgcolor` attributes.
  There is no CSS engine, no `<style>` application, no inline padding/border
  boxes (kbd uses spaces and a background cell), no `colspan`/`rowspan`, no
  baseline shift for `sub`/`sup`, and a container that spans Markdown blocks
  carries only its alignment, color and row background.

### Markdown preview

The preview view and renderer worker are owned by `src/extensions/markdown-language-features/src/preview/`. The host provides the terminal surface and image capabilities.

- `Markdown: Open Preview to the Side` (`Ctrl-K V`) and the `◫⌕` title
  action open a focused `Preview <filename>` tab in the neighboring editor
  group. The workbench reuses that group and its ordinary draggable divider.
  An unlocked preview follows the active Markdown file. `Markdown: Show Source`
  returns to the source group, and either tab can be closed independently.
- `Markdown: Toggle Preview` (`Ctrl-Shift-V`), `Open as Preview` and
  `Reopen as source file` use `reopenActiveEditorWith`. The editor command
  expands a selected target to the selected tabs in its group. The resolver
  invokes the preview manager’s text provider on the existing input. This
  keeps edits, selection and undo history on the same working copy. Dynamic
  previews use a separate panel input. `Markdown: Refresh Preview` refreshes
  the rendered content. Preview settings follow the source file’s workspace
  folder when the panel switches documents. Configuration events update
  open previews through the same resource lookup.
- The preview shares the terminal Markdown renderer and keeps VS Code's
  bidirectional scroll sync: `markdown.preview.scrollPreviewWithEditor`
  (editor to preview) and `markdown.preview.scrollEditorWithPreview` (preview
  wheel to editor) default to true. `markdown.preview.markEditorSelection`
  marks the cursor's block, and `markdown.preview.breaks` renders source soft
  breaks as rows. Timers use the same 300 ms refresh debounce, 50 ms throttles,
  and 50/200 ms scroll-suppression windows as `preview.ts`/`scroll-sync.ts`.
- Disclosures start in the state given by the HTML `open` attribute. A click on
  the first summary toggles the section. Links and selection drags keep their
  own actions. The preview follows `preview-src/index.ts` and `scroll-sync.ts`
  by retaining open state across refreshes and omitting hidden children from
  source synchronization. The terminal matches summaries in document order by
  label and respects changes to the authored `open` attribute. It rebuilds
  visible rows, link hits, image placements and the source map on a toggle.
- Read-only text selection is owned by the UI library. The virtualized preview
  supplies its document-row source and viewport to `ui.text_selection.Projection`. Mouse drag
  selects rendered text, not Markdown markup; Ctrl+C writes the selected
  text through `IClipboardService`. Soft wrapping retains its separator so
  copied paragraphs do not acquire viewport-dependent line breaks.
  The standalone Markdown example uses the UI document's retained selection.
  Layout fragments map text columns to screen cells across wraps and inline
  images, so the example can use the same DOM drag and copy actions as other
  selectable text.
  A double-click selects a word and detail >= 3 selects a paragraph, following
  Chrome/WebKit granularity. `markdown.preview.doubleClickToSwitchToEditor`
  keeps its upstream meaning: when enabled, the word is selected on the press
  and the completed double-click switches to the source editor; when disabled,
  the word selection remains. Link and double-click source navigation occur
  only for completed clicks, not selection drags.
- Preview links use the rendered text or image as the click target. Local
  links resolve against the preview document through the native Markdown
  language client, including workspace-relative paths, extensionless Markdown
  files and heading fragments. A dynamic preview retargets its panel, and a
  static preview opens the Markdown custom editor in its group.
  `markdown.preview.openMarkdownLinks` selects preview or source navigation.
  Folder targets use Reveal in Explorer. Web links use the desktop opener.
- Markdown preview enables the ported webview find widget
  (`WebviewFindWidget`/`SimpleFindWidget`, `webviewFindWidget*` context keys
  and the `editor.action.webvieweditor.{showFind,hideFind,findNext,findPrevious}`
  commands). `Ctrl-F` focuses the overlay input, typing searches rendered rows
  after the upstream 200 ms webview find delay, `Enter`/`Shift-Enter` and the
  arrow controls move between matches, and `Escape` hides the widget and keeps
  the current match selected. Matches highlight with
  `editor.findMatchBackground`/`editor.findMatchHighlightBackground` (and the
  optional foreground colors). A soft-wrapped paragraph is searched as one
  logical line. Source edits stop the active search while leaving the widget
  open, matching webview HTML changes calling `stopFind(false)`. Terminal
  adaptations: the overlay is a one-row cell bar using `ui.InputBox` and
  up/down/close controls instead of Codicon buttons, the sash resizes in cells,
  and browser IME composition, find history, common `Aa`/`ab`/`.*` toggles and
  result counts are not rendered (the webview widget disables the toggles and
  count upstream).
- Focused previews accept Vim-style navigation: `j`/`k` scroll one rendered
  row, `Ctrl-D`/`Ctrl-U` scroll half a viewport and `/` opens the find widget.
  These are a terminal product addition, not upstream webview behavior, and
  are always available like the Vim list bindings; while the find input has
  focus the keys edit the query instead.
- Headings get GitHub-style anchors; raw HTML headings use their explicit
  `id`. Clicking a local `#fragment` scrolls directly to the heading. The
  rendered block model carries source line ranges for scroll synchronization,
  including multi-line code blocks and HTML blocks.
- Raw HTML blocks keep the preview's contract: their lines carry source line
  ranges and block ids, `Line.text_align`/`Line.background` reach the row
  nodes, HTML tables join `Content.tables` and re-lay at the pane width, and
  HTML and Markdown images participate in the same inline layout.
- Images use the image preview's kitty Unicode placeholders. PNG is sent unchanged and
  JPEG/GIF/BMP/ICO/TIFF are decoded by the pinned ImageMagick MagickWand static
  build. The extension editor follows the browser's `openMarkdown` flow.
  The terminal UI takes the webview's place for image playback. Only GIFs
  with visible placeholder cells advance. The window schedules each frame
  using the GIF delay. MagickWand composites one scene at a time and kitty
  updates replace pixels in the same terminal canvas. This avoids Ghostty
  evicting earlier images when a README has several long animations.
  The loader retains the compressed source and root for replay. Synchronous
  callers without a window scheduler and terminals without frame editing
  display the root.
  LunaSVG rasterizes static SVG to PNG.
  The decode and load pipeline
  lives in the standalone `ui` package (`ui/src/image/decode.zig` and
  `ui/src/image/loader.zig`), so the preview follows the browser split: the
  preview only sets `img` sources and reserves rows. `ui` resolves the source
  (file, `data:` or `http(s)`), reads/fetches and decodes it on the window
  `ui.WorkerIo` (blocking I/O goes to the worker, the completion resumes on the
  window thread), caches it per document and uploads it lazily at paint. Remote
  responses additionally pass through a runtime-shared HTTP response cache in
  `ui/src/net/http_cache.zig`, whose freshness/validation/store policy is ported
  from WebKit's `CacheValidation`/`NetworkCache` (private in-memory LRU, no disk
  tier); the host fetch now returns status and headers so the workbench request
  service can stay the transport. A
  missing, failed or undecodable image (for example WebP or AVIF) keeps
  its alt text, as does any image when the terminal has no placeholder support.
  Remote images use the ported request service as the host fetch (30 s
  deadline, proxy settings, 32 MiB body cap) and are fetched only for sources a
  visible row needs. On load, `markdownPreviewDocument.zig` lays out text
  and images together with `ui.text_layout.layoutRun`. Each image is an
  atomic inline with its baseline at its bottom edge. All rows of a tall
  image belong to the same source block for scroll sync. HTML pixel
  dimensions apply per occurrence. The terminal rounds to whole cells and
  positions the visible `img` over its measured rectangle for clipping.
- Mermaid fences are rendered by the external `merman-cli`, a direct native
  process with no browser or Node host. The renderer tries PNG
  (`--theme dark|default`, transparent background) when the terminal supports
  image placeholders, then Unicode and ASCII when it does not. The PNG becomes
  a `data:image/png` source on a document-mode span, so it uses the same
  inline layout and alt-text fallback as Markdown images. Results are cached
  by fence source; a document version, image-mode, or theme change invalidates
  them. `MINECODE_MERMAN_CLI`, the app sibling (`lib/minecode/merman-cli`), and
  PATH are probed in that order. A missing renderer or unparseable diagram
  keeps the source fence. Static SVG rendering does not execute the upstream
  Mermaid preview script or provide a webview.
- Terminal substitutions: the preview is a fixed 50/50 side pane rather than a
  webview; there is no HTML/CSS/script execution, external link opening,
  security selector, preview lock, in-place preview (`markdown.showPreview`),
  or `markdown.styles`/font/line-height setting. External links are not
  clickable and the `Ctrl-K V` chord is not bound (the command palette is
  available instead). Preview visibility and scroll are not serialized in
  sessions.

### Image preview

The image preview pane and its terminal image handle are owned by `src/vs/workbench/contrib/mediaPreview/browser/`.

- Opening a file that matches the image preview pattern
  (`*.{jpg,jpe,jpeg,png,bmp,gif,ico,webp,avif,svg}`) creates a read-only image
  tab. Already-open images are reused and image tabs restore from `--session`.
  The PNG-only build continues to open SVG as text. The image preview editor is
  registered with the editor resolver as a built-in editor (`Image Preview`),
  so the breadcrumbs editor-type dropdown, `workbench.editorAssociations` and
  Set Default switch between **Text Editor** and **Image Preview** in place.
- LunaSVG renders static SVG once at its intrinsic size, using the viewBox
  when available. The terminal scales that PNG on zoom. SVG text uses system
  fonts. External image references, scripts, filters and animations are
  unavailable. For SVG files, the **Reopen as Source Text**
  (`imagePreview.reopenAsText`, `go-to-file` title action) and **Reopen as
  Image Preview** (`imagePreview.reopenAsPreview`, `preview` title action)
  commands replace the active or selected tab through
  `reopenActiveEditorWith`. They are gated by `activeEditor`/
  `resourceExtname` (`.svg`) and can be hidden through
  `hasCustomImagePreview`. The terminal-specific **Image Preview: Open in Text
  Editor** command remains for the unsupported-terminal message button.
- Images render with the kitty graphics protocol's Unicode placeholders
  (`U+10EEEE` plus row/column diacritics; the 24-bit image id is the cell
  foreground). The terminal is probed once at startup; kitty and Ghostty are
  recognized, using the 0.50+ feature query when available. Terminals without
  placeholder support keep a message and an **Open in Text Editor** button.
- PNG is transmitted as-is. JPEG, GIF, BMP, ICO and TIFF are decoded by the
  pinned ImageMagick 7 MagickWand static build (Q8, HDRI disabled, with
  pinned libjpeg-turbo, libpng, zlib and libtiff) and re-encoded as PNG. The
  media-preview decoder uses the first image in GIF, ICO and TIFF files
  (animated GIF playback applies to the DOM `<img>`/Markdown preview path).
  WebP and AVIF report an unsupported format, LFS pointer files report the
  upstream message, and remote/`data:` resources are not fetched. Local image
  reads and decodes run on the async Io; the loading placeholder is replaced on
  the completion tick.
- After the focus-only click, each click zooms in. Alt on macOS or Ctrl
  elsewhere at press time reverses that step. Ctrl+wheel and macOS
  Alt+wheel change the scale by 7.5% per event. A plain wheel scrolls.
  `+`/`=`/`-`/`0` and
  arrows/PageUp/PageDown/Home/End are TUI-specific keyboard alternatives. The
  command palette exposes **Zoom In**, **Zoom Out**, **Select Zoom Level** and
  **Open in Text Editor**, and the status bar shows the zoom label, image
  dimensions and file size.
- Image files reload when they change on disk, keeping the current zoom and
  scroll. The current view state is not persisted across sessions. Opening a
  binary image in the text editor replaces invalid UTF-8 sequences with
  U+FFFD, so it cannot break the text model.
- Omitted or unsupported: clipboard image copy, image context menus, native
  touch gestures, browser scrollbars and pixelated rendering, animated GIF
  playback in the image preview, remote/video/audio previews, image diffs,
  WebP/AVIF rendering, images over 32 MiB or
  16 megapixels, and placements wider/taller than the 297-entry placeholder
  table. The terminal position lookup expects truecolor.

## TUI editor

- The app edits through `TextModel` (not `PieceTreeTextBuffer` directly) and uses
  the ported wrapping stack.
- Text soft-wraps at the terminal width by default. `editor.wordWrap` is
  honored (`off`/`on`/`wordWrapColumn`/`bounded`, with `editor.wordWrapColumn`
  and `editor.wrappingIndent`); `off` disables wrapping and long lines scroll
  horizontally through the UI library's `ScrollView`. **View: Toggle Word Wrap**
  (`editor.action.toggleWordWrap`, `Alt+Z`) is ported in
  `src/vs/workbench/contrib/codeEditor/browser/toggleWordWrap.zig` with
  per-model transient state on `ICodeEditorService`, `wordWrapOverride1`/`2`
  precedence, split-editor and side-by-side diff synchronization
  (`ToggleWordWrapController`, `DiffToggleWordWrapController`), live
  `canToggleWordWrap`/`editorWordWrap` context keys
  (`EditorWordWrapContextKeyTracker`), and `EditorTitle`/`MenubarViewMenu`
  registrations. Horizontal wheel or
  Shift+wheel scrolls, `scrollLeft`/`scrollRight` are bindable command ids, and
  the caret/reveal paths keep the cursor visible. Wrapped continuation lines
  are indented (`WrappingIndent.Same`) and marked with an arrow in the gutter. The generic
  `ui` text engine (UAX #14, `white-space`, line fragments) wraps widget and
  prose text; editor line boxes stay `pre` so the view-model wrapping is not
  applied twice.
- `q` is ordinary text. The **Quit Minecode** palette command (`workbench.action.quit`, default `Alt-Q`) opens the save confirmation for unsaved tabs. Save with `Ctrl-S`; undo/redo with `Ctrl-Z`/`Ctrl-Y`.
- Navigation: arrows, `Shift`+arrows for selection, `Ctrl`+left/right for words,
  `Home`/`End`, `Ctrl`+`Home`/`End` for buffer edges, `PageUp`/`PageDown`.
- Mouse: left-click places the caret, `Shift`-click extends, drag selects, and
  the wheel scrolls three view lines (the caret stays put until it moves).
  Resting the pointer on a word opens a hover after 300 ms (see the hover
  contribution below); moving over the gutter or status row closes it.
- Find, bracket, word and hover highlights are stored as `TextModel`
  decorations with upstream class names (`findMatch`, `currentFindMatch`,
  `bracket-match`, `wordHighlight*`, `hoverHighlight`) and overview-ruler
  colors/lanes. In the app, find/word/hover contributions receive a
  `View.ModelDecorationSink` that writes the `TextModel` directly; the bracket
  pass writes model decorations from the view. The view reads inline
  decorations through `getLineDecorations` and overview markers through
  `getOverviewRulerDecorations`, so edits track the ranges and all highlights
  share one z-order. The `View.set*` setters remain as test/compatibility
  wrappers.
- Find highlights paint `editor.findMatchBackground` /
  `editor.findMatchHighlightBackground` and apply
  `editor.findMatchForeground` / `editor.findMatchHighlightForeground` only
  when the theme defines those optional ids, so matched text keeps its token
  foreground by default as in VS Code. The current-match border is drawn as an
  underline in `editor.findMatchBorder` when the theme defines it (terminal
  cell substitution for the browser's 2 px border).
- Rainbow bracket colorization is on by default: matching `{ }`, `[ ]` and
  `( )` pairs are painted by nesting level with the theme's
  `editorBracketHighlight.foreground1..6` colors, and an unmatched closing
  bracket is red. `editor.bracketPairColorization.enabled` turns it off.
- Indentation and bracket guides: the ported `IndentGuidesOverlay`
  (`browser/viewParts/indentGuides/indentGuides.zig`) runs upstream's
  `prepareRender`/event lifecycle against the view model and asks for one line
  past the viewport, so a bracket pair closing just below it still reaches the
  last visible line. The terminal compositor maps its guide classes to colors
  and paints a dim `│` at each indentation column of a line's leading
  whitespace, using the ported `common/model/guidesTextModelPart.zig` rules.
  Blank lines inherit the guide count from the surrounding content. Indentation
  guides cycle the
  `editorIndentGuide.background1..6` / `activeBackground1..6` pools (the
  deprecated unnumbered ids supply level 1); the default themes only define
  level 1, so indentation guides are a single gray, matching upstream.
  Vertical bracket-pair guides are computed from the existing bracket-pairs
  model and colored by nesting level: inactive guides use
  `editorBracketPairGuide.background1..6` or the same-level bracket-highlight
  color at 30% opacity, and the active pair uses
  `activeBackground1..6` or the full bracket-highlight color. That is why
  bracket guides are rainbow-tinted while indentation guides are not.
  Upstream's default `editor.guides.bracketPairs = false` is unchanged;
  the Settings UI exposes `true`, `active` and `false`. Horizontal
  segments remain unpainted in the terminal and their setting is not
  advertised. Other unregistered options with no terminal effect include
  variable line heights, rounded selection corners and the shared macOS find
  clipboard. Internal editor options without an upstream public schema are
  kept private. The terminal-specific effective defaults remain soft wrap on
  and no extra horizontal scroll columns. The
  indentation scope around the caret and the bracket pair containing the caret
  are highlighted. Guides are only painted over leading whitespace or blank
  cells, so a guide never replaces a text glyph. A selected space marker `·` or
  a one-cell tab arrow shares the guide's cell, but the guide paints over it so
  the indentation line stays visible; a wider tab keeps the guide and repeats
  `→` in the next padding cell so the tab stays visible too. Horizontal guide
  segments are not painted. Flow uses the same solid `│` glyph for its indent
  whitespace mode.
- Scrollbar and overview ruler: the scrollbar is right-aligned and 1.5 cells
  wide: the right half of the first reserved cell plus the whole second cell.
  It uses foreground block glyphs, so it carries no background run at the
  terminal edge. Three half-cell marker lanes occupy that width: find matches
  use the left lane (right half of the first cell), word occurrences the
  center lane (left half of the second cell), bracket matches the right lane
  (right half of the second cell), and the current find match and cursors use
  the full 1.5-cell width. Every row is split into an upper and a lower half
  for the overview ruler, so a marker edge can land on either half: the
  horizontal axis uses the left and right half blocks (`▌`/`▐`) and the
  vertical axis uses the upper and lower half blocks (`▀`/`▄`). A marker is
  drawn with its lane's half block on full rows or a quadrant on a half row
  (`▘`/`▖` for the center lane, `▝`/`▗` for the left and right lanes). A marker
  that would shrink below a cell is one half-cell tall, so a single-line word
  occurrence in a long document is one quadrant instead of a full-height
  block. The
  cursor tick is one half-cell tall at its projected
  position, closer to the browser's two-pixel cursor line. The thumb is also
  1.5 cells wide and covers the markers on its rows. Its top and bottom edges
  are quantized to half cells:
  `▝▀` on an upper edge, `▗▄` on a lower edge, and `▐█` on a full row, using the
  exact (fractional) slider position and size from `ScrollbarState`, so the
  thumb can end on a half cell and still reaches the end of the track. Because
  a terminal has one row per cell, a row can represent many document lines:
  markers are quantized to half rows and collisions use the upstream z-order
  (current find over find over bracket/word, cursors last). A row shares one
  foreground color, so a marker is hidden on the cells the thumb covers.
  Clicking the track jumps the viewport and dragging the thumb scrolls; the
  thumb hit box covers every row its painted half-cell edge touches, and the
  caret does not move. Cells have no alpha, so the upstream translucent colors
  are composited over the dark background. The horizontal scrollbar
  follows VS Code's `HorizontalScrollbar` and `ScrollbarState`, using the editor's measured
  scroll width and scroll-left offset. The terminal reserves one bottom row
  when content overflows (rather than overlaying a translucent slider on
  text); its track spans the text viewport, excluding gutter and ruler. Track
  clicks, page scrolling and thumb drags change `ViewLayout` without moving
  the caret. No minimap, pixel lanes, scrollbar arrows or smooth scrolling.
- Editing: `Enter`, `Tab`/`Shift-Tab`, `Backspace`, `Delete`, bracketed paste.
- `Ctrl-Insert` copies the editor selection. `Ctrl-V` and `Shift-Insert`
  pass the copied text through the same paste providers and default text
  insertion as bracketed paste.
- `Ctrl-A` selects all; `Escape` clears the selection.
- Smart select: `Shift-Alt-Right` expands and `Shift-Alt-Left` shrinks every
  selection through the subword, word, bracket, line and document ranges. The
  controller caches ranges per selection and invalidates them when the
  selections or model version change.
- In-place replace: `Alt-.` and `Alt-,` replace the value under the primary
  caret with the next/previous value in its value set (numbers, `true`/`false`
  and the access-modifier sets). The replaced range is underlined for 350 ms.
  Terminals cannot encode the upstream `Ctrl-Shift-Period`/`Ctrl-Shift-Comma`
  chords, so the TUI uses the Alt keys; the action metadata keeps the upstream
  keybindings.
- Line operations: `Alt-Up`/`Alt-Down` move the current line or selection,
  `Shift-Alt-Up`/`Shift-Alt-Down` copy it, and `Ctrl-L` expands the selection
  line by line.
- Comments: `Ctrl-/` toggles line comments and `Alt-/` toggles block comments
  for the languages the TUI recognizes. Unsupported languages report a status
  message.
- Bracket matching: `Ctrl-\` jumps to the matching/enclosing/next bracket,
  `Alt-B` selects to the bracket pair, and `Alt-Shift-B` removes the bracket
  pair around the cursor. While the cursor is on a bracket, that bracket and
  its match are highlighted (including across lines); the highlight disappears
  while a widget such as the find bar has focus. Typing or moving the cursor
  updates it immediately.
- Occurrences: the word under the caret (or a selection that stays inside one
  word) highlights every whole-word occurrence in the file. `Alt-N` and
  `Alt-Shift-N` jump to the next/previous occurrence. Highlights stop on edits,
  on a multi-line selection and while a widget has the keyboard; they return
  after the next cursor move.
- Bracket completion: typing an opening bracket inserts its closing bracket and
  places the cursor between them. Typing an existing closing bracket moves
  over it, and Backspace removes an auto-inserted pair.
- Indentation: `Tab`/`Shift-Tab` indent or outdent the selected lines;
  `Ctrl-]` indents lines; `Alt-R` reindents the selected line block and
  `Alt-Shift-R` reindents the whole buffer. `Enter` goes through the ported
  `autoIndent` path for languages whose upstream language configuration defines
  `indentationRules` (JSON/JSONC, JavaScript/TypeScript, C/C++, Java, Rust, Go,
  CSS/SCSS, HTML and YAML). Braces and brackets inside strings are ignored for
  JSON, and typing a matching closing bracket outdents the line. Languages
  without a ported upstream configuration (for example Zig) keep the caret's
  current indentation.
- Folding: the gutter reserves a control cell when `editor.folding` is on and
  `showFoldingControls` is not `never`; it shows `▾` for an expanded region and
  `▸` when collapsed. The default `mouseover` mode keeps expanded controls
  hidden until the pointer is over the gutter (`always` keeps them visible,
  `never` drops the cell), ported from `folding.css` through the paint-only
  hover style; clicking the cell toggles the region on that line. `Ctrl-Shift-[` /
  `Ctrl-Shift-]` fold/unfold at the caret, `Ctrl-K Ctrl-L` toggles,
  `Ctrl-K Ctrl-0` folds all and `Ctrl-K Ctrl-J` unfolds all. Collapsed regions
  hide their model lines and end the first visible line with `…`.
- Line heights: every terminal row is one cell high. The ported
  `LineHeightsManager` and custom-line-height data types are exercised by
  tests, and `editor.allowVariableLineHeights` is read into the computed
  options, but no terminal paint path can render variable row heights. This is
  a documented cell-grid limitation, not an unported controller path.
- Sticky scroll: enclosing outline scopes stay pinned in the first rows of the
  editor, above the text and below later overlays such as the find widget. Up
  to `min(25% of the visible text rows, editor.stickyScroll.maxLineCount)` rows
  are shown. The widget is a top-left overlay, so it covers the rows rather
  than shrinking the viewport; line heights are one cell. `defaultModel` uses
  document symbols first and falls back to indentation folding; the syntax
  folding provider is not ported. Clicking a sticky row moves the caret to its
  scope line, Shift-click reveals the line after the scope, and `▸`/`▾` toggles
  that folding region. The rendered row owns its index and handles the
  completed click, not mouse-down. Navigation emits a `ViewRevealRangeRequest`
  before setting the selection, using the upstream `ViewLines` surrounding-line
  padding so the destination is not covered by a parent sticky header.
  Editor geometry changes preserve the model position at the viewport start;
  unchanged layouts do not reveal an off-screen caret. Text clicks retain the
  hit-tested view position across wrapped-line boundaries so the normal cursor
  reveal does not scroll to the next row. Smooth reveal is immediate in cells;
  horizontal reveal is deferred until the target view lines render and uses
  the terminal cell mapping and upstream minimum-scroll policy. Sticky rows
  retain their overlay nodes and are invalidated through view events. Mouse
  navigation uses ViewController for click counts, word/line/document
  selection, and multicursor behavior. Remaining portable gaps are listed in
  the [view audit](view-audit.md). `editor.action.toggleStickyScroll` and
  `editor.action.focusStickyScroll` are in the command palette; while focused,
  Up/Down select a row, Enter goes to it and Escape returns to the editor.
  The toggle is session-only because the TUI has no settings-write service.
  Model providers run synchronously on the UI thread; the 300 ms debounce
  coalesces edits but does not cancel an in-flight provider call.
  Terminal limits: no CSS border/shadow, no sub-row/partial scrolling (the
  header is not duplicated while its line is still the first visible row).
  Remaining portable gaps include the sticky context menu, definition-link
  gesture and syntax folding provider; see the audit for details. `stickyScroll.scrollWithEditor` follows the editor's
  horizontal offset.
- Multi-cursor: `Ctrl-Alt-Up`/`Ctrl-Alt-Down` add a cursor above/below,
  `Ctrl-D` adds the next occurrence of the selection, and `Alt-D` selects all
  occurrences. `Escape` removes secondary cursors before clearing a selection.
- Status messages clear on the next key press.
- Syntax colors come from the `TextModel` tokenization stack.

## Editor contributions

The [ownership audit](editor-contribution-ownership.md) maps the pinned
registrations to editor, model, view and action lifetimes and records gaps.
The code editor collects descriptors before eager construction. It retains
contributions across model changes and stores each contribution's view state
under its own ID. View changes attach and detach native resources while the
editor retains its controllers. The snippet controller requests suggestions
when a choice becomes active. The terminal delivers the choice through the
window queue and uses the options directly in the suggest model. Code actions resolve the lightbulb and inline message
independently through lazy editor registrations. Each editor owns its pending
link requests. The tab-size action owns its picker and updates the captured
model if it is still live when the user chooses a size.

All 48 per-editor contribution IDs from the pinned subtree now have owners.
The language feature service exposes document colors and linked editing
ranges. MainThreadLanguageFeatures converts provider ranges at the UTF-16
boundary. A window-scoped default color provider handles documents for
which no extension returned an array. ColorDetector tracks every range and
limits injected color swatches separately. The standalone and hover widgets
share ColorPickerModel, presentation selection and the edit path. Linked
editing tracks the range under the cursor first, updates the remaining
ranges and keeps those edits in the original undo group. Both contributions
use the shared language feature debounce service. When executeEdits has no
explicit cursor result, a single terminal view tracks its selection for
the duration of the edits. Shared views already track their selections.
This preserves cursor positions as edits in earlier ranges shift the text.

The Unicode detector switches to visible lines for large models and uses
the language token types to honor comment and string settings. The section
header detector checks tokens before publishing minimap header decorations.
Unicode defaults currently use the workbench's trusted workspace and
English UI defaults. The native configuration maps both locale placeholders
to English. Explicit allowed locales and character exclusions are honored.
The native view has no raster minimap yet. The unusual terminator prompt
keeps the ignore decision for the URI in the window's editor service.
Model changes cancel pending requests and release old model decorations.
The terminal supplies a frame deadline for middle scrolling, fixed cells
for drag targets and picker controls, and overlays for placeholder text,
the EditorContent toolbar and the Unicode warning banner.

The clipboard adapter forwards copy, cut, paste and drop events to the editor.
The editor emits `onDidPaste` after insertion with the pasted range and language.
FormatOnPaste and AutoIndentOnPaste subscribe independently. Their options
default to off. The terminal can finish attaching the model and applying
settings before the first interaction. Both contributions check the current
model and settings when created so the first paste uses those settings.
Range formatting uses the editor's cancellable formatter path.
Indentation uses the language rules and a virtual first line to compute the
offset for subsequent lines. A single command groups the indentation edits.

SelectionHighlighter and MarkerSelectionStatus track the current model and
selection independently. EditorDecorationsCollection replaces only its own
model decoration IDs. Shared models also contain native model-wide decoration
groups, so the terminal adapter distinguishes editor-scoped options when
filtering by owner for view lines and the overview ruler.
Only embedded editors bind `inReferenceSearchEditor`.
The references widget uses an embedded editor whose model is swapped to each
resolved reference document (including cross-file previews and the
no-preview placeholder) and renders the grouped reference tree beside it. The
link gesture uses the definition action and highlights
provider origin ranges. A rich definition hover and scrollbar context menu
remain unported. The editor context menu and Shift+F10 use the menu registry.

InlineCompletionsController owns the editor event listeners, request deadlines,
version and position checks and ghost-text actions. The extension-host adapter
connects the active editor to RPC and releases provider lists. Background
editors retain their controllers, with pending edits canceled on focus loss.
The controller checks text focus before scheduling or delivering an
automatic request. An explicit command can still target a writable
editor while Quick Input has focus. The extension host supplies configuration and
providers without consulting the desktop's active part. The upstream
suggestion menu and its focus exceptions remain unported.
The editor contribution registers trigger, accept, jump and hide actions.
The terminal uses window context keys for the active editor. The controller
sets visibility, indentation and edit position and clears them on dismissal
or detachment. Tab can jump before accepting a distant edit. A pending
provider request can still be canceled with Escape before a suggestion appears.
Full inline suggestion cycling, partial acceptance and the upstream observable
model graph remain separate porting work.

The missing-command audit is tracked in [missing-commands.md](missing-commands.md).
The registered core commands share the editor service target resolution with
contributions. Argument-bearing cursor/scroll/reveal handlers are owned by
`editor/browser/coreCommands.zig` and reused by the extension-host adapter.
The word and word-part contributions execute model `ICommand` batches through
the editor command boundary rather than adding a separate edit pipeline.
Folding changes update the hidden-range model through the FoldingModel change
listener before the editor applies its view mapping. The configuration-backed
rendering and layout actions update existing configuration keys and rely on
the existing change event to update the view; they do not directly mutate DOM
or terminal cells. Palette visibility follows upstream F1 registrations:
navigation helpers and menu-only settings remain registered commands without
a palette item.


- `src/vs/editor/contrib/linesOperations` ports `CopyLinesCommand`,
  `MoveLinesCommand`, and `SortLinesCommand`, plus command-producing helpers for
  duplicate selection and trailing-whitespace trimming.
- `src/vs/editor/contrib/comment` ports `LineCommentCommand` and
  `BlockCommentCommand`. Comment rules for the TUI's languages live in
  `src/vs/workbench/services/language/common/bundledLanguages.zig`.
- `src/vs/editor/contrib/suggest` ports automatic completions: a 10 ms
  quick-suggest deadline, provider trigger characters, optional explicit `Ctrl-Space`,
  fuzzy filtering/ranking, a windowed ListWidget with keyboard/mouse
  selection, commit characters, additional text edits, multi-cursor
  acceptance and deferred provider requests. Trigger characters such as
  `.` can start a request with an empty word. The model refilters the
  active list and reapplies the configured selection strategy on typing.
  The popup owns its list for the lifetime of its mounted element. Hiding
  the popup clears the rows with a splice. Disposing the list releases
  the templates and detaches its DOM node. The suggestion session owns
  provider results so the extension host can resolve a focused item by
  its cached list and item IDs. Changing focus
  cancels pending resolution. `ItemRenderer` shows the signature inline
  and the details overlay displays the type and rendered documentation.
  `SuggestWidgetStatus` uses a scoped menu when enabled. The default
  `insert` mode and alternative `replace` mode both overwrite the typed
  prefix. The edit uses the provider's original start and the selected
  suffix length as the caret advances. The details overlay uses cell
  geometry. Drag resizing and custom file and color previews remain open.
  Ranking still uses the terminal's fuzzy scorer, and the non-default
  recent-selection strategies share an in-memory per-language history.

  Snippet items use the upstream-shaped `snippetParser`/`snippetSession` port: the full marker AST
  (text, placeholders, choices, variables/defaults, escaped characters, nested
  placeholders, regex transforms with options, format conditionals and case
  shorthands), `OneSnippet` placeholder decorations and groups, transform
  re-runs when leaving a placeholder, nested snippet merge, choice completion
  through the suggest widget, per-edit snippet templates, multi-cursor
  snippets, and model/file/time/workspace/comment/random/selection/clipboard
  variable resolvers. Overtyping capture is ported and wired through the app.
  Remaining host limits: the terminal has no clipboard service (clipboard text
  is supplied by the caller), workspace variables use the edited file's parent
  directory, time variables use UTC, Unicode case mapping is ASCII-only, and
  Tab/Shift-Tab now move through snippet placeholders and Escape cancels the
  session; `SnippetController2`'s remaining actions/context keys/undo-stop
  options and the full upstream snippet-session test suite are not ported.
  The default provider suggests document words; language providers use the
  same `CompletionItemProvider` interface.
- `src/vs/editor/contrib/inlineCompletions/browser/ghostText.zig` is the
  terminal content widget for inline completions and inline edits. Ordinary
  completions are anchored at the cursor and show the inserted text with
  struck-through replaced text; inline edits are anchored at their target
  range, compute the inserted/removed diff, and can sit away from the cursor.
  The providers are registered in the portable
  `LanguageFeaturesService.inline_completions_provider` (contract in
  `src/vs/editor/common/languages/inlineCompletions.zig`).
  The editor-owned InlineCompletionsController schedules suggestions after
  typing and paste, debounces requests for 200 ms and checks visibility.
  It requests next edits after a cursor move. The workbench transport
  walks providers in registry order, exchanges RPC messages and forwards
  shown/rejection feedback. Tab accepts a suggestion under the cursor, jumps
  to an inline edit elsewhere (a second Tab accepts it), and Escape rejects
  it; acceptance runs the provider command and the normal undo stack.
  `host/copilot-inline/extension.cjs` requests
  `textDocument/copilotInlineEdit` for next edits and forwards
  `didShowInlineEdit` / rejection telemetry. The controller uses the
  existing ghost-text view. Multi-item cycling, partial word or line acceptance,
  collapsed and side-by-side inline-edit views, long-distance hints, provider
  configuration UI and full end-of-life telemetry remain unported. The first
  matching provider supplies one visible item. Multi-line previews show their first
  line with a return marker.
- `src/vs/editor/contrib/hover` ports the content-hover contribution end to
  end: anchors and result filtering, the delayed hover operation
  (`hoverOperation.zig`, with dispatcher deadlines), the widget wrapper and
  controller (sticky grace period, hide on scroll/mouse leave/edit, modifier
  modes), the terminal content widget (bordered, sized and clamped to the text
  area, line scrolling with wheel/arrows/PageUp/PageDown/Home/End, click to
  focus, Escape to close), and the markdown participant. The widget body is a
  `ui.ScrollView`, so the scrollbar column is reserved by the UI library:
  `fitWidth` grows the box when there is room and narrows content only at the
  editor edge. Asynchronous providers
  stream partial results and a delayed loading row; superseded requests detach.
  Glyph/line-number hovers use the same base hover widget, lane-aware model
  decorations and timing. Both diff panes have independent hover controllers. Hover contents are
  parsed by the pinned `taggon/markdown-zig` CommonMark + GFM parser (commit
  `85bcc67`, MIT) and rendered to styled cells by
  `markdownTerminalRenderer.zig`; tables, nested/task lists, setext and indented code, autolinks and reference
  links are supported. The marker participant resolves marker decorations
  through `MarkerDecorationsService.getMarker` and renders the severity glyph,
  diagnostic message, and dim `source(code)` line, so hovering a squiggle and
  `gh` both show the error in the popup. The hovered range is painted through
  the same `LineDecoration.filter`/`extractWrapped` path as find and bracket
  highlights (`hoverHighlight`). Language hover contents come only from registered
  language providers; the editor does not synthesize word or tokenizer metadata.
  The public hover execution commands run against either real resource. Each
  eligible rendered part owns its own copy control, revealed on pointer hover
  or focus; copying uses that part's accessible content rather than the whole
  popup or status-bar actions. The terminal reserves two cells for the control
  rather than using a pixel-positioned overlay. Content and glyph hovers
  use the ported `user_select = .text` CSS declaration (terminal default is
  `.none`). The document-owned UI controller handles mouse drag and Ctrl+C,
  copying just that range without including the copy button, verbosity buttons,
  or status actions. Completion documentation and extension-detail Markdown
  use the same UI selection contract. The extension detail header keeps
  upstream's `.header > .details { user-select: text }` split: its name,
  metadata, description and status are retained DOM selectable rows handled by
  the document controller, as are empty-state messages, while the Markdown
  body and additional-details pane keep the virtual projection. Action bar
  wrappers opt out with `user_select = .none` so button labels are never
  copied.
  Horizontal scrolling is replaced by terminal line wrapping. Keyboard `gh` opens the
  hover through `editor.action.showHover`. Hover over the empty area *after* a
  line needs sub-cell horizontal distances, so only a zero-cell distance (the
  first cell past the text) anchors a hover. Mouse leave is inferred from
  motion over the gutter, the status row or another widget; a pointer that
  leaves the terminal window without another event leaves the hover visible
  until the next input.
  A focused hover returns the keyboard to the editor with Tab, and Escape
  closes it.
- Auto-closing brackets are ported from
  `src/vs/editor/common/cursor/cursorTypeEditOperations.ts` into
  `src/vs/editor/common/cursor/autoClosing.zig`. Single-character bracket pairs
  are supported; quotes, comments, multi-character opening pairs, and the
  surrounding-selection path are not ported yet.
- `src/vs/editor/contrib/wordHighlighter` ports the word-occurrence
  contribution, including registered single- and multi-document providers,
  the 50 ms run delay and independent `occurrencesHighlightDelay` rendering
  delay, and resource/language-scoped `occurrencesHighlight` and
  `occurrencesHighlightFromAllProviders`. Ordered first-answer and merged
  asynchronous requests preserve provider priority, cancellation and textual
  fallback; the merge excludes the textual provider when semantic providers
  match. Both real diff sides and other registered editors participate in
  multi-file highlighting. Shared-model decorations remain until the last
  highlighter detaches. The `wordHighlight`/`wordHighlightText`/
  `wordHighlightStrong` ranges follow the model-decoration renderer and
  overview ruler. The public `vscode.executeDocumentHighlights` command and
  extension-host provider bridge use the same request path. Terminal navigation
  additionally uses `Alt-N`/`Alt-Shift-N`. F7/Shift-F7 use the upstream
  `hasWordHighlights` and editor-text-focus context; otherwise diff navigation
  follows the accessible diff viewer binding. Notebook-cell UI, browser-style
  screen-reader announcements, and minimap decorations remain unported. Colors
  are composited from the `editor.wordHighlightBackground`/
  `wordHighlightStrongBackground` theme IDs because cells have no alpha; a
  range that also lies inside a selection is composited over the selection
  background, mirroring the browser's stacked `SelectionsOverlay` and
  `DecorationsOverlay`, and an opaque highlight leaves the selection color in
  place. The selection therefore stays visible under the highlight in both
  cases.
- `src/vs/editor/contrib/bracketMatching` owns the jump, select and remove
  actions. After first render, the controller schedules a 50 ms update on
  cursor, model, language configuration, content and focus changes.
  Changing `editor.matchBrackets` clears the current matches immediately.
  The default `always` finds enclosing pairs as well as adjacent pairs.
  Each editor owns a decoration collection. View lines consume the ranges
  through `LineDecoration.filter` and `extractWrapped`. Enclosing pairs
  omit the overview ruler marker.
- `src/vs/editor/contrib/multicursor` ports cursor insertion above/below,
  cursors at line ends/top/bottom, occurrence search sessions, and
  add/move/select-all occurrence actions. The TUI renders secondary cursors and
  selections. Find-widget option integration, the selection highlighter
  contribution, and its decorations are not ported. Navigation now applies to
  every cursor in the collection.
- `src/vs/editor/contrib/indentation` ports the reindent edit generator,
  indent-utils, tab/space conversion commands, selected-line reindentation,
  detect-indentation, and indentation option changes. The quick-pick actions
  and the auto-indent-on-paste contribution are UI/paste-path specific and not
  ported yet.
- `src/vs/editor/contrib/lineSelection` and
  `src/vs/editor/contrib/insertFinalNewLine` are ported.
- `src/vs/editor/contrib/smartSelect` ports the word and bracket selection-range
  providers, the provider merge/filter/leading-trailing-whitespace logic, the
  selection-range cache and the expand/shrink action metadata. There is no
  generic language-feature registry in this port, so providers are passed
  explicitly and the TUI uses the bracket + word providers; the upstream suite
  is adapted to `TestModel`.
- `src/vs/editor/contrib/inPlaceReplace` ports the `InPlaceReplaceCommand` and
  the controller's value-set lookup. The browser editor-worker service is
  replaced by a direct call to the already-ported `BasicInplaceReplace`; the
  lookup is synchronous, so the upstream async `EditorState` validation is not
  needed. The TUI owns the timed decoration.
- Folding is ported through
  `foldingRanges` (range storage, parent lookup, collapse state, merge/sanitize),
  `indentRangeProvider` (indentation-based folding and marker handling),
  `foldingModel` (region state and collapse transitions),
  `hiddenRangeModel` (hidden-line ranges and selection adjustment), and the
  terminal-facing `folding` controller (range computation, collapse actions,
  gutter state). Range computation is scheduled through upstream's ~200 ms
  `Delayer` debounce on the main-loop tick; fold actions force it immediately.
  `ProjectedViewModelLines.setHiddenAreas` removes collapsed
  lines from the view projection, so view/model conversion, cursor movement,
  selection adjustment, wrapping and the scrollbar all see the folded view.
  The TUI gutter paints `▾`/`▸` in its last cell following the hand-ported
  `folding.css` visibility rules (collapsed controls stay visible, expanded
  ones are revealed while the gutter is hovered in the default `mouseover`
  mode) and handles the click; the editor binds the upstream
  fold/unfold/toggle/fold-all/unfold-all commands and registers them in the
  workbench command palette. Syntax folding providers, fold-imports-by-default,
  folding mementos/view state, manual folding-range actions and the
  goto-parent/previous/next-fold actions are not ported. Fold state survives
  edits on the folded line, but inserting or deleting lines above a collapsed
  region re-expands it because the TUI has no tracked folding decorations.
- Sticky scroll is ported from
  `src/vs/editor/contrib/stickyScroll/browser`: the sticky element/model tree,
  outline and indentation candidate providers, the candidate walker with hidden
  range filtering, the widget state and cell painting (line numbers, syntax
  colors, fold glyphs), and the controller events. `stickyScrollActions.zig`
  keeps the upstream action ids/metadata; the workbench registers the toggle
  and focus commands, and the widget handles the focused-row keys. Not ported:
  the syntax folding provider (no folding-range registry), outline provider-id
  preference, context menus, Ctrl/Cmd-click go-to-definition, browser hover
  definition underlining, embedded-editor peek styling, and CSS border/shadow.
  The model rebuild debounce coalesces upstream's 50 ms provider scheduler and
  300 ms model delayer into one 300 ms terminal scheduler ticked by the app.
- Cursor/editing contributions are ported at the portable command/model layer:
  `anchorSelect` (position anchor state and action metadata), `caretOperations`
  (`MoveCaretCommand` and action metadata), `cursorUndo` (cursor undo/redo
  stack), `wordOperations` (word movement and deletion commands),
  `wordPartOperations` (word-part movement and deletion), `clipboard`
  (in-memory copy metadata and action IDs), and `toggleTabFocusMode` (tab-focus
  state and action metadata). Browser clipboard integration, anchor
  decorations, selection-event wiring for cursor undo, and keybinding
  registration remain TUI/browser-specific and are not ported.
- `src/vs/editor/common/commands/commandRunner.zig` executes a batch of
  `ICommand`s, including multi-selection commands, and maps their resulting
  selections.

## Editor groups, tabs, and sessions

- The window owns one editor pane registry. The Search Editor, terminal,
  image preview, multi-diff, Settings and extension detail contributions
  register their factories against their editor input type IDs. Groups use
  the same registry when splitting and restoring supported inputs. Image
  previews receive the window completion queue for asynchronous opens and use
  synchronous loading on restore. The multi-diff contribution binds its
  restored source after mounting and owns the file-list, control and document
  subscriptions. Each sticky file header occupies one terminal row. The
  workbench supplies the file icon, basename and workspace-relative directory.
  When the file header or one of its controls has focus, the
  terminal fills the header with `list.focusBackground` (falling back to
  `list.inactiveSelectionBackground`) in place of the outline and separator.
  Hovering or focusing the header or editor reveals the file actions.
  Enabled actions use `toolbar.hoverBackground` on the hovered button.
  Git contributes Stage Changes or Unstage Changes to the file toolbar and
  resolves the forwarded URI against both sides of each live group resource.
  The active control is cleared before its virtualized binding detaches.
  The focused inner view supplies the terminal cursor style and receives
  modal input. Inline deletions leave the modified line number blank. Diff
  signs use the normal gutter background unless the theme supplies a
  `diffEditorGutter` color, keeping the sign distinct from its background.
  When a multi-diff pane scrolls out of view, the projected
  lines remove their hidden-area decorations from the shared text model
  before the pane can be reused. Other views retain their own folded ranges.
  Preferences retains its singleton input across pane lifetimes.
  An extension detail pane owns its input. Its label icon comes from the input
  and resolves through the product icon theme. Switching extensions publishes
  the new preview before disposing the old one. The window event fiber waits
  for canceled gallery I/O while other input and frame delivery continue.
  The editor follows upstream's `createEditor`/`render`/`renderNavbar`/
  `onNavbarChange`/`open*` lifecycle on a retained DOM template, with no
  per-frame paint rebuild. The README/changelog body is a Markdown row
  projection like the preview. Fenced code blocks request their TextMate
  grammar on first use, paint `textCodeBlock.background`, and re-parse when the
  grammar loads or the token color map changes. Extension-pack member lists in
  the Details tab are preserved across those re-parses, and their links open
  the member's detail editor. README `http(s):` and `mailto:` links use the
  shared external opener. Header details, status and no-content messages
  use retained DOM text selection; the selectable header lines declare
  `user_select = .text` (the action bar opts out), match upstream's header
  `user-select: text`, and clear the virtual body selection when a header
  gesture starts.
  Images the details webview CSP allows (`https:` and `data:`) share line
  boxes with text and links and are published as ui `img` elements through a pane-owned
  `ui.ImageStore`; the host fetch uses the ported request service with the
  same 30 s deadline, so README screenshots on CDNs render as terminal images.
  Mermaid fences in README and Changelog use the shared `merman-cli` renderer
  and re-parse the body when a diagram completes. This is a product extension
  beyond upstream: the upstream Mermaid extension contributes
  `markdown.previewScripts` to preview webviews, not to the extension detail
  webview.
  Relative or local sources keep their alt text, a failed or
  undecodable source keeps its alt text, and a terminal protocol or cell-size
  change drops the uploads and rebuilds the rows.

- The workbench editor-group model is ported at
  `src/vs/workbench/common/editor/editorGroupModel.zig` with an
  `EditorInput` base at `src/vs/workbench/common/editor/editorInput.zig`:
  ordered editors, MRU order, preview/pinned/sticky/transient state,
  multi-selection, close-next selection, lock, clone, and dirty/label/
  capability/will-dispose re-emission. The upstream `editorGroupModel.test.ts`
  cases for this behavior are ported.
- The editor-groups service and split layout are ported:
  `src/vs/workbench/services/editor/common/editorGroupsService.zig` provides
  group creation/removal, active-group MRU ordering, typed `openEditor`
  resolution with `revealIfOpen`/`revealIfVisible`/`ForceReveal`/`Singleton`,
  and multi-group serialization. The upstream editor-part layers are ported at
  `src/vs/workbench/browser/parts/editor/editorPart.zig` (group registry,
  oriented grid, branch demotion, sash resize), `editorGroupView.zig`
  (model-to-tab mapping, active tab, pane activation) and `editorPanes.zig`
  (active pane, page position, size constraints). Each group has a tab row.
  The host supplies an explicit editor view factory; the editor and diff panes
  depend on the view contract rather than importing `src/tui`.
  The editor part mounts its panes and split dividers in the shared document.
  The UI painter draws cell-edge outlines and sashes without consuming rows
  or columns on terminals with border support.
  Drag selected tabs or the empty background of a tab strip
  to reorder tabs, move or copy editors, split panes, or move, copy or merge
  editor groups. The destination tint and floating drag image work in ordinary
  terminals. Cell-border support adds thin outlines. Drag transfers stay in
  the current workbench window. `Alt-\` splits horizontally, `Alt-Shift-\` vertically,
  `Ctrl-Alt-Left` / `Ctrl-Alt-Right` switch groups, and clicking a group
  activates it. Splitting duplicates the active editor into the new group:
  both panes share the same text model, undo history and dirty/saved state.
  Model edits repaint both panes, including the unfocused one. Each pane
  keeps its own wrapping, cursor/selection, scroll and folding state
  (`EditorDocument` plus one `Editor` per pane). The ported
  `workbench.action.splitEditor` follows
  `workbench.editor.openSideBySideDirection` (right by default, down when set),
  `workbench.action.splitEditorOrthogonal` uses the other axis, and
  `workbench.action.splitEditorLeft`/`Right`/`Up`/`Down` place the copy on the
  requested side. `Ctrl-\` and the `Ctrl-K Ctrl-\` chord are registered
  through the terminal's `CtrlCmd` mapping like upstream; the terminal-only
  `Alt-\` shortcuts remain. A diff/snapshot tab has no safe duplicate yet, so
  splitting one leaves the layout unchanged. Find/hover/word highlights are owned by the shared model,
  so the last command run in either pane is painted in both until P4's
  view-scoped decoration ownership lands. Session restore reopens each
  serialized group from disk, so restored split panes are not re-linked to one
  document until the session format stores the shared input.
- The editor-group command families below are ported with their upstream IDs:
  focus the active/first/last/next/previous/left/right/above/below group, create a new
  empty group left/right/above/below, close the active group (its editors move
  to the most recently active other group), join the active group with its next
  neighbour or all groups, move the active group left/right/up/down, duplicate
  the active group left/right/up/down, move the active editor into the
  previous/next/above/below/left/right/first/last group, and split the active
  editor into those groups. Directional move/copy commands create the target
  group when it does not exist yet, matching `moveCopyEditorsToGroup`. Group
  moves reorder the binary split tree without recreating editors; group copies
  create independent group views whose tabs share the source documents.
  Window-based group commands and `Split Editor in Group` (side-by-side
  `SideBySideEditorInput` in one group) remain unported because the terminal has
  no second window and no side-by-side input model.
- Serialization/restore is ported at the model and TUI boundaries:
  `src/vs/workbench/common/editor/editorFactory.zig` holds the editor
  serializer registry, `EditorGroupModel.serialize`/`deserialize` rebuilds the
  ordered group/MRU/preview/sticky state through registered serializers, and
  `src/vs/workbench/browser/parts/editor/editorSession.zig` stores the editor grid, active group ID and group activation order as JSON.
  `--session <file>` restores them on startup and writes them back on exit; a
  missing file falls back to the given paths. The grid restores split orientation,
  order, proportional sizes and the maximized group. Sessions from before grid
  persistence open their groups in horizontal splits. The host also records
  the same editor memento automatically for profile-backed windows.
  Dirty contents are kept separately by the working-copy backup service
  and applied to file and untitled models during restoration. Side-by-side/diff inputs exist at the workbench
  layer while the TUI tab strip remains single-editor. Quick open
  searches
  workspace files and the TUI command table; extension-contributed commands and
  files outside the workspace are not reachable through it yet.

### Known editor limitations

- Known limitations: `MoveLinesCommand` does not yet implement VS Code's
  `Full` auto-indent branch (plain line moves only); line sorting is bytewise
  rather than locale-aware; the overview-ruler/scrollbar column is
  row-quantized (no pixel lanes, translucent alpha or minimap); guides are not drawn on wrapped continuation lines, horizontal
  bracket guide segments are not painted, and a bracket guide is suppressed
  where text occupies the same cell; advanced snippet variable services,
  asynchronous resolve, markdown details rendering, Unicode case mapping for
  snippet transforms, and `SnippetController2` action/context-key plumbing are
  not ported; smart select has no language selection-range provider registry
  (it takes explicit providers and otherwise uses bracket + word); the
  in-place-replace decoration is an underline instead of the browser's 2 px
  outline; and the
  browser-facing editor controllers and menus are not part of this port. The
  keybinding registry/resolver, the abstract keybinding service and the
  context-key scanner/parser/expression model plus a flat context-key service
  are ported; all 21 upstream `abstractKeybindingService.test.ts` cases and the
  registry/resolver/label/store suites pass. The terminal key decoding and the
  workbench-global, editor-tab group, status-bar, search-view and editor
  shortcut dispatch now live in
  `src/vs/workbench/services/keybinding/browser/keybindingService.zig` (flat
  context, no-op notifications, command execution; tab-command results such as
  quit are carried back to the caller). The editor widget no longer creates a
  keybinding service: the workbench owns one service for the workbench-global
  rules, one for tab/group rules and one for the editor action table, and the
  widget dispatches and looks bindings up through the editor-owned
  `KeybindingDispatch` contract. The editor service executes a resolved command
  on the editor that owns the key event, so split and diff panes keep their own
  action table, while user keybinding removals are rebuilt with the other
  services. Workbench tab/group shortcuts
  already dispatch through a `KeybindingsRegistry` + `KeybindingResolver`
  (`workbench.action.closeActiveEditor`, next/previous editor, focus group
  left/right, `openEditorAtIndex1-9`). Workbench-global shortcuts also resolve
  through a registry/resolver host: Ctrl+P (quick open), Ctrl+Shift+P (command
  palette), Ctrl+Shift+F/H (find/replace in files), Ctrl+B (toggle sidebar) and
  Ctrl+Alt+S (focus status bar); quick access keeps owning the keyboard while
  its picker is open (Alt+F is the TUI binding for Find in Files, alongside
  Ctrl+Shift+F). Terminals never deliver Cmd, so the TUI resolves `CtrlCmd`
  rules as Ctrl on every host, macOS included; labels and chord hints say Ctrl
  there too. Status bar navigation uses the window keybinding service and
  the `statusBarFocused` condition. Search binds `searchViewletFocus` to its
  mounted container. Both dispatch and shortcut lookup for a key event use
  the original target's nearest scope. The terminal uses node identity in
  place of a numeric DOM context attribute. List focus still uses a separate
  active scope. Nested service reparenting and parent change forwarding
  remain open.
  Search registers the four option toggles, query details, Replace and
  Open in Editor with the shared resolver. The terminal also registers
  Ctrl+R for Toggle Replace above development reload, shifted Alt aliases,
  Alt+D for query details and Alt+Enter for opening or replacing results.
  The Ctrl+Shift+J query details binding is scoped to the Search view.
  Upstream also handles the Search Editor. Its context and the full set
  of editable result preconditions are still open. The terminal keeps its
  Ctrl-only modifier model on macOS. The editor's Ctrl/Alt character
  shortcuts (save, undo/redo, select all, comment, bracket
  jump/select/remove, in-place replace, reindent, occurrences, line selection,
  indent) and the cursor navigation/selection keys (arrows, word moves,
  home/end, page up/down) resolve through the registry. Unregistered
  combinations (Alt+Arrow line moves, Ctrl+Alt cursors, Alt+Shift smart
  selection) and the editing keys (enter/tab/backspace/delete/escape) still
  use the hand-written dispatch until the core-command layer is ported. Quick open
  uses the ported path-aware item scorer but has no symbol/go-to-line/link
  providers or persisted command history.

## Porting status and roadmap

- Current ownership and remaining work are tracked in the
  [workbench audit](workbench-audit.md) and [view audit](view-audit.md). The
  inventory of missing user-facing commands vs. upstream VS Code lives in
  [`missing-commands.md`](missing-commands.md). The computed
  editor-options substrate is now ported: `editor/common/config/editorOptions.zig`
  carries the option value types, the `IComputedEditorOptions` interface and
  `EditorLayoutInfoComputer` (minimap, glyph margin, line numbers, wrapping
  columns and overview ruler); `editor/browser/config/editorConfiguration.zig`
  carries `ComputedEditorOptions` with the upstream defaults and the
  environment-dependent options; `editorLayoutProvider.test.ts` is ported.
  `IEditorConfiguration.options` is now a typed `IComputedEditorOptions` rather
  than an opaque pointer. The view-part slice has started:
  `editor/browser/viewParts/viewLines/viewLineOptions.zig`,
  `editor/browser/viewParts/lineNumbers/lineNumbers.zig` and
  `editor/browser/viewParts/currentLineHighlight/currentLineHighlight.zig` and
  `editor/browser/viewParts/selections/selections.zig` and
  `editor/browser/viewParts/wordWrapIndicator/wordWrapIndicator.zig`,
  `editor/browser/viewParts/glyphMargin/glyphMargin.zig` (the shared
  decoration dedup helpers; the DOM widget host is not ported),
  `editor/browser/viewParts/linesDecorations/linesDecorations.zig`,
  `editor/browser/viewParts/marginDecorations/marginDecorations.zig`,
  `editor/browser/viewParts/blockDecorations/blockDecorations.zig`,
  `editor/browser/viewParts/viewCursors/viewCursor.zig`,
  `editor/browser/viewParts/viewCursors/viewCursors.zig` and
  `editor/browser/viewParts/viewLines/viewLine.zig` and
  `editor/browser/viewParts/viewLines/viewLines.zig` are ported.
  The line-numbers part produces terminal line-number data
  (absolute/relative/interval/custom numbering, final-newline and decoration
  class handling), the highlight part per-view-line content/margin/exact flags,
  the selections part per-view-line styled ranges with the rounded-corner
  enrichment and multi-selection insets (rounded corner background pieces are
  DOM-only), the word-wrap indicator part per-line indicator data at the
  wrapping column, and the line/margin decoration parts the per-line class
  identifiers with the upstream dedup/order rules, and the block-decoration
  part the `blockClassName` ranges and `blockIsAfterEnd`/
  `blockDoesNotCollapse`/`blockPadding` decisions (the terminal paints them as
  cell backgrounds or one-cell borders and maps `movedOriginal`/
  `movedModified`/`currentMove` to `diffEditor.move*.border`), and the view
  cursors part the
  plural/visibility/blinking decisions and per-cursor viewport data, including
  the horizontal cell measured by `ViewLines` for both wrapped and unwrapped
  lines (the terminal host owns the hardware cursor cell and blink timer), and the view-line
  wrapper renders tab-expanded line text through the shared renderer for
  `VisibleLinesCollection`, and the `viewLines` host drains that collection into
  a `StringBuilder` and exposes `IViewLines` cell-column ranges (DOM measurement
  is replaced by `CursorColumns`); all have focused tests. The open P4 work is the `View` orchestrator,
  `viewController.ts` and the terminal `codeEditorWidget` are ported; the
  TUI cursor orchestration replaces the browser cursor/controller, and the
  remaining DOM view parts are documented omissions. The P5e file-service layer
  now has provider/disk providers, encoding, save participants, revert and the
  working-copy services and Hot Exit backups wired to editors; persistent history remains.

## Additional ported layers

- Language associations: `editor/common/services/languagesAssociations.zig` ports
  the platform/configured association registry and matching (exact filename,
  longest pattern, longest extension, registration order, first-line matchers,
  data-URI labels) with the upstream test suite; `base/common/strings.zig` gained
  `endsWithIgnoreCase`, and the editor `LanguageService` now resolves file paths
  through the associations (case-insensitive filename/extension, longest
  extension, pattern priority, registration order). The workbench
  `languageService.ts` extension-point registration surface is still partial;
  the bundled language table itself now lives in
  `src/vs/workbench/services/language/common/bundledLanguages.zig`.

- The view controller's double-click block selection is ported in
  `editor/browser/view/viewController.zig`: bracket content (after an opening or
  before a closing bracket, innermost pair) and quoted-string content (matching
  double/single/backtick quotes, RTL and mismatched-quote bail-outs) with the
  upstream mouse dispatch decision tree routed through an explicit navigation
  command sink. The complete upstream `viewController.test.ts` suite is ported
  (bracket and string happy paths, exotic token spans, RTL/mismatch bail-outs
  and word-select fallbacks) with a per-test token-span harness.

- The terminal `View` orchestrator (`editor/browser/view.zig`) now owns the view
  lines and the registered view parts/overlays: it fans configuration, cursor,
  decoration, flushed, line, scroll, token, zone, theme and focus events across
  them and tracks focus. The coordinated pass runs `prepareRenderText`,
  `renderTextLines`, `prepareRender` and `renderParts` in order.
  The standalone editor keeps the same containers on theme and option
  changes. The browser would recascade CSS. Minecode reuses the line
  elements and repaints runs with resolved colors. Margin, scrollbar,
  zones and widget hosts update their own retained nodes in the part pass.
  Both overlay groups prepare their dirty children through ViewPart.
  Shared cells require the margin and scrollbar to consider child requests.
  Each visible line consumes its own guides and decoration backgrounds.
  Controllers request layout by widget ID on the appropriate host.
  Scheduling the view alone leaves clean hosts alone. See R2 in the
  [view audit](view-audit.md).

### File system

- The file-system provider contract and the in-memory provider are ported
  (`platform/files/common/files.zig` provider types, `inMemoryFilesystemProvider.zig`
  with tree/stat/readdir/read/write/append/open/read/write/close/rename/delete,
  capability flags, synchronous change listeners and provider error codes).
  `ProviderFileService` in `fileService.zig` registers providers by scheme and
  ports `exists`/`resolve` (with `resolveTo`)/`readFile` (positions)/
  `writeFile` (append)/`createFolder` (recursive)/`move`/`copy`/`del`/
  `onDidRunOperation`/`onDidFilesChange`, including read-only enforcement; the
  complete upstream `inmemoryFileService.test.ts` suite (20 cases, with the
  stream case adapted to the synchronous terminal read) is ported. The disk
  provider (`platform/files/node/diskFileSystemProvider.zig`) implements the
  provider contract over `std.Io` (stat/readdir/read/write/append/delete/
  rename/copy/open-read-write-close and operation change events) and owns
  the universal watcher client. Native changes reach the registered file
  service through the provider's normal change event. Appends write at the end of the existing file rather
  than reading and rewriting it; extension log RPC batches preserve message
  order and raw output offsets in a single append.

### Network requests

- The terminal network request layer is ported in
  `base/parts/request/common/request.zig` and
  `platform/request/node/requestService.zig`: `IHeaders`/`IRequestOptions`/
  `IRequestContext`, `std.http.Client` transport, status and response-header
  copying, a buffered body cap, redirect limits, Basic auth and TLS through
  Zig's system CA bundle. Proxy fields are available on the service
  (`configure`) but are not wired to `http.proxy` settings yet. Remote Markdown
  images are the first consumer; requests run on the workbench async Io. GET
  requests also go through the WebKit-derived HTTP response cache in
  `ui/src/net/http_cache.zig`: a fresh response is served with `Age`, a stale
  one is revalidated with `If-None-Match`/`If-Modified-Since`, a `304` reuses
  the stored body, `disable_cache` forces validation and unsafe methods
  invalidate the URL. The cache is a private in-memory LRU per service (no disk
  tier, partitioning, redirect-chain status or range storage). The Node
  retry/backoff policy, proxy agent, Kerberos, request timeout enforcement
  (the Markdown job enforces its own 30 s deadline) and streaming response
  bodies are documented terminal omissions.

### Experimental settings

- `ExperimentalSettingsService` (`workbench/services/configuration/common/experimentalSettings.zig`)
  is ported: assignment membership updates synchronously while change
  notifications are coalesced through a polled zero-delay scheduler, keyed
  experiment keys are requested once, and the upstream test cases are ported
  with the terminal `poll` adaptation.

### External file changes

- External file changes now reload clean open editors: `Workbench.handleFileChanges`
  forwards updated resources to `Editor.reloadFromDisk` (whole-document edit,
  saved-version reset, cursor reset) while dirty editors keep their in-memory
  content and marks a conflict on the dirty editor (`Conflict: file changed on
  disk` in its status message, cleared by save or reload). The
  `workbench.action.files.revert` command discards edits/conflicts by reloading
  the file from disk. The workbench starts a `UniversalWatcher` for absolute workspace
  folders, polls it with the settings watcher and forwards its changes into
  this handler (the terminal loop also polls on its frame timeout).

### Terminal ViewModel

- A terminal `ViewModel` subset is ported in
  `common/viewModel/viewModelImpl.zig`: it owns the projected lines and
  coordinates converter, exposes `IViewModel` (line metrics, viewport
  rendering data and model-decoration viewport mapping into view ranges), and
  tracks selections, focus, viewport and a cell-height layout, applies model
  content changes to the projected lines/decorations, computes glyph-margin
  lanes from decorations, dispatches view events
  (flush/line-mapping/lines/decorations/tokens/focus/cursor state) to
  registered `ViewEventHandler`s, wires `ViewModelDecorations` for inline-decoration
  viewport data, and is wired to
  the terminal `View` (focus/view and collection render integration are
  tested). Rendering real model
  tokens through `VisibleLinesCollection` and the terminal `codeEditorWidget`
  render pipeline is tested, including inline decorations, glyph lanes,
  whitespace/control-character rendering and cursor-state events. Cursor
  selection/state and the event dispatcher are ported; typing/command
  orchestration remains in the TUI editor.

### Editor group behavior

Group grid operations size their panes before notifying listeners. Modal
editors show the tab row only when `workbench.editor.useModal` is `all`
and more than one editor is open. Changing the setting applies to an
already open modal. The command `workbench.action.openEditorAtIndex`
takes a zero-based argument. The numbered commands select their fixed
tabs even if an extension supplies an argument.

Extension and native editor commands share the registry. Fold and
Unfold use zero-based `selectionLines` when supplied and all selection
starts otherwise. An empty list targets no regions. The terminal
preserves the top model line when applying hidden ranges. The upstream
post-action reveal remains a difference.

- `EditorGroupModel.openEditor` now forwards the requested `supportSideBySide`
  mode into editor matching, so opening a plain input with
  `supportSideBySide: BOTH` reuses an existing side-by-side composite. The
  upstream preference tests (`openEditor` and `indexOf` direct-vs-composite)
  are ported.

### Text encoding

- BOM-based text encoding is ported
  (`workbench/services/textfile/common/encoding.zig`): UTF-8/UTF-16 LE/BE
  detection, decode (stripping BOMs) and encode (adding them); `TextFileService`
  exposes `readWithEncoding`/`writeWithEncoding`, and `TextFileEditorModel`
  preserves the detected encoding across load/save. The editor document only
  consumes decoded `LoadedText` and the current encoding name; the workbench
  model attaches the editor-owned `FileLifecycle` when the text model resolver
  registers a file-backed document, so byte I/O and encoding stay out of the
  editor package. Save participants are ported (participant-driven content
  updates, `skipSaveParticipants` and error propagation that keeps the model
  dirty). File resolution (including watcher reloads) follows upstream
  `TextFileEditorModel.resolveFromContent`: update the existing text through
  `ModelService.updateModel` (common line prefix/suffix, EOL and undo history),
  suppress intermediate dirty notifications, then set the resolved dirty
  state even for unchanged text. Soft revert keeps the current text and
  clears dirty; hard revert resolves disk content and clears dirty, including
  for a file deleted on disk. The shared document tracks the saved alternative
  version and publishes dirty-state changes; the full upstream resolve/revert
  event surface and file-stat state are not yet ported. Heuristic charset guessing
  (ANSI/ShiftJIS via jschardet/ICU) is a documented terminal omission.

### Whitespace rendering

- Visible whitespace rendering is ported through the shared line renderer:
  `renderWhitespace` modes `all`, `boundary`, `trailing` and `selection` draw
  middle dots for spaces and a right arrow for tabs (selection mode receives
  the view selections through `IViewModel.getSelections`). `selection` is the
  upstream default and stays enabled in the terminal, so selecting text reveals
  the hidden whitespace without any configuration; an explicit
  `editor.renderWhitespace` setting still overrides it. Whitespace is emitted as
  separate upstream `mtkw`-style parts with no token style, so every dot/arrow
  paints one uniform `editorWhitespace.foreground` color instead of the
  neighboring token color; themes without that id get a dimmed default
  foreground. Control characters render as Unicode control pictures when
  `renderControlCharacters` is on.

### Working copies

- `WorkingCopyService` is ported
  (`workbench/services/workingCopy/common/workingCopyService.zig`): working-copy
  registration/unregistration by resource/type, dirty/modified tracking,
  `isDirty`, and register/unregister/dirty/content/save events, with the
  terminal `IWorkingCopy` listener contract and the full upstream
  registry-basics / duplicate-identifier / same-resource-different-type tests.
  The TUI registers every opened/restored editor with the service and
  unregisters on close, so dirty counts, per-resource queries and
  dirty/content/save events track the open editors. The editor document
  exposes editor-owned dirty/content/save listener lists; the workbench
  `TextFileEditorModel` projects them onto `IWorkingCopy`, so working-copy
  registration stays with the workbench.
  `WorkingCopyEditorService` registers editor handlers and finds the open editor
  for a working copy (callers pass the open editor list).

### Cursor collections

- `CursorCollection` gained the remaining selection-tracking operations
  (`startTrackingSelections`/`stopTrackingSelections`/`readSelectionFromMarkers`)
  and top/bottom view-position queries, with a tracking/extents test. A
  terminal `CursorsController` subset (`common/cursor/cursor.zig`) adds
  selection/position access, set selections/states, state save/restore,
  secondary-cursor removal and post-edit validity; typing/command
  orchestration stays in the TUI editor.

### View model event dispatcher

- `ViewModelEventDispatcher` is ported in full: handler registry, event
  collector batching (`beginEmitViewEvents`/`endEmitViewEvents`),
  `emitSingleViewEvent`, the re-entrant view-event queue, the outgoing-event
  emitter, and merge/no-op handling for every upstream
  `OutgoingViewModelEvent` kind. The terminal `ViewModel` and editor dispatch
  their content/cursor/focus/scroll/decoration events through it.

### Cursors controller

- A terminal `CursorsController` subset is ported
  (`common/cursor/cursor.zig`): selection/position access, set selections and
  states, save/restore cursor state, secondary-cursor removal and
  post-edit validity; the TUI editor retains typing/command orchestration.

### Working copy history

- `WorkingCopyHistoryService` is ported in memory: newest-first per-resource
  entries, per-resource cap, list/remove/clear and change events, with tests.
  Disk/history persistence remains a documented omission.

### Working copy backups

- `WorkingCopyBackupService` persists private atomic snapshots with content
  and metadata keyed by resource and working-copy type, under the profile's
  workspace/window storage. A native advisory lock prevents simultaneous
  writers to the same backup directory. The in-memory implementation is
  retained for isolated tests. `WorkingCopyBackupTracker` uses the upstream
  registration, dirty and content events and 1/2-second deadlines, with
  cancellable, serialized writes and a final shutdown flush. Backups are
  resolved by the file and untitled serializers, and orphaned backed-up
  editors are reopened. This is a native JSON disk representation rather
  than VS Code's byte-stream backup format. The terminal currently writes
  the atomic snapshot synchronously on the owner; normal background
  autosave and reconnecting persistent terminal processes are separate gaps.
  Concurrent terminal windows acquire separate backup identities. On startup,
  an unlocked dirty window is recovered without overwriting a live window.
  In-place workspace switching still does not emit the desktop LOAD shutdown
  sequence; Reload Window migrates the current window's backups if its
  workspace identity changed. Extension host stop vetoes currently use the
  synchronous event subset; asynchronous extension stop vetoes and the
  desktop force-restart confirmation are not ported.

### Foundation services

- Ported infrastructure for the remaining work: `base/common/uri.zig` (components,
  parse/file/toString/encoding, dirname/basename/extname, joinPath, JSON
  round-trip, fs-path decoding) plus portable `extpath` and `network` (scheme/FileAccess) helpers; the in-memory
  policy service with `PolicyConfiguration` (types, restricted/managed metadata,
  changes and owner/reference fallback); and the token-classification registry
  with TextMate scope matching and `ColorThemeData` token-style resolution
  (theme/custom token colors, semantic rules, language/super-type selectors and
  custom settings JSON). Minimal `DiskFileService`/`TextFileService` and
  file/untitled editor inputs and side-by-side/diff identity/serializers
  provide the terminal file-editing foundation. The terminal theme service
  (`workbench/services/themes/browser/workbenchThemeService.zig`) registers
  themes explicitly and persists the active id; `themeConfiguration.zig` ports
  the color-theme selection/preferred-scheme logic, registers the theme settings
  schemas (`workbench.colorTheme`, preferred themes, customizations and the
  auto-detect flags) and `migrateThemeSettingsId` handles legacy ids. The TUI
  now loads its syntax theme through this service: `syntaxTheme.initFromThemeService`
  reads `dark_plus.json` plus its `dark_vs.json` include via `ColorThemeData`
  (JSONC include chains are ported), publishes the token color map, and installs
  the full TextMate theme (including parent-scope selectors `a b`) into both the
  renderer and background-worker `vscode_textmate` registries for `tokenizeLine2`;
  the bundled loader remains as a fallback. The theme controller updates
  shared editor sheets before notifying palette listeners. Context menus
  resolve the pinned menu defaults, including list hover colors, and refresh
  check marks and submenu arrows in place on product icon or plain-mode
  changes. Cell popups omit the CSS shadow, selection outline and scrollbar
  styling. The file-backed workbench
  configuration service applies
  language overrides, application/machine scope filtering, and untrusted
  workspace filtering for restricted/unregistered settings.

### Accounts and secrets

- GitHub and Microsoft accounts use the pinned authentication providers built
  from `vscode/extensions/`. Provider registration, consent (extension,
  provider, account and exact scope set), sign-out and the Accounts menu live in
  `src/vs/workbench/api/browser/mainThreadAuthentication.zig`,
  `authenticationRequest.zig` and the workbench
  `AuthenticationService` (registered providers, activation, account
  enumeration and session removal). Consent is enforced per extension and scope;
  account access is persisted through
  `src/vs/workbench/services/authentication/browser/authenticationAccessService.zig`
  in application storage, so a granted extension stays granted across restarts
  (product-trusted extensions are merged on read and never written back).
- `src/vs/platform/secrets/common/secrets.zig` is the platform secret store.
  The file backend (`src/vs/platform/secrets/node/fileSecretBackend.zig`) writes one `0600`
  `secrets.json` under the profile's global storage directory with an atomic
  replace; `mainThreadSecretState.zig` maps `context.secrets` to
  `extension:<id>` scopes. Values are zeroed on removal. The file backend is a
  documented substitution for the desktop OS keychain, not a terminal
  limitation of the service contract.
- The Copilot adapter authenticates through the official language server's own
  device flow and does not consume `vscode.authentication`; GitHub sign-in via
  the Accounts UI therefore remains an independent path.

## Icons

- The icon layer follows upstream's separation between value, catalog,
  registry and presentation. `src/vs/base/common/themables.zig` ports
  `ThemeIcon` (ID grammar with `~modifier`, optional theme color and value
  equality). `codiconsLibrary.zig` and `codicons.zig` are generated from the
  pinned checkout by `scripts/gen-codicons.py`: 764 library registrations, 32
  derived registrations, 789 unique font-character IDs (derived registrations
  replace same-ID library characters, as upstream's map does) and 793 named
  `Codicon` values (same-name derived values replace library values, as
  object spread does). The generated table keeps each upstream ID, spelling
  and character, including aliases such as `lightbulb`/`light-bulb`; `error`
  and other Zig keywords are exposed as `Codicon.@"error"`.
- `src/vs/platform/theme/common/iconRegistry.zig` ports the owned
  `IIconRegistry` subset: catalog seeding, duplicate registration returning
  the original contribution and defaults, description fill plus change event,
  ordered enumeration, deregistration, icon fonts and `getDefinition`'s
  `ThemeIcon` default chain. The workbench owns the registry and passes it
  into contribution registration (`registerViewContainers`).
- `src/vs/workbench/services/themes/browser/productIconThemeData.zig` ports
  `_resolveIconDefinition`: direct theme override, then each inherited default
  in turn, then the contribution's built-in definition; a missing referenced ID
  yields no definition. Theme definitions decode CSS-escaped characters to
  UTF-8 cell text and keep a custom font marker.
- Terminal presentation lives in
  `src/vs/workbench/services/themes/browser/iconPresentation.zig` and reaches
  renderers through the `ThemeColors` palette (`ThemeColors.icon`). Plain mode
  renders the inventory fallback; Nerd Font mode prefers a product theme
  definition, then the use's artwork override, then the built-in codicon
  character. Definitions that require an icon font the terminal cannot load
  fall back rather than drawing an unknown private-use codepoint. Controls
  carry `Icon` values (ThemeIcon + fallback + optional artwork) so the same
  codicon can present differently per use.
- `workbench.iconMode` selects the mode (`nerd` default, `plain` for fonts
  without the glyphs). The setting is terminal-only and registered with the
  theme defaults. The palette shares the presentation object with the
  terminal workbench, so changing the mode or installing a product icon theme
  affects the next resolve without rebuilding views.
- Refactor Preview is the first end-to-end port: the bulk-edit contribution
  registers `refactor-preview-view-icon` with `Codicon.lightbulb`, the view
  container and panel descriptor carry that ID, and the panel renderer, in
  icon-only mode (`workbench.panel.showLabels: false`), resolves
  it through the normal product-icon path (`U+EA61` in Nerd Font mode, `≋` in
  plain mode). A direct product theme override on the feature ID, or an
  inherited override on `lightbulb`, changes this panel independently from the
  editor's code-action lightbulb.
- Migrated surfaces: view containers (Search, Source Control, Extensions,
  Testing, Test Results, Problems, Output, Debug Console, Terminal, Refactor
  Preview and the
  generic extension container), activity bar entries and multi-digit badges,
  panel/side bar/view-pane titles and title actions, status-bar beak/progress
  glyphs, notification bell and notification-list controls, Problems rows and
  counts, marker navigation, language status, editor tabs (search/extension/
  terminal icons, close/unsaved and drag image, markdown/search/terminal title
  actions), search options/replace/result toolbars, SCM commit/refresh/history
  actions and ref badges, terminal tab/split/kill/picker controls, extension
  list and editor metrics, completion kinds, document-symbol kinds (outline,
  breadcrumbs), quick-pick checkboxes/buttons/actions, context-menu marks,
  Explorer twisties, editor/diff title toolbars, the code-action lightbulb,
  parameter-hint overload controls, the SCM commit/sync button and the
  line-number margin's folding controls. File/folder theme icons remain
  the existing Nerd Font file-icon presentation (outside the inventory).
- Pane and sidebar titles use a one-row flex layout. Action icons keep their
  cell width and padding as the title ellipsizes. The SCM Graph picker can
  also truncate its reference name independently of its icon. The panel
  measures the active toolbar before allocating space to composite titles.
  Search option buttons retain their spacing as the input narrows. In editor
  tabs, the file icon, close button and title actions reserve space before
  the label. Terminal editors give New Terminal and its profile dropdown
  separate mouse targets.
- Remaining inventory rows still use their previous terminal glyphs and are
  the next migration steps: the editor find widget (its theme is not wired in
  the TUI yet), diff-editor gutter features, test-results rows, generic-tree
  twisties/checked marks, accessible view/peek view controls, sticky-scroll
  fold controls, glyph-margin diagnostics/breakpoints, other debug/editor
  toolbars, and the git status-bar branch/ahead/behind text. They should carry
  upstream `ThemeIcon` IDs and inventory fallbacks rather than new literal
  glyphs.

## Notifications

- Notifications use the ported `NotificationsModel` and `NotificationService`;
  the center, toast list, status entries and command-palette actions are wired
  into the terminal workbench. Extension non-modal messages retain severity,
  source and actions; their promises resolve on selection or dismissal. Toast
  scheduling and lifetime are driven by window events and deadlines. The
  status-bar bell opens the center, and Notifications: Show Notifications is
  available in the command palette. Browser-only ARIA announcements and title
  bar positioning are not available; the terminal keeps the bell in its status
  bar. The modal extension prompt still uses the quick-input adapter, and the
  per-source filter picker and full command-URI arguments remain unported.
  The notification delegate measures message height with the same UI inline
  layout and wrapping style used by the renderer; toolbar actions stay on the
  first row, and link hit regions come from the laid-out text fragments.


## VS Code CLI port

The command line is ported from the pinned desktop CLI instead of being
hand-written in the terminal shell:

- `minimist/` is a standalone Zig package mirroring the locked `minimist`
  1.2.8 release, with the upstream test suites and shared JavaScript/Zig
  conformance vectors. `src/vs/platform/environment/node/argv.zig` ports
  VS Code's option table, alias/deprecation/empty-value normalization,
  unknown-option diagnostics, `formatOptions`, help and version formatting.
- `src/vs/platform/environment/common/argv.zig` owns the typed
  `NativeParsedArgs` result. `argvHelper.zig` ports `parseAndValidate`, the
  `--goto` assertion, `addArg` and the CLI-launch environment check.
- `src/vs/code/node/cli.zig` selects help, version, extension management or an
  interactive launch before terminal setup. `cliProcessMain.zig` composes the
  scanner, installer and Open VSX gallery for the headless commands, returning
  the process status. `src/vs/code/electron-main/app.zig` owns the launch
  prelude, profile/log discovery, reload loop and the explicit `Launcher`
  callback for the native window; `electron-main/main.zig` is the executable
  wrapper and `src/vs/workbench/electron-browser/desktop.main.zig` supplies the
  terminal window launcher.
- `platform/windows/electron-main/windowsMainService.zig` resolves local
  CLI paths before window creation. The terminal keeps its folderless storage
  identity from the original invocation. Reload replaces the folders and
  clears file requests. The launch arena outlives every window in the loop.
  `--goto` uses `parseLineAndColumnAware` before stat and passes a one-based
  UTF-16 selection to the editor service. The terminal accepts comparisons
  with exactly two or four files and no folder operands. `--diff`
  reads both operands into the existing diff pane (`DiffEditorInput`), keeping
  original/modified order. `--merge` opens the result operand and attaches the
  ported `MergeEditorModel` through `MergeEditorInput.resolve`. Layout
  resolves the three launch lists in merge, diff, ordinary file order.
  The result tab owns the document. Its merge input retains one session
  and releases the model when the tab closes. A missing
  result needs a file-backed model here. Exclusive creation happens on open,
  so restoring a session without opening the merge leaves it untouched.
- The terminal-only `--zen` switch enters Zen
  Mode through the layout service after restoration and before first paint,
  unless already active. Reload respects the current layout.
- `--editor` omits workspace storage, automatic sessions and disk backups
  for the invocation. Its normal shutdown veto therefore asks about unsaved
  work. `browser/editor.zig` ports `whenEditorClosed` with file identity,
  both diff sides and working-copy dirty events. A split keeps the caller
  waiting until its final view closes. `electron-browser/window.zig` schedules
  host shutdown after the close event instead of deleting a desktop wait
  marker. The process retains explicit Don't Save decisions across reloads
  and exits with failure after shutdown completes. This is independent of
  the desktop CLI's `--wait` marker protocol.
- `--pager` opens the first block of piped input as a read-only
  `TextResourceEditorInput` backed by the model resolver. It uses the
  workbench's normal editor, Zen Mode layout, keybindings, cursor and
  built-in Vim and Helix runtimes. Both ordinary and Multi Diff comparisons
  send modal keys to the focused side, following the text focus selection
  in MainThreadDocumentsAndEditors. There is no pager keymap. The same
  close listener used by `--editor` ends the invocation when the last
  view of the input closes. The pager skips session restore, backups,
  Git activation, language servers and the Node extension host.
- Piped-stdin detection and passthrough streaming live in
  `src/vs/platform/environment/node/stdin.zig` (a terminal adaptation of the
  upstream helper). The streamed pager session lives in
  `src/vs/workbench/contrib/files/browser/pager.zig`, bound to text model,
  editor and window-queue services through the files contribution; the patch
  parser lives with the Git extension. Keyboard input, terminal probes and raw
  mode use the controlling terminal independently of stdin. Windows opens `CONIN$` and
  macOS reopens the terminal device because `poll` rejects the `/dev/tty`
  alias. A single cancellable read posts each block to the window queue.
  The streaming adaptation of ANSI removal in `strings.ts` handles UTF-8
  and escape sequences split across reads. `appendGeneratedContents`
  extends the shared document without dirtying it. The stream grammar
  includes `source.diff` inside patch regions.
- At EOF, a worker checks standalone Git patches and single-commit
  `git show` output in Git's default medium format. The parser and patch
  reconstruction live with the built-in Git implementation in
  `src/extensions/git/src/patch.zig`; they require no JavaScript extension
  host. It reads original blobs by object ID with `git cat-file` and lazy
  fetching disabled, verifies the context and deletions, then applies the
  hunks in memory. This keeps staged and historical comparisons independent
  of the working tree.
  Missing blobs yield excerpts. Unsupported sections or a context mismatch
  keep the entire stream in the text editor.
- The pager registers read-only virtual snapshots with the model resolver
  and passes their URIs to `IEditorService.openDiff` or
  `openMultiDiffResources`. Once the comparison is active, the close
  listener follows it and the window queue closes the stream tab for a
  standalone patch. For a commit the original tab stays available with
  the message and any 100% renames, which have no hunks to compare.
  The workbench registers a read-only `minecode-pager` file system provider
  for those virtual snapshots so provider-gated consumers, including
  breadcrumbs, accept snapshot resources without disk operations.
  The multi-diff title follows `git.viewCommit` in `extensions/git/src/commands.ts`
  using the short hash and subject. Diff
  rendering, focus and input stay with the existing editor panes. The
  pager creates no temporary patch files and never reruns `git diff`.
- The extension-management CLI lives in
  `src/vs/platform/extensionManagement/common/extensionManagementCLI.zig` and
  uses `extensionsScannerService`, the transactional installer and the Open VSX
  adapter. List/install/uninstall/update precedence, messages, exact versions,
  prerelease channels, force behavior and partial outcomes follow upstream.
  Git URL installation is a Minecode addition to both the CLI and the
  workbench `Extensions: Install from VSIX...` command. It shallow-clones the
  default branch and submodules, installs dependencies and builds a VSIX with
  the project's npm packaging script in a temporary checkout. The CLI caller
  may pass clone arguments and select the script; the workbench command
  accepts VSIX paths or Git URLs and uses the defaults. Background workbench
  installs capture clone and packaging stdio and stream it to the Extensions
  output channel, revealing the panel without taking focus, instead of writing
  over the active terminal screen. The local VSIX transaction validates and
  publishes the package. Its profile location includes the commit so different
  revisions with the same manifest version can be selected independently.

## Observable library

`src/vs/base/common/observable.zig` is the public facade for the ported VS Code
observable library; `observableInternal/` mirrors the upstream file layout
(`base`, `transaction`, `changeTracker`, `observables/`, `reactions/`, `utils/`,
`experimental/`, `logging/`). The dependency-tracking protocol preserves the
untracked `get()`/tracked `read(reader)` split, dynamic dependency changes,
lazy derived values, equality suppression, typed change reasons, nested
transactions and upstream event ordering. Zig has no JavaScript object
identity, so the implementation separates typed `Observable(T)` handles from
the type-erased graph used by transactions, observers and the debugger.

Ownership is explicit: observables, derived values and reactions are heap
objects with `destroy`, and values that own memory take an optional disposer.
Feature code must dispose reactions before destroying the observables they
reference; the merge editor does this in dependency order. The port keeps
upstream debug names where callers provide them, dependency-graph inspection,
the console logger and the transport-independent debugger RPC. JavaScript
function-source debug names and stack-based source locations are host-specific
and fall back to explicit names/`(unknown)`. The Debug Value Editor's
`globalThis` channel hook has no Zig equivalent; the debugger integration uses
an explicit `DebugChannelRegistry` instead.

The dependency graph and console logger share `debugFormatValue`. It keeps
scalar values, unwraps optionals and error unions, and shows a quoted preview
of byte slices using the graph's 50 UTF-16 unit budget before escaping.
Other slices and arrays show their item count. Objects and pointers show
short type names such as `Editor(...)`. This Zig adaptation of VS Code's
`formatValue` avoids generating recursive formatters for every reachable
field of an editor even when logging is disabled. It leaves compiler debug
information and the observable graph traversal unchanged.

Promise and async integration use the existing Zig runtime rather than a
JavaScript microtask interpreter. `promise.zig` is a shared, exactly-once
result with multiple disposable subscribers; callbacks are always deferred
through the owner `windowDispatch.Queue`, even for already-settled promises.
`ObservablePromise`, `ObservableLazyPromise`, `ObservableResolvedPromise`,
`waitForState` and `observableFromPromise` publish settlement in a transaction
on the owner loop. `waitForState` detaches its autorun and cancellation
subscription on success, error or cancellation. Debounce, throttle and
"triggered recently" observables use `DeadlineTimer` and an owner `Clock`, so
tests advance controlled time and production delivers on the window queue.
`std.Io.Future`/`std.Io.concurrent` remain the task executor; the promise type
is a completion result, not a second executor. `recordChanges` requires one
change type per tracker; callers with heterogeneous changes compose explicit
`IChangeTracker`s. `ObservableLazyPromise` starts work through `Io.async`; a host
that destroys it while work is pending must cancel/join its adapter and drain
the owner queue first. The `DevToolsLogger` transport and the JavaScript global
channel registry remain host-specific gaps.

The merge editor is a model-first port: `browser/model/` contains the upstream
diff computation, mappings, modified base ranges, conflict state and result
editing. `TextModelDiffs` now owns the upstream recompute signal, state/diffs
observables and autorun; `MergeEditorModel` is built from derived observables
for modified base ranges, per-range accepted/handled state, document mappings,
diff-computing state and conflict counters, with an `autorunHandleChanges`
restoring accepted state from the result diff. State and diffs are published
in one transaction and programmatic diff edits keep the `other` reason. The
diff backend stays synchronous, so initialization completes during
construction; a future async backend can publish the latest computation on the
owner loop through the same graph. Old range/state generations are reclaimed
after the replacing transaction's reactions detach. `mergeEditorSession.zig`
adapts the browser input model to the terminal by driving the already-open
result editor. `view/mergeEditor.zig` binds the session to the result pane,
updates `isMergeEditor` when the active pane changes and releases the model
on pane disposal. The four navigation and toggle actions resolve the current
pane through `IEditorService`. Navigation also contributes the previous and
next actions to the editor title in upstream order. The single result editor
uses the ordinary file Save command. The three input operands remain read-only.
The multi-pane merge view, pane alignment, gutter, conflict-action widgets,
other merge commands and serializer remain open. See the
[terminal key map](usage.md#command-line).

#### Git and SCM consumers

The Git repository and Source Control features use the same observable
library. `IGitRepository.state` is an observable over a retired
state-generation slot, and `MainThreadSCM` owns the provider observables for
count, context value, active repository name,
status-bar commands and history provider. The native history provider owns
the current/remote/base ref and ref-delta observables and publishes the current
refs before the delta. `SCMViewService` derives `activeRepository` from
always-different focus/editor event observables, a cached active-editor
repository, a pinned observable and `latestChangedValue`;
`SCMActiveRepositoryController` derives the visible repository list, count
badge and status state, and runs the badge, status-bar and context-key
autoruns. `SCMService` binds `scm.providerCount` and
`scm.historyProviderCount` through `setContextKeys` once the TUI's lazy
context-key service exists. The terminal keeps one port-only
active-repository event for the TUI host. The remaining upstream observable
consumers in already-ported features (diff editor, multi-diff editor,
tokenization, testing, quick input, editor signals and SCM leftovers) are not
part of the current observable adoption target.
