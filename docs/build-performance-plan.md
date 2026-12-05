# Build Performance Plan

The measurements and dependency diagrams below describe the starting point.
[Implementation status](#implementation-status) records the changes and verification for each phase.

## Goal Description

`zig build` and `zig build test` are currently too slow for day-to-day iteration on this 566K-LOC Zig 0.17.1 codebase (~66–120+ s for `minecode`, 3–5 GB peak RAM, and 2+ minutes even for "focused" filtered test steps like `zig build test-core`).

This document records empirical profiling results on `aarch64-macos` (Apple Silicon, 10 cores, 16 GB RAM, Zig 0.17.1), answers the three architectural questions raised during investigation, and lays out a phased plan to speed up compilation **without changing the `src/vs/*` directory structure** that mirrors upstream VS Code.

---

## Executive Summary & Measured Baseline

### 1. Where `zig build` Time Actually Goes

Measurements on `minecode` (1,155 reachable `.zig` files / 443K LOC / 76,105 Zig functions + 10,686 C library functions in cached `.a` archives), Zig 0.17.1 on `aarch64-macos`:

| Phase / Configuration | Wall Time | User CPU | Peak Memory | `.o` / Binary Size | Notes |
|---|---:|---:|---:|---:|---|
| Cached configure (`zig build --help`) | `0.09s` | `0.04s` | — | — | Fast once `build.zig` is cached |
| Cached no-op build (`zig build --summary new`) | `0.41s` | `0.77s` | — | — | All 390+ `builtin-extensions` + C `.a` cached |
| **Frontend only (`-fno-emit-bin`)** | **`6.75s`** | `7.43s` | **`0.68 GB`** RSS | `0 MB` | Parse + AstGen + Sema + AIR of all 443K LOC |
| **`build-obj` with per-module `-fstrip -fno-error-tracing -fno-unwind-tables`** | **`31.40s`** | `31.18s` | **`2.42 GB`** | `58.7 MB` `.o` | **2.1× faster**, **-52% peak RAM** |
| **`build-obj` with per-module `-fstrip`** | **`33.53s`** | `33.03s` | **`3.00 GB`** | `67.7 MB` `.o` | **2.0× faster** (eliminates DWARF gen) |
| **`build-obj` default Debug (LLVM + DWARF)** | **`66.32s`** | `62.28s` | **`5.04 GB`** | `127.0 MB` `.o` | **100% single-threaded** (1 of 10 cores!) |
| Full `compile exe minecode` (LLVM + Mach-O link) | **`~1.5–2.5m`** | `~58–65s` | **`3–5 GB`** | `113 MB` bin | Links 123 MB of C `.a` archives |

**Key profiling takeaways:**
1. **Zig frontend (Parse + Sema) is fast (`6.75s`)** — **~90% of compile time** is **single-threaded LLVM codegen** operating on one giant 76,105-function LLVM module.
2. **DWARF debug info alone costs ~33s and ~2 GB peak RAM** (`66.3s / 5.04 GB` → `33.5s / 3.00 GB` with per-module `-fstrip`).
3. **57.9% of all Zig functions compiled by LLVM are monomorphized `std` generics**:

| Symbol Category in `minecode` (`__text`) | Functions | % of Zig fns | `__text` Size | % of Zig `__text` |
|---|---:|---:|---:|---:|
| **`zig std` generics** (`ArrayList` [11,384], `HashMap` [7,669], `ArrayHashMap` [1,853], `mem` [3,056], `fmt`, `Io`, `crypto`, …) | **44,094** | **57.9%** | **22.19 MB** | **52.8%** |
| `src/vs/workbench` | 9,364 | 12.3% | 7.02 MB | 16.7% |
| `src/vs/editor` | 8,721 | 11.5% | 4.99 MB | 11.9% |
| `src/vs/base` | 4,784 | 6.3% | 1.71 MB | 4.1% |
| `ui` + `ghostty-vt` | 2,962 | 3.9% | 2.21 MB | 5.3% |
| `src/vs/platform` | 1,890 | 2.5% | 1.13 MB | 2.7% |
| `src/tui` | 1,235 | 1.6% | 1.02 MB | 2.4% |
| `src/extensions` | 659 | 0.9% | 0.53 MB | 1.3% |
| Other Zig (`textmate`, `markdown`, `compiler_rt`, …) | ~2,396 | 3.1% | ~1.20 MB | 2.9% |
| **Total Zig recompiled by LLVM per edit** | **76,105** | **100%** | **42.00 MB** | **100%** |
| *(Pre-compiled C `.a` libs: MagickWand 36M, MagickCore 29M, jpeg 19M, sqlite 17M, tiff 8.3M, onig 5.9M, png 3.8M, wcwidth 2.1M, zlib 1.9M)* | *(10,686)* | — | *(30.43 MB)* | — |

4. **Test builds amplify the bottleneck**: **11 focused test steps** (`test-core`, `test-storage`, `test-diff`, `test-tree`, `test-vim`, `test-helix`, `test-view`, `test-cli`, `test-markdown`, `test-media-image`, `test-window-cassettes`) all reuse `tests.root_module` = `src/tests.zig` (**1,582 files / 563K LOC**) and only filter at runtime. Meanwhile `zig build test` compiles that entire 563K-LOC monolith on **1 core** instead of compiling per-layer suites in parallel.

---

### 2. Answers to the Three Investigation Questions

#### Q1: Do `src/vs/*` modules have dependency cycles compared to upstream VS Code, and how does that affect incremental builds?

**Pre-Phase 5 baseline.** For the measured graph after integration, see
[Dependency graph after Phase 5](#dependency-graph-after-phase-5).

| Layer / Sub-layer Boundary | Upstream VS Code (prod `.ts`) | Minecode (prod `.zig`) | Status |
|---|---|---|---|
| Top-level `base ← platform ← editor ← workbench` | `platform → editor`: 3 agent-host diff worker edges | **Strictly acyclic (0 reverse edges)** | Upstream also imports `platform` from `editor` |
| `editor/common → editor/browser` | 0 edges | **0 prod edges** (5 test-only edges in `viewModelImpl.zig`) | Move test helpers out of `viewModelImpl.zig` |
| `editor/browser → editor/contrib` | **0 edges (acyclic!)** | **18 prod edges** | All in `codeEditorWidgetTerminal` (commands, folding/sticky-scroll adapters); the view boundary contracts are type-erased |
| `workbench/browser → workbench/contrib` | **0 edges (acyclic!)** | **14 prod edges** | **Major divergence** (all in `editorPane` pane factories) |
| `workbench/services → workbench/contrib` | **0 edges (acyclic!)** | **4 prod edges** | **Major divergence** (all in `editorService.zig`) |
| `workbench/browser → workbench.common.main` | **0 edges** | **0 prod edges** | Matches upstream (host hook in `workbench.zig`) |
| `workbench/services → workbench/api` | **0 edges** | **0 prod edges** | Matches upstream (`api/common/extHostProxy.zig` owns the table) |
| `workbench/common → workbench/services` | Present (part of upstream core workbench SCC) | 3 prod edges | Matches upstream |
| `editor/common` component containing `languages` | 35-file SCC | 38-file SCC | Different membership, detailed below |

```mermaid
flowchart TD
    subgraph Upstream ["Upstream VS Code (clean sub-layer DAG)"]
        direction TB
        u_base["vs/base"]
        u_plat["vs/platform"]
        u_ed_c["vs/editor/common"]
        u_ed_b["vs/editor/browser"]
        u_ed_ct["vs/editor/contrib"]
        u_wb_core["vs/workbench/{common,browser,services}"]
        u_wb_ct["vs/workbench/contrib"]
        u_wb_api["vs/workbench/api"]
        u_wb_main["workbench.common.main"]

        u_plat --> u_base
        u_ed_c --> u_plat
        u_ed_b --> u_ed_c
        u_ed_ct --> u_ed_b
        u_wb_core --> u_ed_ct
        u_wb_ct --> u_wb_core
        u_wb_api --> u_wb_core
        u_wb_main --> u_wb_ct
        u_wb_main --> u_wb_api
    end

    subgraph Minecode ["Minecode before Phase 5 (collapsed sub-layer SCCs)"]
        direction TB
        m_base["vs/base"]
        m_plat["vs/platform"]
        m_ed_c["vs/editor/common"]
        m_ed_scc["49-file SCC: editor/browser <-> editor/contrib"]
        m_wb_scc["46-pkg SCC: workbench/{common,browser,services,contrib,api,main}"]

        m_plat --> m_base
        m_ed_c --> m_plat
        m_ed_scc --> m_ed_c
        m_wb_scc --> m_ed_scc
    end
```

**How cycles affect incremental compilation in Zig:**
- **Compiler-internal `-fincremental`**: Tracks dependencies at the *declaration* (Decl/Nav) level, so file-level cycles do not block it — though mega-hubs like `codeEditorWidgetTerminal.zig` (126 fan-in / 88 fan-out) and `editorPane.zig` (90 fan-out) widen invalidation blast radius.
- **Build-system artifact caching (`std.Build` — separate test binaries & static libraries)**: **Requires an acyclic DAG.**
  - Because top-level `base ← platform ← editor ← workbench` is **already a DAG**, we can immediately split tests (and clean leaf artifacts) along those boundaries right now.
  - Breaking the `editor/browser → editor/contrib` and `workbench/{browser,services} → workbench/contrib` cycles unlocks finer-grained DAG splits (`editor-core`/`editor-browser` vs `editor-contrib`; `workbench-core` vs `workbench-contrib`) and restores upstream VS Code architecture.

#### Q2: Do we use LLVM for Debug builds? Can we switch to the self-hosted backend or `-fincremental`?

- **Yes**, `minecode` uses LLVM by default on `aarch64-macos` (`zig build-exe -Odebug -target aarch64-native ...`).
- **Empirical probe on Zig 0.17.1 `aarch64-macos` (4-line hello world):**
  - Default (LLVM): `3.19s`, exit `0`.
  - `-fno-llvm` (self-hosted `aarch64` backend): ran `1m48s` and was **killed (`exit 137`, OOM/SIGKILL)** — **not usable on `aarch64-macos` in Zig 0.17.1**.
  - `-fincremental` (both `-fno-llvm` and `-fllvm`): **immediate panic `TODO(MachO2): load archive`** — Zig 0.17.1's incremental compilation only works reliably on **`x86_64-linux`** (new ELF linker); macOS Mach-O incremental (`MachO2`) is still incomplete.
- **What works TODAY on `aarch64-macos` (and Linux/Windows):**
  1. **Per-module `.strip = true` + `.error_tracing = false` + `.unwind_tables = .none` in an opt-in `-Dfast-dev` Debug mode**: **measured 2.1× faster LLVM codegen (`66.3s → 31.4s`) and -52% peak RAM (`5.04 GB → 2.42 GB`)**.
  2. **`-fno-emit-bin` (`zig build check`)**: **measured `6.75s` (9.8× faster)** for type-checking / compile feedback without invoking LLVM at all.
  3. **Opt-in `-Duse-llvm=false` for `x86_64-linux` hosts**: lets Linux developers/CI use Zig's self-hosted x86_64 backend + `-fincremental --watch` where supported, while keeping LLVM on `aarch64-macos` / Windows until Zig 0.18 ships `MachO2` + stable `aarch64` self-hosted codegen.

#### Q3: Can we split `src/` into different modules without changing the directory structure?

**Crucial Zig compiler distinction:**
- **`b.createModule(...)` (`std.Build.Module`) inside one `b.addExecutable("minecode")`**:
  - Does **NOT** create separate compilation units, separate `.o` files, or separate caches. Zig merges all imported Zig modules of an executable into **one single LLVM module** compiled on one core.
  - Also forbids relative `@import("../...")` across module roots, which would force rewriting hundreds of imports for **zero** speedup on `minecode`.
- **What DOES create parallel, cached LLVM compilation units (with ZERO directory restructuring!):**
  1. **Separate `b.addTest` executables per layer** (`base`, `platform`, `editor-core`, `editor`, `workbench`, `tui`) using tiny root aggregator files under `src/` (mirroring existing `src/watcher_tests.zig`, `src/terminal_tests.zig`, `src/json_tests.zig`). All `src/vs/*` files stay in their exact upstream paths.
  2. **Separate `b.addLibrary(.{ .linkage = .static })` artifacts across narrow C-ABI boundaries** (compiled once to `.a`, cached across edits, built in parallel on cold builds):
     - **`libghostty-vt.a`** (already built by `zig-pkg/ghostty-*/build.zig` with a stable C header `ghostty/vt.h` — only 3 files import `ghostty-vt`!).
     - Optionally **`vscode_textmate`**, **`markdown`**, and **`jsonLanguageService`** (narrow APIs that rarely change when editing workbench/TUI code).
     - *Not recommended* for `vs/base`, `vs/platform`, `vs/editor`, or `ui`: they share heavy Zig generics (`ArrayList`, `Emitter(T)`, `TextModel`, `Range`, `ui.Document`) across hundreds of call sites; forcing a C-ABI seam there would require massive invasive shims.

---

## Original scope decisions

> [!IMPORTANT]
> **1. `-Dfast-dev` default vs opt-in**
> Disabling DWARF + unwind tables + error tracing (`-Dfast-dev=true`) cuts LLVM compile time in half (`66s → 31s`) and peak RAM by 52%, at the cost of no source-line stack traces / lldb symbols in that build.
> - **Recommendation**: keep default `zig build` unchanged (full debug info for debugging & CI), and add `-Dfast-dev` (plus `-Dstrip`) for fast local iteration. Let me know if you prefer `-Dfast-dev` on by default or opt-in.

> [!IMPORTANT]
> **2. Priority & scope of Phase 4 (`libghostty-vt.a` static C-ABI boundary) and Phase 5 (internal cycle-breaking)**
> - **Phases 1–3** (`zig build check`, `-Dfast-dev`, parallel per-layer test roots, `build.zig` cleanup, and `Emitter(T)` / generic bloat reduction) deliver the largest immediate wall-time speedup with minimal risk and zero architectural churn.
> - **Phase 4** (switching `ghostty-vt` from Zig source import to its pre-built `libghostty-vt.a` C API, plus deduplicating/gating ImageMagick linking in dev) trims `minecode`'s LLVM & link payload further.
> - **Phase 5** (breaking the 49 `editor/browser → editor/contrib` and 42 `workbench/{browser,services} → workbench/contrib|main` reverse edges) restores upstream VS Code architecture and enables future `editor-browser` / `workbench-core` isolation, but is multi-PR refactoring work.

---

## Proposed Changes

Ordered from highest immediate ROI / lowest risk to deeper architectural improvements. **No `src/vs/*` files are moved or renamed in any phase.**

---

### Phase 1: Instant Build-Graph Wins (`build.zig`)

Expected impact:
- **Type-check loop**: `~120s` → **`6.75s`** (`zig build check`)
- **Full `minecode` Debug rebuild (fast-dev)**: `66s` → **`31s`** (`zig build -Dfast-dev`)
- **Binary-only install**: skips 390+ `builtin-extensions` steps during tight edit-run loops (`zig build exe`)
- **Configure overhead**: eliminates duplicate `ui` (`.ReleaseSafe` + `.Debug`) and `vscode_textmate` dependency graph evaluations

#### [MODIFY] [build.zig](file:///Users/roy/Sources/vscode-textbuffer/build.zig)

1. **Add `check` and `check-tests` no-emit steps** (Zig omits LLVM codegen and linking automatically when an artifact's binary is not installed or emitted):
   ```zig
   const check_exe = b.addExecutable(.{
       .name = "minecode-check",
       .root_module = exe.root_module,
   });
   const check_step = b.step("check", "Type-check minecode without LLVM codegen or linking (~7s)");
   check_step.dependOn(&check_exe.step);
   ```
   *(Verify in Zig 0.17.1 that `check_exe` without `installArtifact` emits `-fno-emit-bin`; if `Compile` still emits by default when not installed, pass `.root_module` with no `getEmittedBin()` consumer or set the check artifact's emit flag explicitly.)*

2. **Add `-Dfast-dev` and `-Dstrip` build options** (applied consistently across `exe.root_module` and internal Zig dependency modules when `optimize == .Debug`):
   ```zig
   const fast_dev = b.option(bool, "fast-dev", "Skip DWARF, unwind tables, and error tracing in Debug builds (~2x faster LLVM)") orelse false;
   const strip = b.option(bool, "strip", "Strip debug info from compiled Zig modules") orelse fast_dev;
   const use_llvm = b.option(bool, "use-llvm", "Override Zig's LLVM codegen backend (e.g. -Duse-llvm=false on x86_64-linux)");
   ```
   Apply `.strip = strip`, `.error_tracing = if (fast_dev) false else null`, `.unwind_tables = if (fast_dev) .none else null` on `exe.root_module`, test root modules, and forward `strip` / `fast_dev` to local path dependencies (`ui`, `vscode_textmate`, `minimist`) so LLVM doesn't still generate DWARF for imported packages. Also apply `exe.use_llvm = use_llvm;` when non-null.

3. **Add `exe` step (`zig build exe`)**:
   Install `minecode` without re-evaluating the 390+ `builtin-extensions` file install steps (`zig build` / `install` keeps installing both `minecode` and `builtin-extensions` for full compatibility).

4. **Eliminate redundant `b.dependency(...)` evaluations in `build.zig`**:
   - Reuse the already-resolved `ui_dep` and `vscode_textmate_dep` in `setupTests` instead of calling `b.dependency("ui", ...)` (line 1369) and `b.dependency("vscode_textmate", ...)` (line 1378) a second time.
   - Make `setupGalleryQualification`'s `.ReleaseSafe` `ui` dependency lazy (or share `ui_dep` when host == target and optimize matches) so `ui/build.zig` (27 example executables + ImageMagick) isn't evaluated twice during every `zig build`.

#### [MODIFY] [ui/build.zig](file:///Users/roy/Sources/vscode-textbuffer/ui/build.zig), [textmate/build.zig](file:///Users/roy/Sources/vscode-textbuffer/textmate/build.zig), [minimist/build.zig](file:///Users/roy/Sources/vscode-textbuffer/minimist/build.zig)
- Accept optional `-Dstrip` / `-Dfast-dev` build options and apply them to their exported modules so per-module `-fstrip` actually strips all Zig modules in the `minecode` compilation unit (recall our measurement showed `-fstrip` must be set on every `-M` module).
- In `ui/native/magickwand.zig`, deduplicate transitive `linkLibrary` edges so `libminecode_zlib.a` (currently linked 3×) and `libminecode_jpeg.a` (currently linked 2×) are only passed once to the linker.

---

### Phase 2: Parallel Per-Layer Test Executables (Zero Directory Changes)

Expected impact:
- **`zig build test-core` / `test-diff` / `test-storage` / `test-base` / `test-platform`**: `~2m` → **`~3–15s`** (**8×–20× faster**)
- **Cold `zig build test`**: compiles 6 smaller test binaries **in parallel across all 10 CPU cores** instead of 1 monolithic 563K-LOC LLVM module on 1 core (**~2.5×–3.5× faster wall time**, dramatically lower peak RAM per process)
- **Incremental `zig build test`**: editing `src/vs/workbench/` or `src/tui/` leaves `base_tests`, `platform_tests`, and `editor_tests` **100% cached**

Currently `src/tests.zig` aggregates 1,001 `@import`s across every layer, and 11 focused test steps (`test-core`, `test-storage`, `test-diff`, `test-tree`, `test-vim`, `test-helix`, `test-view`, `test-cli`, `test-markdown`, `test-media-image`, `test-window-cassettes`) all compile the entire 563K-LOC monolith and only pass `.filters`.

#### [NEW] Layer test roots under `src/` (following existing `src/watcher_tests.zig`, `src/terminal_tests.zig`, `src/json_tests.zig`)
- `src/base_tests.zig` — imports the 109 `src/vs/base/**` entries (links only `ui` + `sqlite` for `base/parts/storage`; zero `editor`/`workbench`/`onig`/`ghostty-vt`)
- `src/platform_tests.zig` — imports the 106 `src/vs/platform/**` entries (links `ui` + `minimist` + PTY/macOS frameworks; zero `editor`/`workbench`/`sqlite`)
- `src/editor_core_tests.zig` — imports `src/vs/editor/common/{core,diff}/**` tests (tiny ~25K-LOC root for `test-core` and `test-diff`!)
- `src/editor_tests.zig` — imports the 402 `src/vs/editor/**` entries (links `ui` + `onig` + `vscode_textmate` + `markdown` + `vscode-syntax`; zero `workbench`/`tui`/`ghostty-vt`/`sqlite`)
- `src/workbench_tests.zig` — imports the 334 `src/vs/workbench/**` entries (zero `tui`)
- `src/tui_tests.zig` — imports the 48 `src/tui/**` and `src/extensions/**` entries

#### [MODIFY] [src/tests.zig](file:///Users/roy/Sources/vscode-textbuffer/src/tests.zig) & [build.zig](file:///Users/roy/Sources/vscode-textbuffer/build.zig)
- Wire `zig build test` to run all layer test artifacts (`base_tests`, `platform_tests`, `editor_tests`, `workbench_tests`, `tui_tests`, plus existing `ui_tests`, `vscode_textmate_tests`, `minimist_tests`, `json_bench`, etc.) — preserving 100% test coverage and `-Dtest-filter` support (forwarded to every layer test step!).
- Point focused steps at their minimal owning root:
  - `test-core` & `test-diff` → `src/editor_core_tests.zig`
  - `test-storage` & `test-tree` (base tree tests) → `src/base_tests.zig` (with workbench tree consumers in `workbench_tests`)
  - `test-markdown` & `test-vim` & `test-helix` (editor-level) → `src/editor_tests.zig` (keeping window cassettes on `src/tui_tests.zig`)
  - Add new ergonomic layer steps: `zig build test-base`, `zig build test-platform`, `zig build test-editor`, `zig build test-workbench`, `zig build test-tui`.
- Keep `src/tests.zig` as a thin umbrella re-exporting the layer roots (or used by `test-e2e` / `bench-open`) so existing tools/docs referencing `src/tests.zig` don't break, and add a check in `scripts/check-workbench.zig` (or a small test) ensuring every `*.test.zig` under `src/vs/` is registered in its owning layer root.

---

### Phase 3: Reduce Generic Monomorphization Bloat (Speeds Up ALL Builds & Shrinks Binary)

Expected impact:
- Cuts **~8,000–12,000 duplicate LLVM functions** out of the 44,094 `std` generic instantiations (**~15–25% faster LLVM codegen & smaller binary across Debug and Release**, zero API breakages).

#### [MODIFY] [src/vs/base/common/event.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/base/common/event.zig)
- **Type-erase `Emitter(T)` listener storage**:
  Currently `Emitter(T)` stores `_listeners: std.array_list.Managed(?Listener)` where `Listener` depends on `T`, generating **1,923 `Emitter` functions** plus ~150 separate `std.array_list.Managed(?Listener)` monomorphizations.
  Refactor to a single non-generic `RawEmitter` storing `std.ArrayList(?RawListener)` (3 words: `{ kind, fn_ptr: *const anyopaque, ctx: ?*anyopaque }`), with `Emitter(T)` as a tiny zero-cost typed wrapper around `RawEmitter`. All `addListener`, `removeListener`, `dispose`, `listenerCount`, `hasListeners`, `deinit`, and `ArrayList` growth logic compile **once** instead of ~150 times!

#### [MODIFY] High-fan-in legacy `std.array_list.Managed` sites
- Currently `std.array_list.AlignedManaged` (6,349 functions) and `std.array_list.Aligned` (5,035 functions) coexist for many identical element types (`u8`, `[]const u8`, `Range`, `ModelDecoration`, etc.).
- Migrate the highest-impact shared containers in `src/vs/base/` and `src/vs/editor/common/` to Zig 0.17 unmanaged `std.ArrayList` (and `std.StringHashMapUnmanaged` / `std.AutoHashMapUnmanaged`), eliminating duplicate monomorphization pairs.

#### [MODIFY] [src/vs/editor/browser/widget/diffEditor/diffEditorWidget.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/editor/browser/widget/diffEditor/diffEditorWidget.zig), [src/vs/workbench/browser/parts/editor/textDiffEditor.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/workbench/browser/parts/editor/textDiffEditor.zig), [src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.zig)
- These widgets are parameterized by `comptime View: type`, yet production always passes the already-type-erased `IEditorView` (while tests instantiate a second copy with concrete `editorView.View`). Making them concrete over `IEditorView` removes duplicate monomorphizations in test binaries and simplifies signatures.

---

### Phase 4: Pre-Compiled Static Library Boundaries for Clean Leaf Dependencies

Expected impact:
- Moves infrequently-edited third-party / leaf subsystems out of `minecode`'s single LLVM module into cached `.a` archives that compile **once** and **in parallel** on cold builds.

#### [MODIFY] [build.zig](file:///Users/roy/Sources/vscode-textbuffer/build.zig) & [src/vs/workbench/contrib/terminal/browser/terminalEmulator.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/workbench/contrib/terminal/browser/terminalEmulator.zig)
- **Link `libghostty-vt.a` instead of compiling `ghostty-vt` + `uucode` Zig source inside `minecode`**:
  `zig-pkg/ghostty-*/build.zig` already builds a static archive (`dep.artifact("ghostty-vt-static")`) with a stable C header (`include/ghostty/vt.h`). Only 3 files in `src/` import `ghostty-vt`. First verify whether the C API covers all operations `terminalEmulator.zig` uses; if so, switch to the static library (or wrap the exact Zig calls in a thin local `libghostty_vt_shim.a` built by `b.addLibrary(.static)` so `ghostty-vt` + `uucode` compile once into `.a` and never recompile on `minecode` edits!).
  *(Note: a thin local `b.addLibrary(.static)` wrapper around `ghostty-vt`, `vscode_textmate`, or `markdown_zig` achieves the exact same `.a` caching even when calling Zig APIs internally!)*

#### [MODIFY] [ui/build.zig](file:///Users/roy/Sources/vscode-textbuffer/ui/build.zig) (Optional Dev Flag)
- Investigate an optional `-Dmagickwand=false` (stub image decoder) for fast non-image dev/test loops so `ui` consumers don't link 96 MB of ImageMagick `.a` archives (`MagickWand`, `MagickCore`, `jpeg`, `tiff`, `png`, `zlib`) when testing text-only editor/workbench features. Default stays `true` (full image support).

---

### Phase 5: Break Non-Upstream Sub-Layer Cycles & Extend `check-workbench`

Expected impact:
- Eliminates the 49-file `editor/browser ↔ editor/contrib` SCC and the 46-package `workbench` SCC, restoring upstream VS Code's internal DAG without changing any directory paths.
- Enables future isolated test roots (e.g., `editor-browser` without `editor-contrib`; `workbench-core` without `workbench-contrib`) and reduces incremental Sema invalidation blast radius once Zig's `MachO2` / `-fincremental` lands.

Execute in 4 small, independently reviewable PRs (matching the pattern of `docs/editor-workbench-boundary-plan.md`):

1. **Clean `editor/common` (5 test-only edges → 0)**:
   - Move the `Fixture` and browser-view tests from [viewModelImpl.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/editor/common/viewModel/viewModelImpl.zig#L619-L933) to `src/vs/editor/test/browser/viewModel/viewModelImpl.test.zig` (or `editor/test/common/...`).
2. **Invert `workbench/browser → workbench.common.main.zig` (1 edge → 0)**:
   - Remove `@import("../workbench.common.main.zig").registerMenus(...)` from [workbench.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/workbench/browser/workbench.zig#L94); invoke `workbench.common.main.registerMenus(...)` from the composition entry point (`workbenchWindow.zig` / `workbench.common.main.zig`), matching upstream `workbench.common.main.ts`.
3. **Break `editor/browser → editor/contrib` (49 edges → 0)**:
   - Split [editorCss.zig](file:///Users/roy/Sources/vscode-textbuffer/src/vs/editor/browser/editorCss.zig) (10 edges): keep core `editor/browser` sheets in `editorCss.zig`; move contrib sheet registration to `editor/contrib/editorContribCss.zig` (or register each sheet when its contribution initializes).
   - Decouple `codeEditorWidgetTerminal.zig` (17), `codeEditorWidgetTerminalInput.zig` (6), `diffEditorWidget.zig` (8), `view.zig`/`margin.zig`/`terminalViewHost.zig`/`terminalEditorView.zig` (8) via `IEditorContribution` registry / service interfaces (matching upstream `codeEditorWidget.ts` where `editor/browser` never imports `editor/contrib`).
4. **Break `workbench/{browser,services} → workbench/contrib` (34 edges)**:
   - Decouple `editorPane.zig` (20 edges) and `editorService.zig` (7 edges) via `editorPaneRegistry.zig` and `EditorInput` factories/descriptors registered by each contrib (`files`, `mediaPreview`, `multiDiffEditor`, `extensions`, `preferences`, `terminal`, `markdown`, `searchEditor`, `webviewPanel`).
   - Register quick-access providers (`quickaccess.zig`, 3 edges) from `workbench.common.main.zig`.
   - The `services → api` boundary is now clean: the generated protocol identifiers and unsupported-actor fallback live in `api/common/extHostProxy.zig` and are injected into the extension host manager and RPC protocol.
5. **Enforce in [scripts/check-workbench.zig](file:///Users/roy/Sources/vscode-textbuffer/scripts/check-workbench.zig)**:
   - Add sub-layer boundary checks (`editor/common ↛ editor/browser`, `editor/browser ↛ editor/contrib`, `workbench/{browser,services} ↛ workbench/contrib`, `workbench/browser ↛ workbench.common.main.zig`) with a shrinking exception file so regressions cannot creep back in.

---

## Verification Plan

### Benchmark Matrix (Record Before & After Each Phase)

Measure on a clean local cache (and warm incremental single-line edit in `src/tui/workbenchWindow.zig` and `src/vs/editor/common/core/range.zig`):

```bash
# 1. Type-check only (Phase 1)
time zig build check

# 2. Full minecode binary: default vs fast-dev vs exe-only (Phase 1, 3, 4)
time zig build
time zig build exe -Dfast-dev

# 3. Focused test targets (Phase 2)
time zig build test-core
time zig build test-storage
time zig build test-diff
time zig build test-base
time zig build test-platform
time zig build test-editor

# 4. Full test suite: cold & incremental after 1-line edit in src/tui/ (Phase 2, 3)
time zig build test

# 5. Binary & symbol count audit (Phase 3, 4)
ls -lh zig-out/bin/minecode
nm -n zig-out/bin/minecode | grep -E ' [tT] ' | wc -l

# 6. Dependency boundary enforcement (Phase 5)
zig build check-workbench
```

### Automated Regression Checks

After every phase:
- `zig build` (default Debug, full debug info intact)
- `zig build -Dfast-dev` (smoke-test running `zig-out/bin/minecode --version`)
- `zig build check`
- `zig build check-workbench`
- `zig build test` (verify total executed test count matches baseline — zero dropped tests when splitting `src/tests.zig`!)
- `zig build test-watcher`
- `zig build test-terminal`
- `zig build test-json`

---

## Implementation Status

Implemented on `aarch64-macos` (Zig 0.17.1) in the `build-performance`
worktree. Measurements are Debug, warm caches unless noted.

### Phase 1 — landed

- `zig build check` compiles `minecode` with `-fno-emit-bin` (Zig omits the
  binary when no step consumes it): **12.2 s cold / 0.7 s warm**, ~0.86 GB
  peak RSS. No LLVM codegen or linking.
- `zig build check-tests` type-checks all six layer test binaries: **8.2 s
  cold / 0.7 s warm** with cached C archives and dependencies.
- After a real edit to `vs/editor/common/core/range.zig`, `zig build check`
  takes **6.5 s** (683 MB peak) and `zig build check-tests` **7.3 s**
  (708 MB), confirming the plan's type-check-loop target.
- `-Dfast-dev` (implies `-Dstrip`, `error_tracing = false`,
  `unwind_tables = .none`) is forwarded to `ui`, `vscode_textmate`, `minimist`,
  `markdown`, `vscode-syntax`, `ghostty-vt`, `sqlite` and every generated test
  root. `-Dstrip` is independent so full debug info stays the default.
- `-Duse-llvm=<bool>` overrides the codegen backend on `minecode` and every
  test artifact.
- `zig build exe` installs only the binary; `zig build` / `install` still stage
  the built-in extension assets.
- `setupTests` reuses the already-resolved `ui_tests` module and the
  `vscode_textmate` module instead of evaluating those dependencies a second
  time.
- `zig build test-watcher` and `zig build test-terminal` had regressed on
  `main` (the watcher root was missing the `ui` module and the terminal root
  the `sqlite` module); both roots are wired again.
- The `ui/native/magickwand.zig` `linkLibrary` dedupe was evaluated and left
  unchanged: the repeated `libminecode_zlib.a` / `libminecode_jpeg.a` entries
  are the edges of `png` and `tiff`, which must both follow their own
  dependencies on a single-pass static link. Removing them would break link
  order; dependency *evaluation* is already deduplicated by `std.Build`.

### Phase 2 — landed

- `src/tests.zig` is now an umbrella that re-exports six layer roots:
  `src/base_tests.zig`, `src/platform_tests.zig`, `src/editor_core_tests.zig`,
  `src/editor_tests.zig`, `src/workbench_tests.zig` and `src/tui_tests.zig`.
  Test files keep their upstream paths; only the registration file moved.
- `zig build test` compiles and runs those roots as separate binaries in
  parallel. `zig build test-<layer>` runs one of them. The focused steps point
  at the minimal owning roots (`test-core`/`test-diff` →
  `editor_core_tests`; `test-storage` → base + platform; `test-tree` → base +
  workbench; `test-vim`/`test-helix` → editor + workbench + tui; ...); filters
  are still compile-time, so each focused step only lowers the matched tests.
- `zig build check-workbench` now also fails when a `*.test.zig` file under
  `src/` is not reachable from any test root, so a new suite cannot silently
  stop running.
- The decoration-visibility model test registers a deterministic
  comment/string tokenizer instead of relying on another test having
  registered the TextMate tokenizer process-wide.

Per-layer measurements (`zig build test-<layer>`, cold compile + run):

| Layer | Compile | Tests run | Peak RSS |
|---|---:|---:|---:|
| `base` | 8 s | 475 | 1.0 GB |
| `platform` | 12 s | 760 | 1.0 GB |
| `editor-core` | 6 s | 513 | 0.9 GB |
| `editor` | 27 s | 2,219 | 2.8 GB |
| `workbench` | 54 s | 2,445 | 3.0 GB |
| `tui` | 1 min | 2,195 | 3.9 GB (5 min run) |

The `tui` suite is the slowest by far (about five minutes of wall time, with 86
skips). A monolithic `zig build test` baseline was also still inside those
terminal-workbench suites after several minutes, so this is a pre-existing
runtime cost of those integration tests rather than a consequence of the
split. They now run in their own binary instead of blocking the editor and
workbench suites.

Focused steps are the biggest win: a cold `zig build test-core test-diff
test-storage` now takes **5.2 s total** (3 s + 3 s + 2 s filtered compiles,
208 tests) versus a full `src/tests.zig` compile per step before.

A complete `zig build test` (six layer binaries plus the standalone
ui/textmate/minimist/json suites) took **412 s** wall, 564 s user CPU and
**4.07 GB** peak RSS, with 8,491 passed / 116 skipped. Almost all of that wall
time is the `tui` integration suite (5 min); the other five binaries compile
and run in parallel.

`zig build exe -Dfast-dev` measured **30.1 s** wall / 29 s compile / 2.56 GB
peak RSS (84 MB binary), matching the plan's 31.4 s / 2.42 GB target. The
default `zig build` measures **56.7 s** / 4.5 GB / 112 MB binary.

### Phase 3 — implemented for repository-owned collections

- **`Emitter(T)` listener storage is type-erased** (`src/vs/base/common/event.zig`):
  every emitter now shares one non-generic `RawEmitter` holding
  `Managed(?RawListener)`, so list growth, delivery and listener bookkeeping
  compile once instead of once per payload type. `Emitter(T)` adds only the
  typed trampoline. `eventVoid` keeps accepting runtime function pointers
  (Zig 0.17 function values are comptime-only; the trampoline calls through a
  cast pointer without loading the function type). The base, platform,
  editor-core, editor and workbench layers pass unchanged.
- **The diff widgets are concrete over `IEditorView`.** `DiffEditorWidget`,
  the multi-diff widget, its item template and the workbench diff panes were
  parameterized by `comptime View: type`, but production always passed the
  type-erased `IEditorView`; now they are plain structs and tests recover the
  concrete terminal view from the interface context. This removes the second
  widget monomorphization from test binaries.
- **The first group of hot element types uses unmanaged storage.** Whole-type migrations
  replaced every `std.array_list.Managed` site (including aliases) for
  `Position`, `FoldRange`, `UnchangedRegion`, `LineRangeMapping`,
  `ModelDeltaDecoration`, `Range`, `OffsetRange`, `LineRange`, `Selection`,
  `MenuEntry`, `Activity`, `CustomLine`, `ResolvedKeybindingItem`,
  `TreeEntry`, `glob.ExcludeEntry`, `QuickPickItem`, `ScannedExtension`,
  `ModelLineProjection`, `EditorWhitespace`, `InlineDecoration`,
  `TerminalInstance`, `IHoverPart`, `LineDecoration`, `Span`, `Watcher`,
  `Pane`, `FolderMatch`, `TextEditInfo`, `IRenderedHoverPart`, `TokenPacked`
  (including the nested optional per-line lists) and the shape of the generic
  `LanguageFeatureRegistry(T)` and `BaseEdit(T)` storage. The latter two made
  the largest cuts because they removed one family per instantiation. The
  earlier Debug binary measured 3,993 managed-list symbols, down from 6,017.
- Project-owned lists of `u8`, `usize`, `[]u8` and `[]const u8` now use
  `std.ArrayList`. Byte strings transfer existing buffers when the destination
  allocator matches and copy before releasing the source when it differs.
- Search, piece-tree, multi-cursor, Vim, Helix and word-highlighter paths
  share the unmanaged `FindMatch` contract. The model owns the allocator
  used for results and regex captures. The word highlighter copies positions
  into the caller's allocator and releases the model results.
- The deferred content emitter takes ownership of raw and content change
  lists, including the text for each affected line. Merging preserves
  ownership of both inputs until the combined lists have been allocated.
  Fast and slow listeners receive the same batch.
- Zig 0.17.1 defines the array payload of `std.json.Value` as
  `std.json.Array`, an alias for `std.array_list.Managed(Value)`.
  JSON producers use the standard alias. Removing that family would require
  replacing the standard JSON value representation or changing the toolchain.
  Linked dependencies can also instantiate their own byte and index lists.

### Phase 4 — implemented

- **`zig build -Dmagickwand=false` landed.** The ImageMagick/zlib/libpng/libjpeg/
  libtiff static archives are replaced by `ui/native/magickwand_stub.zig`. PNG
  pass-through still works; other formats report `UnsupportedFormat`, image
  tests skip, and `zig build -Dmagickwand=false` type-checks. The default keeps
  the full decoder.
- **Ghostty compiles into `libghostty_vt_shim.a`.** The archive owns the
  pinned parser, render state, mode-sensitive input encoders and stream
  handlers for terminal replies and host events. Application and test roots
  link the archive through `terminalVtAbi.zig`. A workbench repaint reads
  resolved cells in spans of up to 128 and copies multi-scalar graphemes into
  caller-provided UTF-8 storage. The two components share the same Zig
  toolchain for the window’s injected allocator and I/O interfaces.
- **Cache reuse and runtime measurements.** On ARM64 macOS with Zig 0.17.1
  Debug, a terminal client edit rebuilt the terminal test binary and reused
  the archive. A 160 × 48-cell viewport of styled ASCII with one prompt
  edit per frame measured **428 µs/frame** with the source import and
  **319 µs/frame** with the archive. These are medians of five runs of
  1,000 frames after 50 warmup frames, using the real renderer and cell
  grid. The same workload with `-Ofast` measured **35.7 µs/frame** before
  and **33.0 µs/frame** after across seven paired runs. Both measure cell
  painting plus the small parser update. The benchmark excludes PTY input
  and ANSI frame emission.
- **Target coverage.** `zig build test-terminal` exercises the native
  boundary, including resolved styles, wide glyphs spanning row chunks,
  combining marks and synchronized output. Application type checks and
  archive compilation passed for `x86_64-linux-gnu` and
  `x86_64-windows-gnu` with `-Dmagickwand=false`. The archive also compiled
  for `x86_64-windows-msvc`.

### Phase 5 — implemented

The editor composition entry point, `src/vs/editor/editor.all.zig`, registers
the built-in contributions for standalone, split and embedded editors. The
widget supplies model, language-service and window lifecycle events. Folding
owns its per-model listeners, provider cancellation, deadline, cursor
adjustment and view-state memento. The margin consumes its fold-control
projection. Command implementations and their registrations live with their
contributions.

Workbench pane factories resolve inputs through `EditorPaneRegistry`.
Search, terminal, settings, extensions, image and multi-diff register factories
at composition time. The Markdown contribution owns its preview surface,
retargeting and editor/preview toggle. The editor group and opening service
use the mounted controls and input lifetimes supplied by those owners.

The remaining 36 production import exceptions have been removed. The
architecture checker also enforces the editor composition boundary. The six
layer test roots and focused test steps still discover the contribution and
widget suites.

### Dependency graph after Phase 5

The audit compared Minecode `e72bcb6d` with the pinned VS Code checkout
`e31c2e52`. An edge is one distinct importing file and imported file, both
under `src/vs`. The scan resolved Zig file imports and upstream TypeScript
and JavaScript imports and re-exports, including type references and literal
dynamic imports. It excluded test paths, fixtures, Zig inline tests and
recognized test-only helpers and aliases.

Both trees have zero direct imports from `editor/common` to `editor/browser`,
from `editor/browser` to `editor/contrib`, and from either `workbench/browser`
or `workbench/services` to `workbench/contrib`. Minecode's
`zig build check-workbench` passed with zero production sub-layer exceptions.
Other boundaries still differ.

| Importer → target | Minecode | VS Code | Source of the difference |
| --- | ---: | ---: | --- |
| `workbench.common.main → editor/contrib` | 40 | 0 | Minecode registers editor services, actions and configuration directly in workbench startup. Upstream imports `editor.all` there. |
| Workbench files → `editor.all` | 8 | 1 | Minecode has two browser callers, five contribution callers and one service caller that construct editors or install their contributions. Upstream's single caller is `workbench.common.main`. |
| `workbench/contrib → workbench/api` | 11 | 0 | Vim and Helix account for eight edges. Bulk edits, remote tunnels and terminal suggestions account for one each. |
| `workbench/common → editor/browser` | 2 | 0 | `FileEditorInput` imports the terminal widget's concrete `Editor`, and `TextResourceEditorInput` imports its `EditorDocument`. |
| `platform → editor` | 0 | 3 | Upstream's agent-host diff worker imports the default line-diff implementation and two explicit types. |

Two file-level cycles show where ownership differs even within otherwise
similar layers. A strongly connected component (SCC) is a group of files
that can all reach one another by following imports.

- **Editor panes and history.** Minecode's pane restoration holds a concrete
  `HistoryService`. The service imports the pane's `Tab` type back. Both
  belong to a seven-file SCC. The corresponding upstream files each sit
  outside any multi-file SCC. [Pane restoration](../src/vs/workbench/browser/parts/editor/editorPane.zig) · [History service](../src/vs/workbench/services/history/browser/historyService.zig)
- **Language providers and text models.** Minecode's `languages.zig` imports
  the concrete `TextModel`, which imports `LanguageIdCodec` back. Both belong
  to a 38-file SCC. Upstream providers use `model.ITextModel`. Upstream
  `languages.ts` belongs to a 35-file SCC and the concrete `textModel.ts`
  belongs to a separate 19-file SCC. [Zig language contracts](../src/vs/editor/common/languages.zig) · [Zig text model](../src/vs/editor/common/model/textModel.zig) · [Upstream language contracts](../vscode/src/vs/editor/common/languages.ts)

Restricting both endpoints to the **1,029 module paths present in both
trees** leaves 3,590 direct imports in common, 1,952 unique to Minecode and
6,986 unique to upstream. These counts compare source dependencies. The
build measurements below track recompilation separately.

### Dependency graph alignment follow-up

The production import scan compares the working tree with Minecode
`fab0690d`. The upstream reference remains VS Code `e31c2e52`. The checker
counts distinct source and target pairs and excludes test files, fixtures
and imports inside Zig test blocks.

| Dependency | Before | Current | Target |
| --- | ---: | ---: | ---: |
| Workbench composition → editor contributions | 40 | 0 | 0 |
| Workbench → `editor.all.zig` | 8 | 1 | 1 |
| Workbench contributions → workbench API | 11 | 0 | 0 |
| Workbench common → editor browser | 2 | 0 | 0 |
| Workbench browser → editor contributions | 36 | 1 | ≤ 3 |
| Workbench services → editor contributions | 1 | 0 | 0 |

The seven files in the pane and history cycle now each form a singleton
component. The former 38-file language and model component split into a
13-file language-contract component and a 21-file concrete-model component.
The browser editor contract, extension registry, code editor service and
concrete code editor widget each form a singleton. The view, scrollbar,
margin, content widgets and view zones are also singletons. The remaining
workbench browser import connects editor status to indentation, as upstream
does. The boundary checker enforces the singleton and language/model
separation checks with zero production sub-layer exceptions.

The native CI boundary step and `zig build test` run the checker on the
checkout and on small generated Zig trees. These fixtures cover allowed
imports, a missing or misplaced editor composition import, direct imports
of concrete implementations, and cycles through intermediate files. Each
negative case checks the diagnostic for the dependency it introduced.

### Build measurements

Measured on ARM64 macOS with Zig 0.17.1, default Debug settings and full
image support. The baseline is `f6a3e803`. Both source snapshots used the
same isolated directory and dependency caches. After building each snapshot,
the same one-line edit changed “this document” to “that document” in the
“No link provider” message in `src/tui/workbenchWindow.zig`. Each step was
timed once on the shared machine. The edited executable build reused
`libghostty_vt_shim.a` in the final snapshot.

| Measurement | Baseline | After |
| --- | ---: | ---: |
| Wall time for `zig build check` after edit | 7.38 s | 5.08 s |
| Wall time for `zig build exe` after edit | 66.91 s | 60.21 s |
| Unstripped Debug executable size | 129,134,200 bytes | 130,066,328 bytes |
| Text symbols in executable | 94,922 | 96,258 |
| Text symbols containing `array_list.AlignedManaged(` | 3,980 | 3,786 |

The symbol comparison used `nm -n` on each unedited executable and counted
local and global text symbols (`t` and `T`). The following counts include
only methods whose names start with the specified managed list type.

| Managed list element type | Baseline | After |
| --- | ---: | ---: |
| `u8` | 31 | 14 |
| `usize` | 25 | 9 |
| `[]const u8` | 22 | 9 |
| `[]u8` | 22 | 0 |
| `FindMatch` | 11 | 0 |
| `ModelContentChange` | 11 | 0 |
| `ModelRawChange` | 10 | 0 |
| `InternalModelContentChange` | 7 | 0 |
| `std.json.Value` | 16 | 16 |

Inspection of calls in the linked ARM64 executable traced the remaining
primitive methods to Zig’s JSON scanner, static parser and `BitStack`.
The 16 `std.json.Value` methods serve the standard JSON array representation
used by both the parser and Minecode’s JSON producers.

### Verification

The combined native `test`, `test-watcher`, `test-terminal`, `test-json`,
`check`, `check-tests` and `check-workbench` run passed all 139 steps. Its
uncached suites reported 8,734 passes and 121 skips. The remaining suites
reused successful results. The final image open/reload check passed all four
selected tests.

Both default Debug and fast-dev installations completed all 399 build steps
on ARM64 macOS. Both executables reported version 0.4.0. The Node
extension-host interoperability suite passed 43 tests and skipped the two
external Zig extension/ZLS qualification cases. Linux GNU and Windows GNU
application and test-root checks each completed 90 steps with
`-Dmagickwand=false`.

Comparing the Zig test-runner metadata across the native roots accounted for
all 6,098 distinct baseline tests. The 57 widget tests and 24 view and
controller fixtures that changed owner each matched a test at its new
location. Splitting those dependencies also removed copies of the same tests
from the workbench and TUI binaries. All 48 named benchmark cases remained
registered across the six benchmark targets.
