# Upstream Dependency Graph Alignment Plan

This plan builds directly on the [Dependency graph after Phase 5](build-performance-plan.md#dependency-graph-after-phase-5) audit in [build-performance-plan.md](build-performance-plan.md) and the top-level ownership rules in [editor-workbench-boundary-plan.md](editor-workbench-boundary-plan.md).

Phase 5 eliminated all production sub-layer exceptions checked by `zig build check-workbench` (`editor/common ↛ editor/browser`, `editor/browser ↛ editor/contrib`, `workbench/{browser,services} ↛ workbench/contrib`, `workbench/browser ↛ workbench.common.main`, `workbench/services ↛ workbench/api`). This document lays out a concrete, phased refactoring plan to close the **remaining structural and cycle divergences** between Minecode (`fab0690d`) and the pinned upstream VS Code tree (`e31c2e52`), without breaking the `src/vs/*` upstream directory mirror.

---

## 1. Current Baseline vs. Upstream VS Code

Re-measured at Minecode `fab0690d` against pinned upstream VS Code `e31c2e52`. Production edges count distinct `(importer, target)` pairs under `src/vs/`, excluding test paths, fixtures, and Zig inline `test` blocks (top-level imports used exclusively inside inline `test` blocks are noted separately).

### 1.1 Sub-layer boundary comparison

| Importer → Target | Minecode (`fab0690d`) | Upstream (`e31c2e52`) | Target | Plan Phase |
|---|---:|---:|---:|---|
| `workbench.common.main → editor/contrib` | **40** | **0** | **0** | [Phase 1](#phase-1-consolidate-editor-composition-behind-editoreditorallzig) |
| `workbench/** → editor.all` (excl. `workbench.common.main`) | **8 prod** *(+6 test-only top-level)* | **0** *(only `workbench.common.main` imports `editor.all`)* | **0** *(1 total from `workbench.common.main`)* | [Phase 1](#phase-1-consolidate-editor-composition-behind-editoreditorallzig) |
| `workbench/contrib → workbench/api` | **11** | **0** | **0** | [Phase 2](#phase-2-eliminate-workbenchcontrib--workbenchapi-edges-11--0) |
| `workbench/common → editor/browser` | **2** | **0** | **0** | [Phase 3](#phase-3-decouple-workbenchcommon-from-editorbrowser-2--0) |
| `workbench/browser → editor/contrib` | **36** | **3** | **≤ 3** *(upstream-verified only)* | [Phase 6A](#phase-6a-reduce-workbenchbrowser--editorcontrib-36--3) |
| `workbench/services → editor/contrib` | **1** | **3** | **0** *(optional)* | [Phase 6A](#phase-6a-reduce-workbenchbrowser--editorcontrib-36--3) |
| `platform → editor` | **0** | **3** *(agent-host diff worker only)* | **0** *(keep as-is)* | [Intentional non-divergences](#63-intentional--expected-differences-do-not-change) |
| `workbench/api → workbench/contrib` | **48** | **274** | Expected direction | [Intentional non-divergences](#63-intentional--expected-differences-do-not-change) |
| `workbench/common → workbench/services` | **5** | **19** | Expected direction | [Intentional non-divergences](#63-intentional--expected-differences-do-not-change) |

### 1.2 Strongly connected component (SCC) comparison

| Component / Key Files | Minecode (`fab0690d`) | Upstream (`e31c2e52`) | Target | Plan Phase |
|---|---|---|---|---|
| `editorPane.zig` & `historyService.zig` | **7-file SCC** (`editorGroupView`, `editorPane`, `editorPaneRegistry`, `editorPart`, `multiEditorTabsControl`, `textEditor`, `historyService`) | **Acyclic** (SCC size 1 for both `editorPane.ts` and `historyService.ts`) | **Acyclic (1)** | [Phase 4](#phase-4-break-the-7-file-editor-pane--historyservice-scc) |
| `editor/common/languages.zig` & `editor/common/model/textModel.zig` | **38-file merged SCC** (`languages/*`, `tokens/*`, `languageService`, `textModel`, `bracketPairs*`, `pieceTree*`) | **Two separate SCCs**: 35-file contracts SCC (`languages.ts`) & 19-file model SCC (`textModel.ts`), separated by `ITextModel` | **Separated by `ITextModel`** | [Phase 5](#phase-5-split-the-38-file-editorcommon-scc-along-itextmodel) |
| `editor/browser/editorBrowser.zig` & `codeEditorWidgetTerminal.zig` | **23-file SCC** (`editorBrowser`, `editorExtensions`, `codeEditorService`, `view`, `viewParts/*`, `codeEditorWidgetTerminal`, `diffEditor/*`) | **Acyclic** (SCC size 1 for `editorBrowser.ts` and `codeEditorWidget.ts`; only `diffEditor` has a 14-file internal SCC) | **Follow-up**: break via `ICodeEditor`/`IDiffEditor` | [Phase 6B](#phase-6b-break-the-23-file-editorbrowser-scc) |

### 1.3 Target dependency shape

```mermaid
flowchart TD
    subgraph Target ["Target Minecode DAG (matching upstream VS Code)"]
        direction TB
        base["vs/base"]
        plat["vs/platform"]
        ed_c_iface["vs/editor/common contracts\n(model.ITextModel, languages, tokens)"]
        ed_c_impl["vs/editor/common/model\n(TextModel, pieceTree, bracketPairs)"]
        ed_b["vs/editor/browser\n(editorBrowser, editorExtensions, CodeEditorWidget)"]
        ed_ct["vs/editor/contrib"]
        ed_all["vs/editor/editor.all.zig\n(single editor composition root)"]
        wb_c["vs/workbench/common\n(EditorInput, abstract contracts)"]
        wb_s["vs/workbench/services\n(HistoryService, TextFileEditorModel, EditorService)"]
        wb_b["vs/workbench/browser\n(EditorPart, EditorGroupView, EditorPane)"]
        wb_ct["vs/workbench/contrib"]
        wb_api["vs/workbench/api"]
        wb_main["vs/workbench/workbench.common.main.zig"]
        exts["src/extensions/*\n(git, markdown, vim, helix, ...)"]

        plat --> base
        ed_c_iface --> plat
        ed_c_impl --> ed_c_iface
        ed_b --> ed_c_impl
        ed_ct --> ed_b
        ed_all --> ed_ct
        ed_all --> ed_b

        wb_c --> ed_c_impl
        wb_s --> wb_c
        wb_b --> wb_s
        wb_b --> ed_b
        wb_ct --> wb_b
        wb_ct --> ed_ct
        wb_api --> wb_ct
        wb_api --> wb_s
        wb_main --> ed_all
        wb_main --> wb_ct
        wb_main --> wb_api
        exts --> wb_api
    end
```

---

## 2. Execution Order & Principles

1. **Land in small, independently reviewable PRs**, ordered from lowest blast radius / highest boundary clarity to deepest type-signature refactoring:
   - **Phase 1**: Editor composition behind `editor.all.zig` (clears 40 + 14 edges).
   - **Phase 2**: `workbench/contrib ↛ workbench/api` (clears 11 edges).
   - **Phase 3**: `workbench/common ↛ editor/browser` (clears 2 edges + bonus `services/*/common ↛ editor/browser` cleanup).
   - **Phase 4**: Break the 7-file `editorPane` ↔ `historyService` SCC.
   - **Phase 5**: Split the 38-file `languages` ↔ `textModel` SCC via `ITextModel`.
   - **Phase 6**: Follow-up alignments (`workbench/browser → editor/contrib` and `editor/browser` 23-file SCC).
   - **Phase 7**: Lock every closed boundary and SCC invariant in [check-workbench.zig](../scripts/check-workbench.zig).
2. **Preserve behavior and test coverage at every commit.** Do not drop commands, change Command Palette ordering, break standalone editor construction, or hide tests behind relaxed registration checks.
3. **Update `scripts/check-workbench.zig` immediately at the end of each phase** rather than waiting until the end of the project, so closed edges cannot regress while later phases are in flight.

---

## Phase 1: Consolidate Editor Composition Behind `editor/editor.all.zig`

**Goal:**
- `workbench.common.main.zig → editor/contrib/*`: **40 → 0**
- `workbench.common.main.zig → editor/editor.all.zig`: **0 → 1**
- All other `workbench/** → editor/editor.all.zig`: **8 production (+6 top-level test-only) → 0**

**Upstream reference:** [vscode/src/vs/editor/editor.all.ts](../vscode/src/vs/editor/editor.all.ts) is the sole aggregation point for `coreCommands`, `codeEditorWidget`, `diffEditor.contribution`, and every `editor/contrib/*` module. [vscode/src/vs/workbench/workbench.common.main.ts](../vscode/src/vs/workbench/workbench.common.main.ts#L8) imports `../editor/editor.all.js` once; no other workbench file imports `editor.all.ts` or registers editor-contrib actions directly.

### 1A. Move editor registrations from `workbench.common.main.zig` into `editor.all.zig`

Currently [workbench.common.main.zig](../src/vs/workbench/workbench.common.main.zig) directly imports **40** `editor/contrib/*` files (plus `editor/browser/coreCommands.zig`, `editor/browser/widget/diffEditor/diffEditor.contribution.zig`, `editor/common/services/textResourceConfigurationService.zig`, and `editor/common/config/editorConfigurationSchema.zig`) across five functions:

| `workbench.common.main.zig` function | Current direct `editor/contrib/*` imports | Target owner in `editor.all.zig` |
|---|---|---|
| `createServices` (L7–14) | `outlineModel.zig`, `codeLensCache.zig` *(plus `textResourceConfigurationService.zig`)* | `editor_all.registerServices(&services)` |
| `registerAccessibleViews` (L16–21) | `hoverAccessibleViews.zig` | `editor_all.registerAccessibleViews(registry)` |
| `registerConfigurations` (L43–62) | `codeActionContributions.zig` *(plus `editorConfigurationSchema.zig`)* | `editor_all.registerConfigurations(registry)` |
| `registerActions` (L153–293) | `toggleTabFocusMode`, `cursorUndo`, `clipboard`, `caretOperations`, `transpose`, `wordOperations`, `wordPartOperations`, `findController`, `suggestController`, `comment`, `linesOperations`, `insertFinalNewLine`, `lineSelection`, `multicursor`, `tokenization`, `bracketMatching`, `smartSelect`, `formatActions`, `indentation`, `wordHighlighter`, `inPlaceReplace`, `folding`, `stickyScrollActions`, `anchorSelect`, `codelensController`, `codelens`, `getHover`, `goToSymbol`, `codeAction` *(plus `coreCommands`, `diffEditor.contribution`)* | `editor_all.registerActions(registrar)` |
| `registerEditorNavigationActions` (L297–313) | `goToCommands`, `hoverActions`, `gotoError`, `snippetController2`, `codeActionContributions`, `messageController`, `parameterHints`, `rename` | `editor_all.registerNavigationActions(registrar, navigation_host)` |

**Key boundary constraint:** `src/vs/editor/editor.all.zig` **must not** import `src/vs/workbench/browser/commands.zig` (`CommandRegistry`).

**Design:**
1. Define a minimal `ActionRegistrar` value-interface in `src/vs/platform/actions/common/actions.zig` (or `src/vs/editor/browser/editorExtensions.zig`, depending only on `platform/actions`, `platform/commands`, and `platform/instantiation`):
   ```zig
   pub const ActionRegistrar = struct {
       context: *anyopaque,
       instantiation: *InstantiationService,
       menus: *MenuRegistry,
       commands: *platform_commands.CommandRegistry,
       register_action: *const fn (*anyopaque, *InstantiationService, Action2) anyerror!void,
       register_editor_action: *const fn (*anyopaque, *InstantiationService, Action2) anyerror!void,

       pub fn registerAction(self: ActionRegistrar, action: Action2) !void {
           return self.register_action(self.context, self.instantiation, action);
       }
       pub fn registerEditorAction(self: ActionRegistrar, action: Action2) !void {
           return self.register_editor_action(self.context, self.instantiation, action);
       }
   };
   ```
2. Add `CommandRegistry.actionRegistrar(self, instantiation)` in [commands.zig](../src/vs/workbench/browser/commands.zig).
3. Move the five editor registration blocks into [editor.all.zig](../src/vs/editor/editor.all.zig):
   - `registerServices(services: *ServiceCollection) !void`
   - `registerAccessibleViews(registry: *AccessibleViewRegistry) !void`
   - `registerConfigurations(registry: *ConfigurationRegistry) !void`
   - `registerDiffEditorActions(registrar: ActionRegistrar) !void` (so diff actions and `toggleTabFocusMode` retain their exact position in the Command Palette before `toggleWordWrap`, matching existing palette snapshot tests)
   - `registerActions(registrar: ActionRegistrar) !void` (for `coreCommands` through `wordHighlighter.navigation_actions`)
   - `registerNavigationActions(registrar: ActionRegistrar, navigation: *anyopaque, ...) !void` (taking `editor_all.SymbolNavigationActionHost` — re-exported from `editor.all.zig` so `workbench.common.main.zig` never imports `editor/contrib/gotoSymbol/browser/goToCommands.zig` directly).
   - Note on `registerEditorNavigationActions`: `quick_access.actionDescriptor()` (`workbench/contrib/codeEditor/browser/quickaccess/gotoSymbolQuickAccess.zig`) is a workbench contribution and stays in `workbench.common.main.zig`, registered right between the `navigation` actions and `hover_actions` (either by splitting `registerNavigationActions` into `registerSymbolNavigationActions` + `registerPostExtensionEditorActions`, or passing an optional `between_hook` callback so palette ordering stays byte-for-byte identical).
4. Replace all 40 `editor/contrib/*` imports in [workbench.common.main.zig](../src/vs/workbench/workbench.common.main.zig) with a single `const editor_all = @import("../editor/editor.all.zig");`.

### 1B. Remove the 8 production (+6 test-only) `workbench/** → editor.all.zig` edges

Why do workbench files currently import `editor.all.zig`? Because [editor.all.zig](../src/vs/editor/editor.all.zig#L42-L141) exports 11 `create*` wrapper functions solely to pass `editor_all.installContributions` into `Editor.createInternal(installContributions, ...)`, and diff widgets pass `editor_all.installContributions` into `DiffEditorWidget.createWithModelSources`.

**Exact 8 production callers today:**
1. [workbench/browser/parts/editor/editorPane.zig:10](../src/vs/workbench/browser/parts/editor/editorPane.zig#L10) (`createWithLanguageCatalogFromLoadedText`, `createViewFromDocument`, `createFromText`)
2. [workbench/browser/parts/editor/textDiffEditor.zig:7](../src/vs/workbench/browser/parts/editor/textDiffEditor.zig#L7) (`editor_all.installContributions`)
3. [workbench/contrib/accessibility/browser/accessibleView.zig:11](../src/vs/workbench/contrib/accessibility/browser/accessibleView.zig#L11) (`createViewFromDocument`)
4. [workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig:13](../src/vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig#L13) (`createViewFromDocument`, `createFromLoadedText`)
5. [workbench/contrib/markdown/browser/markdownPreview.zig:19](../src/vs/workbench/contrib/markdown/browser/markdownPreview.zig#L19) (`createFromText`)
6. [workbench/contrib/multiDiffEditor/browser/multiDiffEditor.contribution.zig:11](../src/vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.contribution.zig#L11) (`editor_all.installContributions`, `createViewFromDocument`)
7. [workbench/contrib/searchEditor/browser/searchEditorInput.zig:5](../src/vs/workbench/contrib/searchEditor/browser/searchEditorInput.zig#L5) (`createFromTextWithOptions`)
8. [workbench/services/editor/browser/editorService.zig:5](../src/vs/workbench/services/editor/browser/editorService.zig#L5) (`createFromTextWithOptions`, `createViewFromDocument`, `createWithLanguageCatalogFromLoadedText`)

**Exact 6 test-only top-level callers today** (only referenced inside `test "..."` blocks):
1. [workbench/api/browser/extensionHostAdapter.zig:10](../src/vs/workbench/api/browser/extensionHostAdapter.zig#L10)
2. [workbench/api/browser/mainThreadDocumentsAndEditors.zig:10](../src/vs/workbench/api/browser/mainThreadDocumentsAndEditors.zig#L10)
3. [workbench/browser/parts/editor/editorStatus.zig:13](../src/vs/workbench/browser/parts/editor/editorStatus.zig#L13)
4. [workbench/contrib/codeEditor/browser/outline/documentSymbolsOutline.zig:18](../src/vs/workbench/contrib/codeEditor/browser/outline/documentSymbolsOutline.zig#L18)
5. [workbench/contrib/markdown/browser/scrolling.zig:8](../src/vs/workbench/contrib/markdown/browser/scrolling.zig#L8)
6. [workbench/services/language/common/markdownLanguageFeatures.zig:23](../src/vs/workbench/services/language/common/markdownLanguageFeatures.zig#L23)

**Design (mirroring upstream `EditorExtensionsRegistry`):**
1. In [editorExtensions.zig](../src/vs/editor/browser/editorExtensions.zig), port `EditorExtensionsRegistry`'s default contribution registration slot:
   ```zig
   pub const ContributionInstaller = *const fn (*Editor) anyerror!void;

   pub const EditorExtensionsRegistry = struct {
       var default_installer: std.atomic.Value(?ContributionInstaller) = .init(null);

       pub fn registerDefaultContributions(installer: ContributionInstaller) void {
           default_installer.store(installer, .release);
       }

       pub fn getDefaultInstaller() ?ContributionInstaller {
           return default_installer.load(.acquire);
       }
   };
   ```
   *(This holds only a static `comptime` function pointer — zero heap allocation, thread-safe, idempotent, matching upstream `EditorExtensionsRegistryImpl`'s module singleton in [vscode/src/vs/editor/browser/editorExtensions.ts](../vscode/src/vs/editor/browser/editorExtensions.ts).)*
2. Add a `contributions: ContributionsMode = .registered` option on `Editor.CreateOptions` (`.registered` calls `EditorExtensionsRegistry.getDefaultInstaller()` if set; `.none` skips contributions for isolated `editor/browser` unit tests; `.custom(fn)` allows explicit override).
3. Move the 11 `create*` convenience constructors from `editor.all.zig` onto `Editor` in [codeEditorWidgetTerminal.zig](../src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig) (using `options.contributions`), and make `DiffEditorWidget.createWithModelSources` default to `EditorExtensionsRegistry.getDefaultInstaller()`.
4. Call `editor_all.registerBuiltInContributions()` once during workbench bootstrap inside [workbench.common.main.zig](../src/vs/workbench/workbench.common.main.zig) (and from `editor_all.zig` helpers used by standalone editor tests).
5. Switch all 8 production workbench callers from `editor_all.create*` / `editor_all.installContributions` to `Editor.create*` / default installer. Move the 6 test-only `const editor_all = @import(...)` declarations inside their inline `test` blocks (or remove them once `Editor.create*` works with registered contributions).
6. **Enforce in `check-workbench.zig`:** add rule forbidding `workbench.common.main → editor/contrib` and forbidding `workbench/{browser,services,contrib,api,common} → editor.all`.

**Verification for Phase 1:**
- `zig build check-workbench`
- `zig build test-editor test-workbench test-tui`
- Verify Command Palette snapshot / order tests pass unchanged.

---

## Phase 2: Eliminate `workbench/contrib → workbench/api` Edges (11 → 0)

**Goal:** `workbench/contrib → workbench/api`: **11 → 0** (matching upstream VS Code's `0`).

Upstream VS Code enforces a strict one-way dependency here: `workbench/api` adapts `workbench/contrib` for extensions (**274** edges in `api → contrib`), and `workbench/contrib` **never** imports `workbench/api` (**0** edges).

The 11 Minecode edges fall into three clean groups:

### 2A. UTF-16 position helpers (2 edges → 0)

- [workbench/contrib/bulkEdit/browser/bulkTextEdits.zig:24](../src/vs/workbench/contrib/bulkEdit/browser/bulkTextEdits.zig#L24) → `workbench/api/common/positionConverter.zig`
- [workbench/contrib/terminalContrib/suggest/browser/terminalSuggestAddon.zig:10](../src/vs/workbench/contrib/terminalContrib/suggest/browser/terminalSuggestAddon.zig#L10) → `workbench/api/common/positionConverter.zig`

**Fix:** [positionConverter.zig](../src/vs/workbench/api/common/positionConverter.zig) is a 3-line re-export of [base/common/utf16Position.zig](../src/vs/base/common/utf16Position.zig). Import `base/common/utf16Position.zig` directly in both files.

### 2B. Remote `TunnelView` (1 edge → 0)

- [workbench/contrib/remote/browser/tunnelView.zig:5](../src/vs/workbench/contrib/remote/browser/tunnelView.zig#L5) → `workbench/api/common/extensionApi.zig`

Currently `TunnelView` takes `*const api.IExtensionContext` solely for `commands.register`, `window.setMessage`, and `allocator`, and is wired inside [builtinExtensionHost.zig:57](../src/vs/workbench/api/browser/builtinExtensionHost.zig#L57).

**Upstream reference:** [vscode/src/vs/workbench/contrib/remote/browser/tunnelView.ts](../vscode/src/vs/workbench/contrib/remote/browser/tunnelView.ts) is a normal workbench contribution using `Action2`, `ICommandService`, `IQuickInputService`, `ITunnelService`, and `INotificationService` — never the extension API.

**Fix:**
1. Refactor `TunnelView` to depend on `CommandRegistry` (or `Action2` descriptors + `platform/commands`), `INotificationService` (or narrow message callback matching other workbench views), `*QuickInputService`, and `*TunnelService`.
2. Register `remote.tunnel.forwardCommandPalette` and `remote.tunnel.closeCommandPalette` from [workbench.common.main.zig](../src/vs/workbench/workbench.common.main.zig) (matching upstream `remote.contribution.ts`), and remove the `TunnelView` construction from `builtinExtensionHost.zig`.

### 2C. Built-in Vim and Helix extensions (8 edges → 0)

- [workbench/contrib/vim/browser/vimExtension.zig:8-9](../src/vs/workbench/contrib/vim/browser/vimExtension.zig#L8-L9) → `api/common/extensionApi.zig`, `api/browser/modalHostAdapter.zig`
- [workbench/contrib/vim/browser/vimRuntime.zig:9-10](../src/vs/workbench/contrib/vim/browser/vimRuntime.zig#L9-L10) → `api/common/extensionApi.zig`, `api/browser/builtinExtensionHost.zig`
- [workbench/contrib/helix/browser/helixExtension.zig:8-9](../src/vs/workbench/contrib/helix/browser/helixExtension.zig#L8-L9) → `api/common/extensionApi.zig`, `api/browser/modalHostAdapter.zig`
- [workbench/contrib/helix/browser/helixRuntime.zig:9-10](../src/vs/workbench/contrib/helix/browser/helixRuntime.zig#L9-L10) → `api/common/extensionApi.zig`, `api/browser/builtinExtensionHost.zig`

**Why these edges exist:** Neither `workbench/contrib/vim` nor `workbench/contrib/helix` exists in upstream VS Code. As their own headers note (`"Built-in Vim/Helix extension adapter"`), these four files are **product-specific built-in extensions** that consume `extensionApi.zig` and `BuiltinExtensionHost` — and their sole production caller is [src/tui/app.zig](../src/tui/app.zig#L26-L27). Other built-in extensions that consume `extensionApi.zig` (such as [src/extensions/references-view/referencesView.zig](../src/extensions/references-view/referencesView.zig) and [src/extensions/tunnel-forwarding/portForwarding.zig](../src/extensions/tunnel-forwarding/portForwarding.zig)) already live under `src/extensions/`.

**Recommended design (Option A — move to `src/extensions/`):**
1. Move:
   - `src/vs/workbench/contrib/vim/browser/{vimExtension.zig,vimRuntime.zig}` → `src/extensions/vim/src/`
   - `src/vs/workbench/contrib/vim/test/browser/*` → `src/extensions/vim/test/`
   - `src/vs/workbench/contrib/helix/browser/{helixExtension.zig,helixRuntime.zig}` → `src/extensions/helix/src/`
   - `src/vs/workbench/contrib/helix/test/browser/*` → `src/extensions/helix/test/`
2. Update imports in [src/tui/app.zig](../src/tui/app.zig#L26-L27), [src/tui_tests.zig](../src/tui_tests.zig#L32-L39), and remove the redundant imports from [src/workbench_tests.zig](../src/workbench_tests.zig#L289-L291) (note `AGENTS.md`: `src/tui_tests.zig` owns `extensions/` tests).
3. Update `build.zig` focused test filters (`test-vim`, `test-helix`, `test-window-cassettes`) if any paths changed, and document the relocation in [docs/vim.md](vim.md) and [docs/helix.md](helix.md).

*(Alternative Option B, if keeping them under `workbench/contrib/`: replace `extensionApi`/`BuiltinExtensionHost`/`modalHostAdapter` with direct workbench services — `CommandRegistry`, `StatusbarPart`, `IEditorService`, `IConfigurationService`, `IHistoryService`. Option A is cleaner because it preserves their built-in-extension isolation and requires zero behavior changes.)*

4. **Enforce in `check-workbench.zig`:** add `workbench_contrib => to == .workbench_api` to `subLayerViolation`.

**Verification for Phase 2:**
- `zig build check-workbench`
- `zig build test-vim test-helix test-window-cassettes test-terminal test-workbench test-tui`

---

## Phase 3: Decouple `workbench/common` from `editor/browser` (2 → 0)

**Goal:** `workbench/common → editor/browser`: **2 → 0** (matching upstream VS Code's `0`), while simultaneously cleaning up `workbench/services/*/common → editor/browser` for text file & model resolution.

**Current 2 edges:**
1. [workbench/common/editor/textResourceEditorInput.zig:6](../src/vs/workbench/common/editor/textResourceEditorInput.zig#L6) → `codeEditorWidgetTerminal.zig` (`EditorDocument`)
2. [workbench/common/editor/fileEditorInput.zig:16](../src/vs/workbench/common/editor/fileEditorInput.zig#L16) → `codeEditorWidgetTerminal.zig` (`Editor`)

**Upstream reference:** [vscode/src/vs/workbench/common/editor/textResourceEditorInput.ts](../vscode/src/vs/workbench/common/editor/textResourceEditorInput.ts) and [vscode/src/vs/workbench/contrib/files/browser/editors/fileEditorInput.ts](../vscode/src/vs/workbench/contrib/files/browser/editors/fileEditorInput.ts) only depend on `editor/common` (`ITextEditorModel`, `ITextModelService`, `ModelReference`) and `workbench/services/textfile/common` (`TextFileEditorModel`). Inputs never own a browser `CodeEditorWidget`; panes (`TextFileEditor` / `TextResourceEditor`) mount views onto the resolved model.

### 3A. Extract `EditorDocument` and `FileLifecycle` to `editor/common/`

Inspecting [codeEditorWidgetTerminal.zig:228-300](../src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig#L228-L300), `FileLifecycle` and every field of `EditorDocument` (`TextModel`, `UndoRedoService`, `ModelUndoRedoStore`, `LanguageIdCodec`, `LanguageService`, `LanguageConfigurationService`, `LanguageCatalog`, `ILabelService`, `Emitter`) already belong to `base/`, `platform/`, and `editor/common/` — with **one** exception:
- Line 299: `editors: std.array_list.Managed(*Editor)` (used to notify attached views of document-level updates such as encoding/conflict/reload/undo).

**Steps:**
1. Replace `editors: Managed(*Editor)` on `EditorDocument` with a type-erased `DocumentViewObserver` listener list (or `Emitter` callbacks registered by each `Editor` on attach and removed on detach).
2. Move `FileLifecycle`, `ChangeListener`, `SaveCompletion`, and `EditorDocument` into a new portable module `src/vs/editor/common/services/editorDocument.zig` (re-exporting `pub const EditorDocument = ...` from `codeEditorWidgetTerminal.zig` temporarily during the migration so untouched callers compile cleanly, then removing the re-export when done).
3. Verify `editor/common/services/editorDocument.zig` has **zero** `editor/browser/` imports.

### 3B. Decouple `TextResourceEditorInput` (and `textFileEditorModel` / `textModelResolverService`)

1. Point [textResourceEditorInput.zig](../src/vs/workbench/common/editor/textResourceEditorInput.zig) to `../../../editor/common/services/editorDocument.zig`.
   - `workbench/common/editor/textResourceEditorInput.zig → editor/browser`: **1 → 0**.
2. As an immediate bonus with the same extraction, point [workbench/services/textfile/common/textFileEditorModel.zig](../src/vs/workbench/services/textfile/common/textFileEditorModel.zig) and [workbench/services/textmodelResolver/common/textModelResolverService.zig](../src/vs/workbench/services/textmodelResolver/common/textModelResolverService.zig) to `editorDocument.zig`, eliminating their `*/common → editor/browser` imports as well.

### 3C. Decouple `FileEditorInput` from concrete `*Editor`

Currently [fileEditorInput.zig](../src/vs/workbench/common/editor/fileEditorInput.zig) stores `editor: *Editor` and calls `Editor.createViewFromEditor(...)` inside `copyInput()`.

**Steps:**
1. Refactor `FileEditorInput` so it owns/retains `*EditorDocument` (the shared model/document half, matching upstream `FileEditorInput` resolving `TextFileEditorModel`) instead of `*Editor`:
   - `base.resource`, `base.name`, `isDirty`, `on_did_change_dirty`, `save`, `requestSave`, and `revert` all operate directly on `*EditorDocument` / `TextFileEditorModel`.
   - `FileEditorInput.copyInput()` retains the shared `*EditorDocument` (or returns a new `FileEditorInput` referencing the same `*EditorDocument`, matching upstream `EditorInput.copy()`), without constructing a browser `*Editor` view!
   - Mounting an `*Editor` view over `input.document` happens at the pane boundary (`Tab.initFromInput` / `EditorPaneRegistry` factory in `workbench/browser/parts/editor/editorPane.zig` and `contrib/files/browser/editors/fileEditorInputTerminal.zig`).
2. Update the 6 callers of `FileEditorInput` (`editorService.zig`, `editorPane.zig`, `textDiffEditor.zig`, `fileEditorInputTerminal.zig`, `multiDiffEditor.contribution.zig`, `markdownPreview.zig`) to read `input.document` (or query the mounted pane's `tab.editor` when a view is needed).
3. *(Optional upstream path alignment)* Once `FileEditorInput` only exposes its `EditorInput` + `IFileEditorInput` contract, concrete `FileEditorInput` can be moved to `workbench/contrib/files/browser/editors/fileEditorInput.zig` (matching upstream) while `workbench/common/editor.zig` holds `IFileEditorInput`.
4. **Enforce in `check-workbench.zig`:** add `workbench_common` to `SubLayer` and forbid `workbench_common → editor_browser`, `workbench_common → editor_contrib`, `workbench_common → workbench_browser`, `workbench_common → workbench_contrib`.

**Verification for Phase 3:**
- `zig build check-workbench`
- `zig build test-editor test-workbench test-tui`
- Specifically verify split-editor tests (two panes sharing one `EditorDocument`, dirty state flipping clean together on save, closing one pane preserving the model/undo stack in the other, Markdown preview retaining the source document after closing the file tab).

---

## Phase 4: Break the 7-File Editor Pane & `HistoryService` SCC

**Goal:** Dissolve SCC #3 (**7 files → 0 multi-file SCCs**, every file acyclic like upstream VS Code).

**Current 7-file SCC:**
- `workbench/browser/parts/editor/editorGroupView.zig`
- `workbench/browser/parts/editor/editorPane.zig`
- `workbench/browser/parts/editor/editorPaneRegistry.zig`
- `workbench/browser/parts/editor/editorPart.zig`
- `workbench/browser/parts/editor/multiEditorTabsControl.zig`
- `workbench/browser/parts/editor/textEditor.zig`
- `workbench/services/history/browser/historyService.zig`

**Exact cycle edges measured at `fab0690d`:**

```mermaid
flowchart LR
    ep["editorPane.zig"] -->|L178: RestoredEditorPanes.history| hs["historyService.zig"]
    hs -->|L159-164: Tab, GroupPane, EditorPart, textEditor| ep
    hs --> egv["editorGroupView.zig"]
    hs --> epart["editorPart.zig"]
    hs --> te["textEditor.zig"]
    ep -->|L183| epr["editorPaneRegistry.zig"]
    epr -->|L14, L28: Tab, ResourceInput| ep
    ep -->|L74: selection| te
    te -->|L92-94, L153| ep
    te --> egv
    te --> epart
    egv --> mtc["multiEditorTabsControl.zig"]
    mtc -->|L46, L216| egv
    mtc --> ep
    egv --> ep
    epart --> egv
    epart --> ep
    epart --> epr
```

### 4A. Introduce `IHistoryService` and decouple `editorPane.zig → historyService.zig`

Currently [editorPane.zig:178,221](../src/vs/workbench/browser/parts/editor/editorPane.zig#L178) imports `HistoryService` solely to call `self.history.add(tab.editor.path)` inside `RestoredEditorPanes.didRestore`.

**Steps:**
1. Expand [workbench/services/history/common/history.zig](../src/vs/workbench/services/history/common/history.zig) (currently 5 lines defining `GoFilter` and `GoScope`) with the `IHistoryService` interface (matching [vscode/src/vs/workbench/services/history/common/history.ts](../vscode/src/vs/workbench/services/history/common/history.ts)), including `add(path: []const u8) !void` (and `goBack`, `goForward`, `goPrevious`, `goNext`, `reopenLastClosedEditor`).
2. Have `HistoryService.interface(self)` return `IHistoryService`.
3. Change `RestoredEditorPanes.history` in [editorPane.zig](../src/vs/workbench/browser/parts/editor/editorPane.zig#L178) from `*HistoryService` to `IHistoryService`.
   - **Immediate effect:** `editorPane.zig → historyService.zig` drops to **0**, and `historyService.zig` immediately exits the SCC!

### 4B. Decouple `HistoryService` from concrete `workbench/browser/parts/editor/*`

Even after 4A breaks the cycle, [historyService.zig:159-164](../src/vs/workbench/services/history/browser/historyService.zig#L159-L164) still reaches upwards into `workbench/browser/parts/editor/{editorPane,editorGroupView,editorPart,textEditor}.zig`. In upstream [vscode/src/vs/workbench/services/history/browser/historyService.ts](../vscode/src/vs/workbench/services/history/browser/historyService.ts), `HistoryService` depends only on `IEditorService`, `IEditorGroupsService`, and `EditorInput`.

**Steps:**
1. Replace `HistoryService.EditorHost.part: *EditorPart` and `history_tab: ?*Tab` with a service-level `IEditorNavigationHost` (or methods on `IEditorService` / `IEditorGroupsService` in `workbench/services/editor/common/`):
   - Active/visible/close editor event emitters (`on_did_active_editor_change`, `on_did_visible_editors_change`, `on_did_close_editor`).
   - Current active editor resource, group ID, selection getter/setter, and selection/content change listener registration.
   - `openEditor` / `reopenClosedEditor` / `focusEditor`.
2. Supply the `EditorPart` implementation of that interface from the composition boundary (`workbenchServices.zig` / `editorPart.zig`).
   - **Effect:** `workbench/services/history/browser/historyService.zig` has **zero** imports from `workbench/browser/parts/editor/*`, matching upstream!

### 4C. Break the internal `workbench/browser/parts/editor/*` cycles

Create `src/vs/workbench/browser/parts/editor/editor.zig` (porting the shared contracts from [vscode/src/vs/workbench/browser/parts/editor/editor.ts](../vscode/src/vs/workbench/browser/parts/editor/editor.ts)):

1. **Break `editorPane.zig ↔ editorPaneRegistry.zig`:**
   - Move `ResourceInput` (currently [editorPane.zig:234-240](../src/vs/workbench/browser/parts/editor/editorPane.zig#L234-L240)) into `editorPaneRegistry.zig` (or `editor.zig`).
   - Move `RestoredEditorPanes` (the only consumer of `editorPaneRegistry.Registry` inside `editorPane.zig`!) into `editorPart.zig` or a dedicated `editorRestoration.zig` helper (above both `editorPane.zig` and `editorPaneRegistry.zig`).
   - Now `editorPaneRegistry.zig → editorPane.zig` is strictly one-way (zero back-edge).
2. **Break `editorPane.zig ↔ textEditor.zig`:**
   - Check why `editorPane.zig:74` imports `textEditor.zig`: it uses selection-reveal / `TextEditorSelection` helpers, while `textEditor.zig:92-94,153` imports `Tab`, `DiffWidget`, `GroupPane`, and `EditorPart`.
   - Move the pure `TextEditorSelection` / selection-application helpers to `workbench/browser/parts/editor/editor.zig` (or `editorPane.zig`), leaving `textEditor.zig` strictly above `editorPane.zig` / `editorPart.zig` (zero back-edge).
3. **Break `editorGroupView.zig ↔ multiEditorTabsControl.zig`:**
   - Move the `IEditorGroupView` / tab-bar model types shared by `editorGroupView.zig` and `multiEditorTabsControl.zig` into `workbench/browser/parts/editor/editor.zig` (mirroring upstream `IEditorGroupView` in `parts/editor/editor.ts`).
   - `multiEditorTabsControl.zig` imports `editor.zig` (never `editorGroupView.zig`), while `editorGroupView.zig` imports `multiEditorTabsControl.zig`.

**Resulting acyclic hierarchy (matching upstream):**
`editor.zig` ← `editorPane.zig` ← `editorPaneRegistry.zig` & `multiEditorTabsControl.zig` ← `editorGroupView.zig` ← `editorPart.zig` ← `textEditor.zig`; and `history.zig` ← `historyService.zig` (completely independent of `parts/editor/*`).

**Verification for Phase 4:**
- `zig build check-workbench`
- `zig build test-workbench test-tui`
- Re-run SCC scan: confirm all 7 files have SCC size **1**.

---

## Phase 5: Split the 38-File `editor/common` SCC Along `ITextModel`

**Goal:** Break the **6** `languages|tokens → model/textModel.zig` back-edges so `editor/common/languages.zig` and `editor/common/model/textModel.zig` sit in separate SCCs, matching upstream VS Code (where `languages.ts` is in a 35-file contracts SCC and `textModel.ts` is in a separate 19-file model SCC).

**Exact 6 back-edges measured at `fab0690d`:**

| # | Importer (`LANG_TOK`) | Target (`MODEL`) | What it actually uses on `*TextModel` | Upstream VS Code |
|---|---|---|---|---|
| 1 | [editor/common/tokens/sparseMultilineTokens.zig:11](../src/vs/editor/common/tokens/sparseMultilineTokens.zig#L11) | `model/textModel.zig` | `reportIfInvalid`: `getLineCount()`, `getLineMaxColumn(line)` | `ITextModel` (`../model.js`) |
| 2 | [editor/common/tokens/sparseTokensStore.zig:13](../src/vs/editor/common/tokens/sparseTokensStore.zig#L13) | `model/textModel.zig` | Passes `textModel` through to `SparseMultilineTokens.reportIfInvalid` | `ITextModel` (`../model.js`) |
| 3 | [editor/common/tokens/contiguousTokensStore.zig:16](../src/vs/editor/common/tokens/contiguousTokensStore.zig#L16) | `model/textModel.zig` | `setMultilineTokens`: `getLanguageId()`, `getLineLength(line)` | `ITextModel` (`../model.js`) |
| 4 | [editor/common/tokens/lineTokens.zig:20](../src/vs/editor/common/tokens/lineTokens.zig#L20) | `model/textModel.zig` | `getStandardTokenTypeAtPosition`: `tokenization.forceTokenization(line)`, `tokenization.getLineTokens(line)` | Move helper to `model/textModelTokens.zig` or take `ITextModel` |
| 5 | [editor/common/languages/languageConfigurationRegistry.zig:172](../src/vs/editor/common/languages/languageConfigurationRegistry.zig#L172) | `model/textModel.zig` | `getIndentationAtPosition`: `getLineCount()`, `getLineContent(line)` | `ITextModel` (`../model.js`) |
| 6 | [editor/common/languages.zig:9](../src/vs/editor/common/languages.zig#L9) | `model/textModel.zig` | Provider contracts (`ITokenizationSupport`, `HoverProvider`, `DocumentHighlightProvider`, `InlayHintsProvider`, `SemanticTokensProvider`, `SignatureHelpProvider`, `FoldingRangeProvider`, `CompletionItemProvider`, `DocumentSymbolProvider`, `CodeLensProvider`, `RenameProvider`, `CodeActionProvider`, `DefinitionProvider`, `ReferenceProvider`, `LinkProvider`, `FormattingEditProvider`, etc.) | `model.ITextModel` (`./model.js`) |

### 5A. Define `ITextModel` in `src/vs/editor/common/model.zig`

Port the upstream `ITextModel` contract from [vscode/src/vs/editor/common/model.ts](../vscode/src/vs/editor/common/model.ts) as a zero-allocation fat-pointer interface (`context: *anyopaque` + `vtable: *const VTable`) in [src/vs/editor/common/model.zig](../src/vs/editor/common/model.zig):

- **Identity & metadata:** `id()`, `uri()`, `getLanguageId()`, `getVersionId()`, `getAlternativeVersionId()`, `isDisposed()`
- **Line & text queries:** `getLineCount()`, `getLineLength(line)`, `getLineMaxColumn(line)`, `getLineContent(line)`, `getLineContentAlloc(allocator, line)`, `getValue(allocator)`, `getValueInRange(allocator, range)`, `getWordAtPosition(position)`, `getWordUntilPosition(position)`
- **Coordinate & range helpers:** `validatePosition(pos)`, `validateRange(range)`, `getOffsetAt(pos)`, `getPositionAt(offset)`, `getFullModelRange()`, `getEOL()`
- **Options & tokenization hooks:** `getOptions()`, `forceTokenization(line)`, `getLineTokens(line)` *(if needed by providers or `lineTokens`)*
- **Conversion on concrete `TextModel`:** `TextModel.asITextModel(self: *TextModel) model.ITextModel` (a 2-word value with a static `comptime` vtable — zero heap allocation, zero runtime registration).

### 5B. Migrate the 6 files in 2 atomic commits

1. **Commit 1 — Token stores & language configuration (5 edges → 0):**
   - Migrate `sparseMultilineTokens.zig`, `sparseTokensStore.zig`, `contiguousTokensStore.zig`, and `languageConfigurationRegistry.zig` to accept `model.ITextModel`.
   - Move `getStandardTokenTypeAtPosition` out of `lineTokens.zig` into `model/textModelTokens.zig` (or accept `model.ITextModel`), removing `lineTokens.zig → textModel.zig`.
   - Update call sites in `model/tokens/tokenizationTextModelPart.zig`, `model/tokens/tokenizerSyntaxTokenBackend.zig`, and `editor/contrib/*` to pass `textModel.asITextModel()`.
2. **Commit 2 — `editor/common/languages.zig` providers (1 edge → 0):**
   - Replace `*TextModel` parameters across all provider structs in [languages.zig](../src/vs/editor/common/languages.zig) with `model.ITextModel` (and `[]const model.ITextModel` for `MultiDocumentHighlightProvider`).
   - Update provider implementations (`textMateTokenizer`, `wordBasedSuggestions`, `jsonLanguageFeatures`, `markdownLanguageFeatures`, `mainThreadLanguageFeatures`, `terminalHoverProvider`, and provider tests) to use the `ITextModel` methods directly. Do **not** add an unsafe downcast back to `*TextModel`; if a provider legitimately needs a model query missing from `ITextModel`, add that upstream `ITextModel` method to the vtable instead.

**Result:** Zero edges remain from `languages.zig`, `languages/*`, `services/languageService.zig`, or `tokens/*` to `model/textModel.zig`. The 38-file SCC cleanly separates into the contracts/languages cluster and the concrete `model/*` cluster.

**Verification for Phase 5:**
- `zig build check-workbench`
- `zig build test-editor-core test-editor test-workbench test-tui`
- Re-run SCC scan: confirm `editor/common/languages.zig` and `editor/common/model/textModel.zig` belong to **disjoint** SCCs.

---

## Phase 6: Follow-Up Structural Alignments

Phases 1–5 resolve **every** discrepancy called out in [Dependency graph after Phase 5](build-performance-plan.md#dependency-graph-after-phase-5). The full `fab0690d` vs `e31c2e52` audit also surfaced two larger structural divergences worth addressing as follow-up work once Phases 1–5 have landed.

### Phase 6A: Reduce `workbench/browser → editor/contrib` (36 → ≤ 3)

In upstream VS Code, `workbench/browser → editor/contrib` has only **3** edges:
- `breadcrumbsControl.ts → outlineModel.ts`
- `editorStatus.ts → indentation.ts`
- `editorStatus.ts → linesOperations.ts`

Minecode currently has **36** edges across four files:
1. **[editorPane.zig](../src/vs/workbench/browser/parts/editor/editorPane.zig) (29 edges):** `Tab` manually constructs, owns, and wires 15+ `editor/contrib/*` controllers (`FindController`, `ContentHoverController`, `GlyphHoverController`, `InlayHintsHover`, `MarkdownHoverParticipant`, `MarkerHoverParticipant`, `TuiHoverProvider`, `WordHighlighterContribution`, `SuggestController`, `WordBasedCompletionProvider`, `StickyScrollHost`, `StickyScrollController`, `CodeActionController`, `InlayHintsController`, `ViewportSemanticTokensContribution`, `RenameController`, `MarkerController`, `CodeLensContribution`, `ParameterHintsController`, `diffEditorBreadcrumbs`, `editorLanguageServices`, `editorInputActions`).
   - **Upstream design:** Each contribution registers itself in `editor.all.ts` via `registerEditorContribution(...)` and resolves `ILanguageFeaturesService`, `ICodeLensCache`, `IOutlineModelService`, `IMarkerService`, `IConfigurationService`, and `IThemeService` from the editor's `IInstantiationService`. `EditorPane` never holds concrete fields for editor contributions.
   - **Migration:** Move contribution registration into `editor.all.zig` (in batches of 2–3 contributions per PR, starting with stateless/self-contained ones like `WordHighlighter`, `ViewportSemanticTokens`, `CodeLens`, `InlayHints`, `StickyScroll`, `Rename`, `ParameterHints`, `CodeAction`, `MarkerController`, `Suggest`, `Hover`, `Find`), passing the window's `InstantiationService` / `ServicesAccessor` into `CodeEditorWidget` on mount.
2. **[themeColors.zig](../src/vs/workbench/browser/themeColors.zig) (5 edges):** Imports `inlayHintsContribution.zig`, `renameWidget_css.zig`, `parameterHints_css.zig`, `lightBulbWidget_css.zig`, `messageController_css.zig` to construct contrib theme structs.
   - **Upstream design:** Contributions register color tokens in `platform/theme/common/colorRegistry.zig` and query `IThemeService.getColorTheme().getColor(token)` directly.
3. **[workbenchCss.zig:30](../src/vs/workbench/browser/workbenchCss.zig#L30) (1 edge):** Imports `editor/contrib/editorContribCss.zig`.
   - **Fix:** Expose `editor_all.registerStylesheets(doc)` from `editor.all.zig` and invoke it from the workbench/TUI composition root instead of from `workbench/browser/workbenchCss.zig`.
4. **[editorStatus.zig:1](../src/vs/workbench/browser/parts/editor/editorStatus.zig#L1) (1 edge):** Imports `editor/contrib/indentation/browser/indentation.zig` — **matches upstream** (`editorStatus.ts → indentation.ts`), keep as-is.
5. *(Optional)* **[workbench/services/search/common/replace.zig:15](../src/vs/workbench/services/search/common/replace.zig#L15) (1 edge):** Imports `editor/contrib/find/browser/replacePattern.zig`. Upstream [replace.ts](../vscode/src/vs/workbench/services/search/common/replace.ts) parses replacement patterns using `base/common/search.ts` directly without importing `editor/contrib/find`. Moving shared replace-pattern parsing into `base/common/search.zig` (or `editor/common/`) removes the sole `workbench/services → editor/contrib` edge.

### Phase 6B: Break the 23-File `editor/browser` SCC

At `fab0690d`, SCC #2 spans **23** files in `src/vs/editor/browser/`, including `editorBrowser.zig`, `editorExtensions.zig`, `services/codeEditorService.zig`, `view.zig`, `viewParts/*`, `codeEditorWidgetTerminal.zig`, and `widget/diffEditor/*`. In upstream VS Code, `editorBrowser.ts`, `editorExtensions.ts`, `codeEditorService.ts`, and `codeEditorWidget.ts` are all **acyclic (SCC size 1)**.

**Root cause:**
- [editorBrowser.zig](../src/vs/editor/browser/editorBrowser.zig) imports `codeEditorWidgetTerminal.zig`, `diffEditorViewModel.zig`, and `delegatingEditorImpl.zig`.
- [editorExtensions.zig](../src/vs/editor/browser/editorExtensions.zig) and [codeEditorService.zig](../src/vs/editor/browser/services/codeEditorService.zig) import concrete `codeEditorWidgetTerminal.zig` (`Editor`).
- `view.zig` and `viewParts/*` (`contentWidgets`, `editorScrollbar`, `margin`, `viewZones`) import `codeEditorWidgetTerminal.zig`.

**Follow-up design:**
1. Port `ICodeEditor` and `IDiffEditor` as pure interfaces in `editorBrowser.zig` (no imports of `widget/codeEditor/*` or `widget/diffEditor/*`).
2. Have `codeEditorService.zig` and `editorExtensions.zig` operate on `ICodeEditor` rather than concrete `*Editor`.
3. Have `view.zig` and `viewParts/*` consume `ViewContext` / `IViewModel` (`editor/common/viewModel.zig`) instead of importing `codeEditorWidgetTerminal.zig`.

### 6.3 Intentional / Expected Differences (Do Not Change)

- **`platform → editor` (`0` in Minecode vs `3` in upstream):** All three upstream edges live in `platform/agentHost/node/diffWorkerMain.ts`, which is not ported. Keep Minecode at `0` (already enforced by `check-workbench.zig`).
- **`workbench/api → workbench/contrib` (`48` in Minecode vs `274` in upstream):** This is the intended upstream direction (`MainThread*` actors adapt workbench contributions for the extension host).
- **`workbench/common → workbench/services` (`5` in Minecode vs `19` in upstream):** Expected upstream coupling inside the core workbench layer.

---

## Phase 7: Automated Enforcement in `scripts/check-workbench.zig`

Extend [scripts/check-workbench.zig](../scripts/check-workbench.zig) incrementally as each phase completes so every restored upstream boundary is permanently enforced in CI.

### 7.1 New `SubLayer` rules

Add `.workbench_common` to `SubLayer` in [check-workbench.zig](../scripts/check-workbench.zig#L94-L143) and extend `subLayerViolation(from, to)`:

| Phase | New rule in `subLayerViolation` | Notes |
|---|---|---|
| Phase 1A | `.workbench_common_main => to == .editor_contrib` | Forces all editor-contrib wiring through `editor.all.zig` |
| Phase 1B | `.workbench_common, .workbench_browser, .workbench_services, .workbench_contrib, .workbench_api => to == .editor_all` | Only `workbench.common.main.zig` may import `editor.all.zig` |
| Phase 2 | `.workbench_contrib => to == .workbench_api` | Strict one-way `api → contrib` layering |
| Phase 3 | `.workbench_common => to == .editor_browser or to == .editor_contrib or to == .workbench_browser or to == .workbench_contrib` | Keeps `workbench/common` model-only and UI-agnostic |
| Phase 6A *(later)* | `.workbench_browser => to == .editor_contrib` (with upstream-verified allowlist: `editorStatus.zig → indentation.zig`, `breadcrumbsControl.zig → outlineModel.zig`) | Prevents `editorPane.zig` or `themeColors.zig` from re-accumulating contrib imports |

### 7.2 Cycle / SCC invariant assertions

Add a lightweight Tarjan SCC pass over production `src/vs/**/*.zig` edges inside `check-workbench.zig` (runs in <20 ms over ~1,200 files) asserting two explicit anti-regression invariants once Phases 4 and 5 land:
1. `src/vs/workbench/browser/parts/editor/editorPane.zig` and `src/vs/workbench/services/history/browser/historyService.zig` are **not** in the same SCC (and `editorPane.zig` has SCC size 1).
2. `src/vs/editor/common/languages.zig` and `src/vs/editor/common/model/textModel.zig` are **not** in the same SCC.

*(Optionally after Phase 6B: `src/vs/editor/browser/editorBrowser.zig` and `src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig` are not in the same SCC.)*

### 7.3 Verification Matrix

Run after every phase:

```bash
# Architecture & boundary enforcement (including test registration check)
zig build check-workbench

# Fast type-check of minecode + all six layer test roots
zig build check check-tests

# Targeted layer test suites per phase
zig build test-editor-core test-editor   # Phases 1, 3, 5, 6B
zig build test-workbench                 # Phases 1, 2, 3, 4, 5, 6A
zig build test-vim test-helix            # Phase 2C
zig build test-terminal                  # Phase 2A, 2B

# Full native suite before closing a phase
zig build && zig build test
```

At completion of Phases 1–5, update the [Dependency graph after Phase 5](build-performance-plan.md#dependency-graph-after-phase-5) summary (or record a follow-up snapshot here) verifying:
- `workbench.common.main → editor/contrib`: **0**
- `workbench/** → editor.all`: **1** (`workbench.common.main.zig` only)
- `workbench/contrib → workbench/api`: **0**
- `workbench/common → editor/browser`: **0**
- `editorPane.zig` / `historyService.zig` SCC: **dissolved (size 1)**
- `languages.zig` / `textModel.zig` SCC: **split along `ITextModel`**
- `zig build check-workbench`: **0 production sub-layer exceptions**
