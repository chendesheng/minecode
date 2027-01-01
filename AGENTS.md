This repository is a Zig 0.17 port of VS Code's editor, platform and workbench.
Upstream sources live at `vscode/src/vs/...` and `vscode/extensions/...`. Never
edit upstream files; port behavior into this repository instead.

Submodules (shallow):
- `vscode/` (VS Code 1.147.0, `e31c2e52f563620846caab877103f630ea361b9c`) and
  `vscode-textmate/` (v9.3.2, `5fc1758043624ace930a2b417259852e534668d8`): init
  with `git submodule update --init --depth 1`. Do not bump in unrelated
  changes (the extension-host protocol table and port inventory are tied to
  `vscode/`).
- `helix/` (Helix 25.07.1, `a05c151bb6e8e9c65ec390b0ae2afe7a5efd619b`): oracle
  source for Helix cassettes only (not a port target, never edited or built
  locally). Init only for cassette work
  (`git submodule update --init --depth 1 helix`); CI initializes only needed
  submodules. Bump together with `scripts/oracle/helix/record.patch` and
  committed cassettes.

## Git, commits & releases

- **Atomic commits**: one logical change per commit; do not bundle unrelated
  refactors or formatting.
- **Conventional Commits**: `<type>(<optional-scope>): <imperative description>`
  using `feat`, `fix`, `refactor`, `docs`, `test`, `chore`, `style`, `perf`, or
  `ci`. Subject: imperative, lowercase, no trailing period, <=50 chars. Optional
  body after a blank line, wrapped at 72 chars (*what* and *why*, not *how*).
  Breaking changes: `!` before `:` and a `BREAKING CHANGE:` footer.
- **Explicit staging**: never use `git add -A`, `git add .` or `git commit -a`.
  Stage paths explicitly and check `git status` and `git diff --cached --stat`.
- **Releases**: trust the passing GitHub Actions Release workflow for SHA-256
  verification; do not re-download published archives or checksums locally.

## Source & test layout

- Mirror upstream paths exactly: `src/vs/` mirrors `vscode/src/vs/` (`base`,
  `platform`, `editor`, `workbench`) and `src/extensions/` mirrors
  `vscode/extensions/`, changing only `.ts` to `.zig`. TUI-only code belongs in
  `src/tui/`. `src/vs/` must not import `src/tui/`.
- Standalone packages outside `src/` must not import `src/`: `ui/` (path
  dependency in `build.zig.zon`) and `textmate/` (ports `vscode-textmate/`
  v9.3.2).
- Start ported files with ``// Port of `src/vs/.../file.ts`.`` and document any
  deliberate Zig/terminal adaptations and remaining gaps in the header. Do not
  edit the root `README.md` unless explicitly asked.
- Keep tests at their upstream `test/.../*.test.zig` paths (never relocate or
  rename to `...Tests.zig`; migrate legacy paths when touching them) and
  register each test file in its owning layer root so `zig build test` discovers
  it:
  - `src/base_tests.zig`: `vs/base`
  - `src/platform_tests.zig`: `vs/platform`
  - `src/editor_core_tests.zig`: `vs/editor/common/{core,diff}`
  - `src/editor_tests.zig`: rest of `vs/editor`
  - `src/workbench_tests.zig`: `vs/workbench` and `json_tests.zig`
  - `src/tui_tests.zig`: `tui/`, `extensions/`, terminal workbench suites
  - `src/tests.zig` is only the E2E/benchmark umbrella;
    `zig build check-workbench` fails on any unreachable `*.test.zig`.

## Architecture & faithful porting

The pinned upstream commit is the specification, not existing Zig shortcuts.
Preserve how VS Code is structured, not just similar terminal output.

- **Composition & host boundary**: `src/vs/workbench/browser/workbench.zig`
  (`workbench.ts`) owns startup, layout, registries, context keys, listeners,
  parts, notifications and restoration; `layout.zig` and registered parts own
  layout; `workbench.common.main.zig` assembles contributions. Features live in
  their upstream contribution, service or extension and never depend on concrete
  Workbench or native window types. `src/tui/app.zig`, `workbench.zig`,
  `workbenchWindow.zig` and `workbenchServices.zig` handle only the event loop,
  native rendering/input and concrete bindings—keep feature state and policy out
  of them, and keep `IWorkbenchHost` narrow.
- **Services, registries & lifecycle**: port `I*Service` contracts,
  `ServiceCollection`, `InstantiationService`, `ServicesAccessor`, startup
  barriers (`Ready`, `Restored`, `Eventually`), and owner-scoped disposal.
  Explicit Zig factories replace TS decorators, not the dependency graph. Fresh
  and restored windows share construction/mounting. Register commands, menus,
  keybindings, views and editors via `Action2`, `MenuRegistry`, `MenuService`
  and upstream registries—preserving IDs, labels, categories, preconditions,
  context keys, ordering and enablement. Owning services update context keys,
  never the renderer.
- **Events & async—no polling**: port upstream triggers, debounces,
  cancellation, ordering and events (`ViewModelEventDispatcher`,
  `ViewEventHandler`, e.g. `ViewModelImpl.setHiddenAreas` emitting flush,
  line-mapping and decoration events). Native workers/watchers/terminals deliver
  readiness events to the dispatcher; a deadline queue replaces browser timers;
  closing an owner cancels/detaches pending callbacks. Never add `poll*` ticks,
  revision counters, snapshot comparisons or render-time scans.
- **View & rendering pipeline**: port the full view layer alongside models and
  controllers—`View`, `ViewPart`, `render()` / `_flushAccumulatedAndRenderNow()`,
  `viewModelDecorations`, `lineDecorations` (`LineDecoration.filter` /
  `extractWrapped`), `viewLineRenderer`, `getViewLineData`, `editorBrowser`
  widgets, hit testing and paint order. Do not collapse rendering into
  terminal-only `View.rebuild`/`View.resize` helpers (remove such debt when
  touching it). Adapt only the terminal (`ui/`, `src/tui/`) and UTF-16↔UTF-8
  boundaries; omit a view behavior only when the terminal lacks the capability.
- **Completeness & edge cases**: read upstream source and tests first. Port
  complete behavior—empty selections, multi-cursor, mixed line endings,
  surrogate/UTF-8 boundaries, undo grouping, defaults and options. Keep upstream
  names (Zig `snake_case` / `PascalCase`). Do not invent non-upstream behavior
  (mark TUI-specific shortcuts explicitly). Record adaptations and portable gaps
  separately.
- **Performance ownership**: put performance work in `ui/` (DOM/box/layout/
  paint/diff/ANSI), not non-upstream caches or fast paths in ported editor or
  workbench code. An editor-side optimization is allowed only if it mirrors
  upstream (document any verified divergence in the file header and
  `ui/README.md`).
- **Platform & migrations**: isolate platform differences at shared URI/path,
  encoding, FS and UI boundaries. When migrating an established deviation, move
  ownership and callers together, preserve observable contracts/tests, remove
  temporary import exceptions, and judge by responsibility rather than line
  count (`zig build check-workbench` enforces boundaries).
- **Extension gallery exception**: Minecode intentionally uses Open VSX's native
  search and identifier/version APIs instead of the VS Code Marketplace
  protocol; keep this adapter inside the gallery service while preserving
  upstream extension-management contracts.

## Fixing bugs

1. Read the pinned `vscode/` implementation and tests first; trace callers,
   state owners and event handlers to identify the first divergence.
2. Restore upstream ownership, defaults (including implicit ones), control flow,
   event order, error handling and lifecycle literally—porting missing
   prerequisites first. Restrict adaptations to the `ui/`/`src/tui/` and
   UTF-16↔UTF-8 boundaries.
3. Re-verify against upstream, remove bypassing workarounds, name the upstream
   files/methods and divergence in the summary, and document unavoidable
   adaptations in the file header.
4. Add a regression test that fails before and passes after, porting relevant
   upstream test cases.
5. **Prove CI fixes in CI**: fetch `origin/main` first so you don't push a
   duplicate; a CI bug is fixed only after commit, push and a green workflow run
   across Linux, macOS and Windows.

## Standalone UI library (`ui/`)

- **Architecture**: double-buffered cell grid + ANSI frame diff (`ui/README.md`;
  library tests read `Window.grid()`, not ANSI). Layout runs on the derived box
  tree (`ui/src/layout/box.zig`, `layout.zig`, `render/paint.zig`), never on DOM
  nodes; geometry comes from the geometry provider. Invalidation is WebKit-like
  (`needs_rebuild`, `needs_layout` on boxes—no document-level dirty flag or
  revision).
- **References**: mirror [TermDOM](https://github.com/bikeshaving/termdom) (MIT)
  for terminal box derivation, cell paint order, background propagation
  (`setCell`), frame diff, ANSI and cursor; mirror
  [WebKit](https://github.com/WebKit/WebKit) (LGPL-2.1/BSD) for `Layout::Box`,
  block/inline/flex contexts and invalidation; Lightpanda for DOM
  linking/ownership only. Reimplement in Zig; do not copy code. Document
  terminal-forced deviations in file headers and `ui/README.md`.
- **Events, focus & host**: `ui/src/dom/event.zig` owns `key_down`
  capture/target/bubble and focus (`Document.activeElement`,
  `Element.focusable`/`tab_index`, `focus`/`blur`/`focusin`/`focusout`, Tab as
  default action); `ui/src/terminal/input.zig` decodes bytes; host primitives
  and generic overlays live in `ui/src/terminal/` and `ui/src/widgets/`. Keep
  focus and key dispatch in `ui/`, not `src/tui/`. Widgets keep upstream-shaped
  models/controllers with thin terminal DOM views (e.g.
  `findState`/`findModel`/`findWidget`/`findController`).
- **Styling & porting CSS**: no CSS/HTML parser, selector engine or custom
  property engine. `Style` inherits CSS-inherited properties from parent
  `ComputedStyle`; classes are integer IDs in `ui.css.StyleTable`. Port needed
  upstream `.css` files by hand to sibling `*_css.zig` files
  (`// Port of .../foo.css.`):
  1. Reserve a disjoint `u16` range in `docs/css.md`; export `Class` enum
     (`base + index`), matching `styles` array and `ui.css.Sheet`.
  2. Register in `src/vs/editor/browser/editorCss.zig` (`Document.clear()`
     preserves it; re-register a range for themes).
  3. Attach via `Node.addClass`/`setClasses` (cascade = list order; inline
     `Style` wins and is only for computed geometry).
  4. Resolve `var(--vscode-*)` at the TUI boundary; omit selectors, `!important`,
     media queries, animations, transitions, `box-sizing`, radii, shadows and
     unit conversion (document omissions in header and `docs/css.md`).
  5. Test registration, attachment and computed style; update `docs/css.md` and
     the ported-file table.

## Zig conventions

- Target Zig 0.17 with zero warnings; run `zig fmt` on changed files.
- Use `std.ArrayList(T).empty` and pass the same `std.mem.Allocator` explicitly.
  Every owned slice/map needs a clear owner and `deinit`/`free` via
  `defer`/`errdefer`.
- Prefer `!T`, `try` and typed errors; reserve `unreachable` for genuinely
  impossible branches. Keep code lazy-analysis-friendly.
- **No global state or global I/O**: pass services and `std.Io` explicitly.
  Never use `std.Io.Threaded.global_single_threaded` or a global/singleton
  `WorkerIo` (including in tests and standalone packages). Use the window's
  `WorkerIo` for window services/clocks, explicit/owned worker I/O or
  `WorkerIo.Thread` for native workers, and `std.testing.io` in tests.
- **Integer indices & counts**: prefer `usize` for nonnegative indices, counts,
  lengths, offsets, lines and columns; preserve it across call chains. Use
  `?usize` for missing positions and explicit match status for binary searches.
  Use `-|` only when clamping at zero; check `index > 0` before looking up a
  predecessor; reverse-iterate from exclusive end while `> lower_bound`. Keep
  signed types for deltas, directions, relative coords, diff diagonals, scores
  and signed contracts, reusing `offsetClamped` (`vs/base/common/numbers.zig`)
  for clamped signed offsets. Audit callers and boundary cases (0, first/last,
  empty, out-of-range, reverse) when converting signed to unsigned.
- **Interfaces & commands**: concrete `I*` vtable adapters expose a single
  `pub fn interface(self: *Type) IType { return .{ .context = self, ... }; }`
  (never `toInterface`/`asInterface`/`asIFoo`); call sites use `.interface()`.
  Pure data structs are exempt. Keep `*anyopaque` context lifetime tied to the
  concrete object. Every `ICommand` implements `getEditOperations(model, builder)`,
  `computeCursorState(model, helper)` and `interface() ICommand` via
  `commandOf(T).of(self)`.
- **Build caches & disk space**: share the root `.zig-cache/` via root
  `ui-*`/`textmate-*`/`minimist-*` steps (or `ZIG_LOCAL_CACHE_DIR` /
  `--cache-dir ../.zig-cache` from subpackages). Keep the Zig global cache
  outside the checkout root or in `$PWD/.zig-cache/global`—never at the repo
  root (delete any accidental root `b/`, `h/`, `o/`, `z/` buckets). Check
  `df -h` around large builds and clear `.zig-cache/` or `zig-out/` before
  running out of space; never delete source files, `zig-pkg/`, docs or
  `vscode/`.

## Tests

- **Upstream & integration tests**: port every case and assertion from upstream
  test files, adapting setup to `TestModel`/the TUI harness without dropping
  assertions. Keep fixtures independent of OS defaults (line endings, Git
  config). Fix latent model bugs instead of weakening tests. Add TUI integration
  tests (`src/tui/editor.zig` or `app.zig`) and regression tests for bugs.
- **Helix & Vim oracle cassettes**: prefer cassettes in
  `src/vs/editor/contrib/{helix,vim}/test/data/oracle/`. Always record expected
  states from the real pinned editor (Helix or Neovim) per
  `scripts/oracle/README.md`—never invent expectations, copy another editor or
  derive from Minecode (leave unobservable cases pending). Local Helix captures
  stay candidates until verified by the pinned GitHub Actions recorder. Update
  the index with `zig run scripts/oracle/generate_cassette_index.zig` and run
  `zig build test-oracle`. Use native Zig tests for contracts replay cannot
  observe (services, clipboard, decorations, batched input, invariants) without
  duplicating coverage.
- **Cross-platform CI parity**: run the same build and full `zig build test` +
  `zig build test-e2e` suites across Linux, macOS and Windows in a shared matrix
  with identical assets (Bun 1.5+ preferred / Node.js fallback, built-in
  extensions, TypeScript SDK/tsserver). Never add OS-specific filters or silent
  skips for missing setup; skips require a documented genuine platform limit.
- **Extension qualification**: opt-in via `zig build test-gallery-extensions`
  (not regular CI). Test real installed extensions and language servers on
  representative projects: trigger Quick Fix, Refactor and source actions
  (Organize Imports, Fix All) via registered commands/menus, resolve and apply
  workspace edits (including cross-file refactor/rename where supported), and
  verify edited files and diagnostics/compilation. Use disposable fixtures or
  revert unsaved edits; record unsupported action kinds explicitly (empty lists
  do not pass).

## Build commands & definition of done

Fast dev iteration (`check`/`check-tests` skip LLVM codegen/linking; `-Dfast-dev`
skips DWARF/unwind/error traces for ~2x faster codegen; `exe -Dfast-dev` skips
built-in extension assets):

```sh
zig build check
zig build check-tests
zig build test-<layer>   # test-base|platform|editor-core|editor|workbench|tui
```

Before reporting work complete (use plain `zig build` without `-Dfast-dev`):

```sh
zig build
zig build test --summary all
zig build check-workbench
zig fmt --check <changed files>
git diff --check
```

Checklist:
- [ ] Portable upstream behavior, view layer (`View`/`ViewPart`/events) and
      tests are ported without polling scans or terminal-only `rebuild`/`resize`.
- [ ] Upstream ownership, services, registries and lifecycle are preserved; host
      and composition roots stay free of feature logic.
- [ ] Performance work lives in `ui/` or is a documented upstream match;
      allocations clean up cleanly; adapters use `interface()`.
- [ ] Adaptations/gaps are documented in file headers; root `README.md` is
      untouched unless requested.
- [ ] Disk/caches checked; only intended paths are staged
      (`git diff --cached --name-only`) and no root `b/`, `h/`, `o/`, `z/` cache
      dirs exist.
- [ ] CI fixes are committed, pushed and verified green in CI.
