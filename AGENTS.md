# AGENTS.md — porting rules for minecode

This repository is a Zig 0.17 port of VS Code's editor, platform and workbench.
The upstream checkout is expected at `vscode/`. Upstream source paths start with:

```
vscode/src/vs/...
vscode/extensions/...
```

Do not edit upstream files. Port behavior into this repository instead.

`vscode/` and `vscode-textmate/` are shallow git submodules. `vscode/` is
pinned to VS Code 1.147.0 at commit
`e31c2e52f563620846caab877103f630ea361b9c`; `vscode-textmate/` is pinned to
v9.3.2 at commit `5fc1758043624ace930a2b417259852e534668d8`. Initialize both
with `git submodule update --init --depth 1`. Do not bump either pin in an
unrelated change: the generated extension-host protocol table and the port
inventory are tied to the `vscode` commit.

`helix/` is a third shallow submodule, pinned to Helix 25.07.1 at commit
`a05c151bb6e8e9c65ec390b0ae2afe7a5efd619b`. It is an oracle source for the
Helix reference cassette recordings: not a port target, never edited in this
repository, and not built locally. Initialize it only for cassette work
(`git submodule update --init --depth 1 helix`); normal CI must initialize only
the upstream submodules it needs. The Helix pin is tied to
`scripts/oracle/helix/record.patch` and the committed cassettes; bump all three
together.

## Git & Commit Conventions

When asked to commit changes or prepare a commit message, follow these rules strictly:

1. **Atomic Commits**: Group related changes into a single logical commit. Do not bundle unrelated refactors, formatting changes, or multiple features together.
3. **Format (Conventional Commits)**:
   - Structure: `<type>(<optional-scope>): <imperative description>`
   - Allowed types: `feat`, `fix`, `refactor`, `docs`, `test`, `chore`, `style`, `perf`, `ci`
   - Subject line: Use imperative mood ("add" not "added"), lowercase, no trailing period, max 50 characters.
   - Body (optional): Leave a blank line after the subject. Wrap at 72 characters. Explain *what* changed and *why*, not *how*.
   - Breaking changes: Append `!` before the colon (e.g., `feat(api)!: drop v1 endpoints`) and add a `BREAKING CHANGE:` footer.

## Source layout

- Mirror the upstream file and folder structure exactly throughout `src/vs/`
  (including `base`, `platform`, `editor` and `workbench`), and mirror built-in
  extensions from `vscode/extensions/` under `src/extensions/`: same directory
  names, same basenames, only changing `.ts` to `.zig`.
- TUI-only integration belongs in `src/tui/`; portable logic belongs in its
  corresponding upstream owner under `src/vs/` or `src/extensions/`.
- Tests are part of that structure. Keep the upstream `test/...` folder and the
  upstream `.test.ts` basename, e.g.
  `src/vs/editor/contrib/lineSelection/test/browser/lineSelection.test.ts`
  becomes `.../lineSelection.test.zig`. Do not relocate tests to an alternative
  tree and do not rename them to `...Tests.zig`.
- Register new test files in the layer test root that owns the upstream path so
  `zig build test` discovers them: `src/base_tests.zig` for `vs/base`,
  `src/platform_tests.zig` for `vs/platform`, `src/editor_core_tests.zig` for
  `vs/editor/common/{core,diff}` and their tests, `src/editor_tests.zig` for the
  rest of `vs/editor`, `src/workbench_tests.zig` for `vs/workbench` and
  `json_tests.zig`, and `src/tui_tests.zig` for `tui/`, `extensions/` and the
  workbench suites instantiated with the terminal workbench. `src/tests.zig`
  is only the umbrella root for the E2E and benchmark binaries;
  `zig build check-workbench` fails when a `*.test.zig` file is not reachable
  from a test root.
- Add a short header comment naming the upstream file being ported:

```zig
// Port of `src/vs/editor/contrib/.../file.ts`.
```

When a file contains a deliberate Zig adaptation rather than a literal port,
state that in the comment and keep the behavioral contract intact.

## Architecture of a faithful port

Fidelity means preserving how VS Code is built, not just making the terminal
behave similarly. The workbench refactor is a reference for this approach
(`docs/workbench-audit.md`). Its original 23,356-line shell supported many
features but mixed their ownership, lifecycle and native I/O in one place.
Moving the same monolith to a different file is not an architectural port.

- **Port the architecture before accumulating features.** Trace the upstream
  entry point through its services, registries, contributions, parts, models
  and events. If a prerequisite contract is missing, port that contract first
  rather than bypassing it with a special case in the application shell. Use
  the upstream owner even if implementing it takes more than one commit.
- **Preserve composition and dependency direction.** The portable
  `src/vs/workbench/browser/workbench.zig` corresponds to `workbench.ts`: it
  owns workbench startup, Layout, registries, context keys, listeners, parts,
  notifications and restoration, not individual feature implementations.
  `layout.zig` and the registered parts own layout policy; features live in
  their upstream contribution, service or extension. The shared
  `workbench.common.main.zig` assembles contribution registrations. Neither
  feature modules nor extensions depend on the concrete Workbench or native
  window. `src/vs/` must not import `src/tui/`.
- **Separate the host from the application architecture.** `src/tui/app.zig`
  runs the terminal event loop; `src/tui/workbench.zig` handles native rendering,
  input and pointer routing; `src/tui/workbenchWindow.zig` and
  `workbenchServices.zig` supply concrete instances and native bindings. Keep
  feature policy and state out of these adapters. Pass a narrow interface or
  explicit callback for a real host capability; do not turn `IWorkbenchHost`
  or the native window into a general-purpose feature service locator.
- **Port service, registration and lifecycle semantics.** Use the upstream
  `I*Service` contracts and owner lifetimes, `ServiceCollection`,
  `InstantiationService`, `ServicesAccessor` and contribution/part registries.
  Explicit Zig factories replace TypeScript decorators, not the dependency
  graph. Resolve dependencies at the composition or action boundary and give
  consumers the services they actually use. Preserve startup ordering and
  lifecycle barriers (`Ready`, `Restored`, `Eventually`), and dispose services,
  registrations, subscriptions and pending work with their owners. Fresh and
  restored windows should use the same construction and mounting path.
- **Register features where upstream registers them.** Preserve command IDs,
  labels, categories, preconditions, context key expressions, keybindings,
  palette visibility, menu group/order and enablement. Use `Action2`,
  `MenuRegistry`, `MenuService`, the view registries and editor registries
  instead of central command tables, per-feature menu switches or direct
  shell calls from extension API adapters. Context keys are updated by the
  services/events that own their state, not by the renderer.
- **Keep async behavior and ownership intact across the terminal boundary.**
  Preserve the upstream trigger, delay or debounce, cancellation, result
  ordering and consumer event. A worker, native file watcher or terminal
  process delivers a completion/readiness event to the window dispatcher;
  the owning service consumes it. A deadline queue replaces browser timers.
  The host may wait for I/O and deadlines, but never scan a list of models,
  contributions or views looking for work. Closing an owner must cancel or
  detach pending callbacks before releasing their state. Rendering consumes
  already-updated state; it is not where feature updates are discovered.
- **Keep platform adaptations at a shared boundary.** Use existing URI/path
  identity, encoding, filesystem and UI abstractions rather than comparing
  their terminal string representations or duplicating conversions in feature
  code. Isolate platform-specific behavior where upstream does, and make
  test fixtures independent of incidental OS defaults (for example line
  endings or Git configuration) without overriding the user's settings in
  the application. Tests must exercise the same contract on Linux, macOS
  and Windows.
- **Migrate without discarding behavior.** For an established deviation, split
  the work into reviewable steps that move ownership and callers together.
  Preserve existing tests, commands and observable behavior during extraction;
  add upstream cases and regressions for event ordering and disposal. When
  needed, snapshot the existing command metadata or other observable contracts
  before migration. Remove temporary import exceptions as the debt is removed.
  `zig build check-workbench` enforces the Workbench composition and import
  boundaries. Line counts are diagnostic, not acceptance criteria: legitimate
  composition, native bindings, cleanup and upstream fidelity may require more
  code. Review additions by responsibility and dependency direction, not by
  net line count. Do not move, compress or delete code merely to meet a quota.

The upstream pin is the specification, not the existing Zig shortcut. A
similar-looking terminal UI, a passing test suite, or a smaller shell file
alone does not prove fidelity. Record exact unavoidable adaptations and
remaining portable gaps separately; do not call an unported portable layer a
terminal limitation or claim the entire upstream feature is ported when only
part of it is present.

The extension gallery is an intentional product difference from upstream:
Minecode uses Open VSX's native search and identifier/version APIs rather than
the VS Code Marketplace protocol for normal gallery queries. Keep the
registry-specific adapter inside the gallery service and preserve upstream
extension-management contracts. See `docs/extension-gallery-plan.md` for the
provider decision and compatible-query fallback.

## Standalone vscode-textmate port

- `textmate/` is a standalone Zig package outside `src/` porting the
  `vscode-textmate/` submodule (currently v9.3.2). It must not import anything
  from `src/`.
- Keep upstream basenames (`matcher.ts` → `matcher.zig`) and port the upstream
  tests. See `textmate/README.md` for the source map, status, faithful-port
  rules and remaining integration work. The engine and all upstream test
  suites (including the copied `test-cases/` fixtures) are ported.
- Token indices default to native UTF-8 byte offsets (`offset_encoding = .utf8`)
  directly from Oniguruma without UTF-8↔UTF-16 conversion tables; `.utf16`
  remains available for callers that need JavaScript UTF-16 code units.
- The editor uses this package through `ITokenizationSupport` in
  `src/vs/editor/common/model/tokens/textMateTokenizer.zig` with native UTF-8
  offsets, `.emit_fonts = false` (terminal monospace grid), and incremental
  end-state reuse. The old `textmate.zig` dependency has been removed; do not
  reintroduce it.

## Standalone UI library

- `ui/` is a separate Zig package outside `src/` (a path dependency in
  `build.zig.zon`). It must not import anything from `src/`.
- There is no CSS parser, no selector engine and no HTML parser. Node styles
  are authored `Style` declarations; an unset field inherits from the parent's
  `ComputedStyle` when CSS makes the property inherited, otherwise it uses the
  initial value. A CSS class is an integer ID into the document's array-backed
  stylesheet (`ui.css.StyleTable`); `addClass`/`setClasses` pass IDs or enum
  names, never style records. See `docs/css.md`.
- Editor `.css` files are ported by hand to a sibling `*_css.zig` module with a
  disjoint `u16` class-ID range, a `Class` enum, a `styles` array and a
  `ui.css.Sheet`; register it in
  `src/vs/editor/browser/editorCss.zig`. Do not add a CSS parser or generator.
- The renderer is a double-buffered cell grid with an ANSI frame diff; see
  `docs/terminal-ui.md`. Library tests read `Window.grid()`, not ANSI strings.
- Layout runs on the derived box tree in `ui/src/layout/box.zig`, never on DOM nodes:
  viewport root, principal element boxes, anonymous inline/flex-item boxes and
  text boxes. `ui/src/layout/layout.zig` solves that tree;
  `ui/src/render/paint.zig` walks it. Geometry is queried from the box tree
  on demand through the document geometry provider.
- Invalidation is WebKit-like: DOM mutations notify the attached box tree,
  which marks boxes/tree dirty (`needs_rebuild`, `needs_layout`). Do not add a
  document-level revision or dirty flag.
- **Use TermDOM and WebKit as the reference implementations for this layer.**
  When adding or changing UI behavior, read the corresponding implementation
  and mirror its structure and rules before inventing a new one:
  - [TermDOM](https://github.com/bikeshaving/termdom) for the terminal
    pipeline: box derivation over the DOM, cell painting and paint order,
    background propagation (`setCell` keeps the existing cell background
    unless the box owns one), frame diffing, ANSI encoding and cursor
    handling.
  - [WebKit](https://github.com/WebKit/WebKit) for the browser architecture:
    the separate `Layout::Box` tree, block/inline/flex formatting contexts,
    layout invalidation and style-driven dirtying.
  Reimplement the behavior in Zig; do not copy code (TermDOM is MIT, WebKit is
  LGPL-2.1/BSD). When a terminal constraint forces a deviation (no CSS parser or
  selectors, no subpixel units, no HTML parser), state it in the file comment and in
  `docs/terminal-ui.md`. Lightpanda remains a reference for DOM linking and
  ownership only; it has no layout engine.
- Keyboard events and focus live in `ui/src/dom/event.zig`; terminal byte decoding is
  `ui/src/terminal/input.zig`. Key events capture/target/bubble and only `key_down` exists.
  Focus uses `Document.activeElement`, `Element.focusable` / `tab_index`, and
  `focus`/`blur` plus bubbling `focusin`/`focusout`; Tab is a default action,
  not a global shortcut. Keep these rules in the library, not in `src/tui/`.
- Terminal host primitives (raw mode, console writer, alt screen, SIGWINCH,
  wake signal, raw clipboard transport, terminal session, host event loop,
  terminal launcher, and generic hint overlay widget) live in `ui/src/terminal/`
  and `ui/src/widgets/`. TUI app glue (CLI entrypoint, compositor, pager,
  standalone `--preview`) stays in `src/tui/`.
  `src/vs/editor/standalone/browser/terminalEditorView.zig` is the editor view
  on the `ui` tree: it owns the retained line window and retained chrome parts
  (gutter, scrollbar, widgets, status) and drives the `ui` Surface and box tree.
  Do not rebuild the whole document per frame; `Document.clear` is only for
  document creation or reset. A viewport change must resize the `ui.Window` in
  place and discard only the line window, not the retained chrome. The read-only
  `--preview` variant is in `src/tui/preview.zig`.
- Widgets and view contributions ported from `src/vs/editor/contrib/...` build
  their view on this document; keep their model/state code upstream-shaped and
  put only the terminal DOM adaptation in the widget. Sidebar/preview/read-loop
  code must not re-implement focus or key dispatch that the library owns.
  The find contribution is the first consumer: `findState`/`findModel` are the
  model, `findWidget` is the terminal view, and `findController` wires state,
  model, widget and the view's decoration sink.
- `zig build test` builds and runs `ui/tests/tests.zig` alongside the editor tests;
  `zig build ui-test` runs the standalone library suite from the checkout root.
- Because `ui/` is a new package, it uses Zig 0.17 unmanaged `std.ArrayList`;
  the editor's `std.array_list.Managed` shim is the legacy side.

## Porting approach

1. Read the upstream implementation and its tests before writing code.
2. Port the complete portable behavior, not just the happy path.
3. Keep upstream names where practical. Use Zig naming for fields/functions
   (`snake_case`) and PascalCase for types; follow nearby code when a binding
   already exists.
4. Preserve upstream edge cases: empty selections, multi-cursor paths, mixed
   line endings, surrogate/UTF-8 boundaries, undo grouping, and option values.
5. **Port the view logic too, not just the model or controller.** When a
   contribution has browser view parts (view lines, decorations, widgets,
   overlays, hit testing, rendering decisions), port the portable view logic
   and keep its data flow, names, decoration kinds/classes, option values and
   ordering close to upstream. Browser DOM/CSS/event plumbing is replaced by
   the terminal `ui` layer; the surrounding behavior is still ported.
6. Keep the implementation close to VS Code's structure. Prefer the upstream
   pipeline over a new one: model -> view model -> line decorations -> renderer,
   or contribution -> view part -> paint. Adapt only the terminal boundary
   (cells, clipping, focus/input routing). Do not replace a portable view layer
   with an ad hoc widget just because it is shorter.
7. A view behavior may be left unported only when:
   - the terminal has no corresponding capability (for example DOM/CSS layout
     effects, subpixel rendering, browser text selection/IME); or
   - porting it would require the infrastructure of a full web browser
     (HTML/CSS parser, event loop, compositor, Web APIs), which this project
     deliberately does not have.

   State the exact reason in the file header, in `docs/design.md`, and in
   `docs/terminal-ui.md` when the limitation is in the UI library. Update the
   user-facing summary in `README.md` when the supported scope changes. Do not
   use these exceptions for work that is merely larger than expected.
8. Do not invent behavior that upstream does not have. If a shortcut or command
   is TUI-specific, say so.
9. Update `docs/design.md` when adding a contribution, changing supported
   behavior, or leaving a notable feature unported. Update `README.md` and
   `docs/usage.md` when the user-facing scope or setup changes.
10. **Port upstream event and state flows faithfully.** Do not invent a
    parallel mechanism (a revision counter, snapshot poll, dirty flag, or
    similar) when upstream already has an event or callback for the same
    transition. Port the upstream trigger, event, handler and ordering, using
    the existing ported contracts such as `ViewModelEventDispatcher` and
    `ViewEventHandler`. For example, `ViewModelImpl.setHiddenAreas` emits
    `ViewFlushedEvent`, `ViewLineMappingChangedEvent` and
    `ViewDecorationsChangedEvent`; the port must emit those events rather than
    detect the change later by comparing state. A terminal/browser adapter may
    replace the plumbing, but not the event flow itself.
11. **Do not add a polling layer.** Never add `workbench.poll*`/`editor.poll*`
    ticks, snapshot-comparison loops, revision counters or similar state
    scans to detect transitions. If the needed event surface does not exist,
    port the upstream emitter, handler and lifecycle first. The TUI read loop
    may poll file descriptors and terminal input for I/O readiness, but model,
    view, cursor or content state must be driven by the ported events.

## Fixing bugs

1. **Compare with pinned VS Code before editing.** Read the corresponding
   implementation and tests in `vscode/`. Start with the upstream file named
   in the Zig header and follow the affected code path through its callers,
   state owners and event handlers. Identify where Minecode first diverges
   and how that difference causes the reported behavior.
2. **Port the upstream implementation faithfully and literally.** Restore
   the upstream ownership, control flow, event order and lifecycle at the
   point of divergence. If a required upstream component or contract is
   missing, port it first. Limit adaptations to the following boundaries.
   - the terminal UI layer (`ui/`, `src/tui/`), which replaces the browser DOM,
     CSS and event plumbing; or
   - the UTF-16 ↔ UTF-8 boundary (token offsets, `OnigString`, string slices).

   For everything else — defaults, control flow, argument handling, event order,
   error reporting — copy upstream, including values it leaves implicit (for
   example a defaulted parameter that upstream passes as `true`).
3. **Verify the port against upstream.** Compare the changed code path
   with the pinned implementation again. Remove local workarounds that
   bypass it. In the fix summary, name the upstream files or methods,
   explain the divergence and describe any remaining differences. Document
   unavoidable terminal or encoding adaptations in the Zig file header.
4. Add a regression test that fails before the fix and passes afterward.
   Port the relevant upstream test cases where available and exercise the
   same code path that triggered the report.
5. **Prove CI fixes in CI.** A CI failure is fixed only when the fix is
   committed, pushed and the workflow run for that commit passes. Local
   `zig build test` is necessary but not sufficient: CI runs Linux, macOS and
   Windows, and platform-specific or timing-sensitive failures may not
   reproduce locally. Never report CI as fixed while the change is uncommitted,
   unpushed or its run is still in progress. Fetch `origin/main` first; if the
   remote already contains the fix, sync with it instead of pushing a duplicate.

## Faithful porting and performance ownership

- Port VS Code faithfully and literally. Keep the upstream file, type, method,
  event, dirtying and render-pipeline structure. When upstream has a `View`,
  `ViewPart`, `render()` / `_flushAccumulatedAndRenderNow()` or a view-part
  lifecycle, port that pipeline; do not replace it with a terminal-only
  `View.rebuild`, `View.resize` or similar collapsed method.
- Terminal adaptations belong at the boundary: cell-grid painting, `ui` DOM
  nodes and styles, input/focus routing and terminal capabilities. Control
  flow, state transitions, event ordering and part structure stay
  upstream-shaped.
- Performance work belongs in `ui/` as much as possible. Optimize the
  DOM/box/layout/paint/frame/ANSI primitives instead of adding caches,
  revisions, fast paths or special cases to ported editor/workbench code. An
  editor-side performance change is allowed only when it mirrors an upstream
  optimization; a verified upstream divergence must be documented in the file
  header, `docs/design.md` and `docs/terminal-ui.md` before it is relied on.
- A collapsed terminal-only renderer is debt to remove, not a pattern to
  extend. When touching one, move the behavior into the upstream-shaped
  `View`/view-part pipeline and keep only the terminal boundary adapter.

## View and rendering ports

- Port the view-side behavior as part of the contribution: decorated ranges,
  line/decoration rendering, widget layout and state, hover/selection/cursor
  paint order, hit testing and focus/input handling. A model-only port is not
  complete when upstream renders observable UI from that model.
- Keep upstream concepts and names where practical: view model, line
  decorations, inline decoration classes/kinds, `getViewLineData`, view parts,
  and contribution/view/widget boundaries. The terminal implementation may
  replace DOM nodes with `ui` nodes and CSS rules with typed class records or
  direct `Style`/cell attributes, but the decision-making logic and order
  should match.
- Reuse the existing ported layers (`viewModelDecorations`, `lineDecorations`,
  `viewLineRenderer`, the `editorBrowser` widget contracts) instead of
  inventing a parallel path. For example, bracket and find highlights go
  through model decorations and `LineDecoration.filter`/`extractWrapped`, the
  same route VS Code's ViewLine uses, before the terminal maps classes to
  cells.
- Terminal constraints are expected at the paint boundary: no CSS selectors or
  parser, no subpixel geometry, no DOM, fixed cells. Declarations do cascade
  through `ui.Style`/`ui.ComputedStyle` and typed class records; use that layer
  instead of inventing per-widget style tables. Implement the closest terminal
  rendering, document the substitution in the file header, and keep the
  upstream behavior and tests intact.
- When a view part is genuinely browser-only (full HTML/CSS engine, browser
  event loop, compositor, native selection), isolate the missing piece, port
  the portable state/commands, wire what the TUI can support, and document the
  exact gap in `docs/design.md` and `docs/terminal-ui.md`.
- Port upstream `View`/`ViewPart` orchestration (`render`,
  `_flushAccumulatedAndRenderNow`, `shouldRender`/`prepareRender`/`render`).
  Do not add a terminal-only `rebuild`/`resize` method; rendering and size
  changes flow through the upstream layout/configuration and view-event
  contracts.
- Performance optimizations go into `ui/`; a ported view must not accumulate
  non-upstream caches or fast paths. An editor-side optimization is acceptable
  only when it mirrors an upstream one.

### Porting CSS files

When a ported widget needs rules from an upstream `.css` file, port that file
by hand instead of copying the styling decisions into the widget:

1. Put the port beside the upstream CSS, with `_css.zig` appended to the
   basename: `.../viewLines/viewLines.css` ->
   `.../viewLines/viewLines_css.zig`. Start with
   `// Port of .../viewLines.css.` and list the browser-only rules that are
   omitted.
2. Assign a disjoint `u16` class-ID block in the table in `docs/css.md`.
   Export a `Class` enum whose variants are named after the CSS classes and
   whose values are `base + index`, a `styles` array in the same order, and a
   `ui.css.Sheet { .base = base, .styles = &styles }`.
3. Register the sheet in `src/vs/editor/browser/editorCss.zig`. The document
   owns the array; `Document.clear()` preserves it. Re-register a range for a
   themed sheet; do not rebuild class tables in each widget.
4. Attach rules with `Node.addClass` / `Node.setClasses` using the enum names.
   Keep inline `Style` only for computed geometry or values that cannot be a
   class rule. Class list order is the cascade order; inline style wins.
5. Resolve `var(--vscode-*)` at the TUI boundary by passing resolved colors
   into the sheet. There is no custom-property engine. Omit selectors,
   descendant matching, `!important`, media queries, animations, transitions,
   `box-sizing`, radii, shadows and unit conversion; state the omission in the
   file header and `docs/css.md`.
6. Test the registration (`editorCss.zig`), the class attachment and the
   resulting box/cell style, and keep the existing widget behavior and tests
   intact. Update `docs/css.md` and the ported-file table when adding a sheet.

## Zig conventions

- Target Zig 0.17; `zig build` must succeed without warnings.
- Pass allocators explicitly. Prefer `std.mem.Allocator` and the existing
  `std.array_list.Managed` shim unless the surrounding code already uses an
  unmanaged list.
- Every returned owned slice/map must have a clear owner and a `deinit`/`free`
  path. Use `defer` and `errdefer` for cleanup.
- Prefer `!T`, `try`, and typed errors over panics. `unreachable` is only for
  genuinely impossible enum/state branches.
- Do not add hidden global state. Services are passed through interfaces or
  owned by the editor/test.
- Never use `std.Io.Threaded.global_single_threaded`, directly or indirectly
  through a helper, including in tests and standalone packages. Do not
  introduce a global or singleton `WorkerIo` or any other global I/O handle.
  Pass `std.Io` explicitly through owner constructors or function parameters.
  Window-owned services and their clock APIs use the window's `WorkerIo`;
  native background workers use explicitly supplied or owned worker I/O (or
  `WorkerIo.Thread` for dedicated fiber-scheduled worker threads),
  and tests use `std.testing.io`.
- Keep lazy-analysis-friendly code: avoid unnecessarily forcing large
  tokenization or decoration work.
- Iterate with `zig build check` (parse + AstGen + Sema of `minecode` without
  LLVM codegen or linking, several times faster than a full build) or
  `zig build check-tests` (the same for every layer test binary). Use
  `zig build test-<layer>` (`test-base`, `test-platform`, `test-editor-core`,
  `test-editor`, `test-workbench`, `test-tui`) or the focused steps
  (`test-core`, `test-diff`, ...) instead of the full suite while developing.
  `zig build -Dfast-dev` skips DWARF, unwind tables and error tracing in Debug
  builds (~2x faster LLVM codegen); it has no source-line stack traces or lldb
  symbols, so keep plain `zig build` for debugging and CI.
  `zig build exe -Dfast-dev` installs only the binary and skips the built-in
  extension assets.
- Run `zig fmt` on changed Zig files.

### Integer indices and counts

- Prefer `usize` for indices, counts, lengths, offsets, and line or column
  numbers whose domain is nonnegative. Preserve that type throughout the call
  chain and avoid converting to `isize` just to perform arithmetic or comparisons.
- Represent a missing index or position with `?usize` and `null`. Use unsigned
  counts or exclusive bounds for traversal and cached prefixes. For binary
  searches that distinguish a match from an insertion point, return an unsigned
  index with an explicit match status.
- Use `-|` when subtraction should clamp at zero, such as a viewport's remaining
  height or a cursor moving toward its minimum. For lookups that require a
  preceding element, check that the index is greater than zero before subtracting
  one. Saturating subtraction would otherwise select the first element in place
  of an absent predecessor. For reverse iteration, start at the exclusive end
  and decrement only while the index is greater than the lower bound.
- Retain signed types for genuinely negative values, including edit deltas,
  movement directions, relative coordinates, diff diagonals, scores, and signed
  interface contracts. Apply signed deltas to unsigned positions with bounded
  arithmetic, reusing `offsetClamped` from `vs/base/common/numbers.zig` where
  clamping is intended. Convert at interface boundaries when necessary.
- When changing signed indices to unsigned, inspect every caller and preserve
  the existing semantics, including missing values and empty ranges. Check zero,
  first and last indices, out-of-range lookups, and reverse traversal with tests.

### Disk space

- Use the checkout root's `.zig-cache/` for root and standalone package builds.
  Prefer the `ui-*`, `textmate-*` and `minimist-*` steps at the root.
  When running Zig from `ui/`, `textmate/` or `minimist/`, set
  `ZIG_LOCAL_CACHE_DIR` to the absolute checkout cache path or pass
  `--cache-dir ../.zig-cache`. See `docs/usage.md` for shell examples.
- Build caches are disposable and can grow to many gigabytes. Check `df -h`
  before and after large builds, and clean the build cache before free space is
  exhausted instead of waiting for `NoSpaceLeft` or a corrupted build.
- The normal cache to remove is the workspace build cache, for example
  `.zig-cache/` (including its `global/` subdirectory); `zig-out/` and
  temporary Zig caches outside the repository are also disposable. Rebuild
  after clearing.
- Delete only build caches. Never delete source files, `zig-pkg/`, docs, or
  anything under `vscode/`, and verify the resolved path before removing a
  directory.
- Keep the Zig global cache out of the checkout root. Use the default location
  (outside the repository) or the ignored `$PWD/.zig-cache/global`. Pointing
  `ZIG_GLOBAL_CACHE_DIR` at the repository root creates the global-cache
  buckets `b/`, `h/`, `o/` and `z/` beside the sources; a single build can
  write hundreds of megabytes there.
- `b/`, `h/`, `o/` and `z/` at the root are Zig cache buckets, never source.
  Delete them if a build creates them. The root `.gitignore` ignores them as a
  safety net, not as permission to build with the cache there.
- Commit only the files that belong to the change. Do not stage with
  `git add -A`, `git add .` or `git commit -a`: a blanket add is how 3,216
  build-cache files (about 188 MB) once entered an unrelated UI commit and had
  to be purged from history. Add paths explicitly, review `git status`, and
  check `git diff --cached --stat` before committing.

## Interfaces

Zig has no `implements` keyword. Concrete types adapt to `I*` interfaces with a
single, explicit method:

```zig
pub fn interface(self: *Type) IType {
    return .{ .context = self, ... };
}
```

Rules:

- Every concrete adapter for an `I*` vtable exposes `interface()`.
- Do not introduce `toInterface`, `asInterface`, `asIFoo`, or similar variants.
- Existing call sites should use `.interface()`.
- Pure data structs (`IColorInformation`, `ISingleEditOperation`, etc.) are not
  adapters and do not need an `interface()` method.
- Interfaces store a `*anyopaque` context plus function pointers. Keep the
  context lifetime tied to the concrete object.

## Commands

Command structs implement the upstream `ICommand` contract with:

- `getEditOperations(model, builder)`
- `computeCursorState(model, helper)`
- `interface() ICommand` using `commandOf(T).of(self)`

Every ported command class must expose `interface()`. The TUI and helpers should
construct command vtable arrays with `.interface()` instead of calling
`commandOf` directly.

## Editor actions

Portable editor actions use `src/vs/editor/browser/editorExtensions.zig`:

- Keep action `id`, `label`, `description`, precondition, and keybinding
  metadata aligned with upstream.
- Implement `run` through an explicit callback or editor target.
- Register/execute through `EditorActionRegistry` when a runtime registry is
  available; otherwise expose the action from the contribution for TUI wiring.
- Do not skip an upstream action test merely because it requires a mock editor;
  adapt it to the TUI editor or a focused harness.

## Tests

### Helix and Vim regressions

- Prefer reference cassettes for Helix and Vim key sequences. Check the
  existing cases in `src/vs/editor/contrib/{helix,vim}/test/data/oracle/`
  first. Compare the seed, keys, cursor and selection direction, viewport
  and assertions before treating two cases as duplicates.
- **Always record expected states from the real reference editor.** Follow
  `scripts/oracle/README.md` to run the exact seed and keys in pinned Helix
  for Helix cases or pinned Neovim for Vim cases. When adapting a case from
  another editor, reuse the scenario and record the target editor's result.
  Never invent expected values, copy another editor's output, or derive
  expectations from Minecode. If a value cannot be observed, leave the case
  pending until the recorder can capture it.
- Local Helix captures remain candidates until the pinned GitHub Actions
  recorder verifies them. Passing local replay only shows that Minecode
  agrees with the saved recording. Resolve drift by checking the seed and
  keys and re-recording with the reference editor.
- Regenerate the index with `zig run scripts/oracle/generate_cassette_index.zig`
  and run `zig build test-oracle`. For a bug, reproduce the mismatch before
  fixing it and replay the same case afterward.
- Keep native Zig tests for contracts the recording cannot observe, such as
  service calls, clipboard contents, decorations, batched terminal input and
  internal invariants. Preserve intermediate assertions with recordings of
  the relevant key prefixes or a native test when replay cannot capture them.
  Avoid duplicating the same behavior in both suites.

### Cross-platform CI parity

- Native CI must run the same build and test targets on Linux, macOS, and
  Windows through a shared matrix. Only system dependency installation and
  platform-specific dependency paths may differ between native jobs.
- Provision the same test runtime assets on every platform, including the
  pinned Node extension host, built-in extensions, and TypeScript SDK/tsserver.
  Run the complete `zig build test` and
  `zig build test-e2e` suites; do not substitute an OS-specific test filter or
  silently skip tests due to missing bundles. A platform-specific test skip
  must correspond to a documented genuine platform limitation, not a missing
  CI setup step. Special-purpose reporting jobs are not substitutes for this
  shared native validation.

### Extension qualification

- Real Open VSX package and external language-server qualification is opt-in
  through `zig build test-gallery-extensions`, not part of regular CI. Keep
  the complete deterministic native and extension-host interoperability suites
  in CI on all three platforms.
- Test the genuine installed extension and its real language server on a
  representative project, not merely installation, activation or provider
  registration. When the server offers code actions, exercise Quick Fix,
  Refactor, and applicable source actions (such as Organize Imports or Fix All).
- Trigger refactor actions through the editor's registered action commands and
  action menu, select an actual provider result, resolve it when required, and
  verify the resulting workspace edits or command effects. Cover a real
  cross-file refactor or rename when supported; checking that an action is
  listed is not sufficient. Verify the changed text in every affected file
  and, where practical, that diagnostics or compilation reflect the change.
- Use disposable fixtures for edit-producing scenarios, or unsaved changes
  that are reverted in an existing workspace. Preserve all user source and
  working-tree edits. Record unsupported or unverified action kinds explicitly;
  do not count a missing provider or an empty action list as a passing refactor.

### Test placement

Keep the upstream file/folder structure exactly:

```text
src/vs/editor/contrib/lineSelection/browser/lineSelection.zig
src/vs/editor/contrib/lineSelection/test/browser/lineSelection.test.zig
```

Do not move a contribution test to a separate parent tree, and do not rename it
to a custom `...Tests.zig` name. When touching a legacy test that does not match
the upstream path, move and rename it to match, then register it in the owning
layer test root.

Port upstream tests completely:

- Copy every case and assertion from the upstream test file.
- Adapt browser/editor setup to the existing `TestModel`/TUI editor harness; do
  not delete assertions that are inconvenient to set up.
- Add integration tests in `src/tui/editor.zig` or `src/tui/app.zig` when the
  feature is wired into the TUI.
- Add a regression test for every bug found while porting.
- If a test exposes a latent model bug, fix the model instead of weakening the
  test.
- Use descriptive test names, including upstream test names where useful.

## Definition of done

Fast iteration while developing (`zig build check` type-checks the binary,
`zig build check-tests` type-checks every test layer, and
`zig build -Dfast-dev` produces a faster Debug binary):

```sh
zig build check
zig build check-tests
zig build test-editor   # or the layer that owns the change
```

Before reporting a port as complete:

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check <changed files>
git diff --check
```

Also verify:

- [ ] The portable upstream behavior and tests are present.
- [ ] The upstream owner, service dependencies, registration and lifecycle
      structure are preserved; new feature logic has not accumulated in the
      portable composition root or native host.
- [ ] Upstream events and asynchronous completion/cancellation drive state
      changes without a render-time or host-loop scan. Tests verify important
      transitions before a render or input event when applicable.
- [ ] View-side behavior is ported through the upstream-shaped layers, not only
      the model/controller; any terminal/browser-infrastructure exception is
      documented in the file header and `docs/design.md`.
- [ ] Ported view/render code keeps the upstream `View`/`ViewPart`/event
      structure; no terminal-only `rebuild`/`resize` method was added.
- [ ] Performance work is in `ui/` or is a documented, verified upstream
      difference.
- [ ] New public command/interface adapters use `interface()`.
- [ ] Allocations have cleanup paths.
- [ ] TUI wiring and shortcuts are documented if applicable.
- [ ] `docs/design.md` records the detailed ported scope and remaining
      limitations; the README notes the user-facing scope and limitations.
- [ ] Build caches were checked and cleaned as needed; the filesystem still has
      free space.
- [ ] The working tree contains only intentional changes.
- [ ] No build cache is staged or committed: `git diff --cached --name-only`
      lists only intended files, and the repository root has no `b/`, `h/`,
      `o/` or `z/` directory.
- [ ] For a CI fix, the fix is committed, pushed, and the CI run for that
      commit has passed (or any remaining failure is reported explicitly).
