# Match the dependency boundaries of VS Code’s top-level folders

For each ported feature, place the consumer and the contract in the same layers as the pinned VS Code implementation. The editor can use platform services, and the workbench can supply implementations of editor and platform contracts. Even when an import direction exists upstream, check which component actually needs it. A separate editor build artifact can be evaluated after these source boundaries hold.

## Top-level folder comparison

Production imports between different top-level folders at port revision `26b69d07` and upstream revision `e31c2e52` are listed below. The scan resolves literal imports, including upstream type imports and re-exports. It excludes test and fixture paths and inline Zig test blocks.

| Importing folder | Zig destinations | Upstream destinations |
| --- | --- | --- |
| `base` | None | None |
| `platform` | `base`, `editor`, `workbench` | `base`, `editor` (agent-host diff worker only) |
| `editor` | `base`, `platform`, `workbench` | `base`, `platform` |
| `workbench` | `base`, `platform`, `editor` | `base`, `platform`, `editor` |
| `code` | `platform` | `base`, `platform`, `workbench` |
| `server` | Folder absent | `base`, `platform`, `workbench` |
| `sessions` | Folder absent | `base`, `platform`, `editor`, `workbench` |

The Zig `code` folder currently contains the CLI. Upstream’s `code → workbench` imports belong to browser and Electron entry points. Compare dependencies as their corresponding features are ported. Audit test edges separately: upstream’s base action-bar test imports a platform quick-input helper, and workbench component fixtures import sessions. [Upstream browser entry point](../vscode/src/vs/code/browser/workbench/workbench.ts) · [Action-bar test](../vscode/src/vs/base/test/browser/actionbar.test.ts) · [Workbench fixture](../vscode/src/vs/workbench/test/browser/componentFixtures/sessions/accountMenu.fixture.ts)

Both `zig build test` and `zig build check-workbench` scan literal Zig
file imports and test all 49 directions in the table. The port enforces
the upstream directions for production files, test files and inline tests.
Platform can depend on base. The agent-host diff worker is absent.
Base, platform and editor may also use the shared Zig helpers in
`src/support/`. Those helpers can import files only within that folder.
Named package dependencies such as `std` and `ui` are outside this file-import matrix.

## Editor baseline

At port revision `c01640a0`, a scan of literal Zig imports found 30 workbench references in 16 editor files outside test and fixture paths. Of those references, 28 are in production code and two are in inline test blocks. Five additional test and harness files contain ten references, for 40 references across 21 files in total. The corresponding production TypeScript scan at VS Code revision `e31c2e52` found zero direct references.

| Area | Editor files with direct imports at baseline | Workbench responsibility currently reached from the editor |
| --- | --- | --- |
| Tokenization | `textModel.zig`, `tokenizerSyntaxTokenBackend.zig`, `textMateTokenizer.zig` | TextMate creation, grammar scope registry, line-length policy |
| Styles and themes | `editorCss.zig`, `standaloneThemeService.zig`, `terminalEditorView.zig`, `accessibleDiffViewer.zig`, `diffEditorWidget.zig`, `multiDiffEditorWidgetImpl.zig`, `diffEditorItemTemplate.zig`, `lightBulbWidget.zig` | Workbench stylesheet registration, concrete theme loading and palette |
| Editor and language integration | `codeEditorWidgetTerminal.zig`, `terminalHoverProvider.zig`, `diffProviderFactoryService.zig` | File encoding, saving and working copies, status, keybindings, extension contributions, JSON document lifecycle and language features |
| Modal editing | `vimEngine.zig`, `helixEngine.zig` | Workbench extension-host editor, window, command and key-event contracts |
| Dedicated test paths | `vimEngine.test.zig`, `vimTestHarness.zig`, `helixEngine.test.zig`, `helixTestHarness.zig`, `snippetVariables.test.zig` | Built-in extension host, label and workspace implementations |

## Platform opener and undo/redo

All six Zig production imports from `platform` into `editor` come from the opener and undo/redo. Upstream’s three imports in this direction all come from `platform/agentHost/node/diffWorkerMain.ts`: the worker calls `DefaultLinesDiffComputer` and imports the types `ILinesDiffComputerOptions` and `RangeMapping`. Neither the upstream opener nor its undo/redo service needs an editor import. [Upstream diff worker](../vscode/src/vs/platform/agentHost/node/diffWorkerMain.ts)

| Zig importer | Direct editor imports | Migration |
| --- | --- | --- |
| [opener.zig](../src/vs/platform/opener/common/opener.zig) | 1 — `Position` | Port `ITextEditorSelection` under `vs/platform/editor/common/editor.zig` with start line/column and optional end line/column. Use it in the opener contract and convert to editor coordinates at the consumer. Verify opening with no selection, a point, and a range, preserving one-based UTF-16 coordinates. [Upstream opener](../vscode/src/vs/platform/opener/common/opener.ts) · [Selection contract](../vscode/src/vs/platform/editor/common/editor.ts) |
| [undoRedo.zig](../src/vs/platform/undoRedo/common/undoRedo.zig) | 1 — `EditStackElement` | Define the resource and workspace element contracts in platform, reusing the existing Zig `IWorkspaceUndoRedoElement`. Return platform element handles from the service API. The single-model and multi-model implementations belong in the editor. [Upstream contracts](../vscode/src/vs/platform/undoRedo/common/undoRedo.ts) · [Editor implementations](../vscode/src/vs/editor/common/model/editStack.ts) |
| [undoRedoService.zig](../src/vs/platform/undoRedo/common/undoRedoService.zig) | 4 — `EditStackElement`, `UriContext`, `SingleModelEditStackElement`, `Selection` | Drop the three aliases with no live use. Migrate stack storage, push/get, grouping, and workspace splitting to the platform element contracts. Keep ownership explicit when an element is shared across resource stacks or split into independently owned elements. [Upstream service](../vscode/src/vs/platform/undoRedo/common/undoRedoService.ts) |

The dedicated [Zig undo/redo service test](../src/vs/platform/undoRedo/test/common/undoRedoService.test.zig) adds a seventh import for its probe. Have the probe implement the platform contract directly. Cover single-resource undo/redo, grouped operations, multi-resource splitting, non-text workspace edits, and exactly-once disposal. Exercise actual edit-stack elements and selection restoration from editor tests.

## Platform quick input

At port revision `57e3ab7a`, both direct platform-to-workbench imports are in `QuickPickWidget`. The pinned VS Code platform has zero such imports, including tests. In the permitted direction, 206 Zig workbench files outside test and fixture paths import platform code. [Zig quick-input list](../src/vs/platform/quickinput/browser/quickInputList.zig)

| Current dependency | Upstream ownership | Planned change |
| --- | --- | --- |
| `themeColors.zig` supplies the workbench palette to the platform widget. | The platform quick-input service uses `IThemeService` to compute and refresh `IQuickInputStyles`. | Define the styles consumed by the platform picker. Have the workbench resolve its palette into those styles and refresh the open picker when the theme changes. [Upstream quick-input service](../vscode/src/vs/platform/quickinput/browser/quickInputService.ts) |
| `fileIconThemeData.zig` supplies the active file-icon theme and fallback lookup. | Quick-pick items carry icon paths or classes that the upstream list renders. | Have the workbench quick-access service resolve the themed or fallback glyph and color for each file item. Pass that presentation to the platform list and refresh it on an icon-theme change. [Upstream list renderer](../vscode/src/vs/platform/quickinput/browser/quickInputList.ts) · [Zig quick-access service](../src/vs/workbench/browser/quickaccess.zig) |

This change can land independently of the editor migration. Exercise an open picker through a color-theme switch, including focus and highlight colors. Check a file row with an active icon theme, the same row with fallback icons, and a non-file row. Platform widget tests should supply styles and icon values directly. Workbench integration tests should cover resolving and updating them.

## Editor migration order

1. **Start with TextModel and tokenization.** The upstream editor backend looks up tokenization support by language. The workbench registers a lazy TextMate factory, reads the language-specific `editor.maxTokenizationLineLength`, and wraps the tokenizer before returning it. Move the Zig TextMate implementation and scope registration to their workbench owner. Remove the model's concrete tokenizer setup on construction and language changes, and the backend's TextMate type check. Wire grammar registration and the configured limit from the host, including the current fallback when extension assets are absent. Test an editor-only model with an empty registry and a supplied fake provider. At the workbench level, exercise language switching, grammar registration and disposal, configuration changes, and lines just below and at the cutoff. [Upstream editor lookup](../vscode/src/vs/editor/common/model/tokens/tokenizerSyntaxTokenBackend.ts) · [Upstream TextMate factory](../vscode/src/vs/workbench/services/textMate/browser/textMateTokenizationFeatureImpl.ts)

2. **Split editor styling from workbench theme loading.** Register each layer's stylesheets at its own composition point. Move callers of the workbench class aliases currently re-exported by `editorCss.zig` to the workbench stylesheet owner. Give editor views the color lookups they consume through the platform theme contract. Keep extension theme discovery, file loading, and conversion of workbench theme data on the workbench side. Exercise standalone editor colors as well as theme changes in light bulbs, accessible diff, and multi-diff views. [Upstream platform theme contract](../vscode/src/vs/platform/theme/common/themeService.ts) · [Upstream standalone theme service](../vscode/src/vs/editor/standalone/browser/standaloneThemeService.ts)

3. **Register language features and resolve keybindings at composition.** Move JSON client startup, document synchronization, protocol conversion, and provider registration out of the widget and hover controller. Register hover, completion, and document symbol providers with the editor language-feature service and publish diagnostics through the marker service. Have the host load bundled and contributed language configurations and supply the keybinding service. Check document open/change/close ordering, cancellation on model switches, diagnostic clearing, and user keybinding overrides. [Upstream language-feature registries](../vscode/src/vs/editor/common/services/languageFeatures.ts) · [Upstream keybinding service contract](../vscode/src/vs/platform/keybinding/common/keybinding.ts)

4. **Return file lifecycle and status integration to the workbench.** Trace the callers of `EditorDocument`, `requestSave`, the diff snapshot resource, and `statusTarget` before separating them. Keep editable text and selection events in the editor. Let the workbench own file resolution, encoding, working-copy registration, save participants, and the adapter that projects editor state into the status bar. Keep the distinction between a writable file and a read-only diff snapshot when moving encoding metadata. Verify save completion, encoding round trips, dirty state across shared views, diff-side writability, and status updates after changing the active editor. [Upstream text-file editor model](../vscode/src/vs/workbench/services/textfile/common/textFileEditorModel.ts) · [Current terminal widget](../src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig)

5. **Isolate the Vim and Helix host adapters and finish the test migration.** These are product-specific integrations. Keep modal editing logic on the editor side and implement workbench extension-host operations in the host. Give editor unit tests small implementations of the contracts they exercise. Keep real host integration and cassette coverage at the integration boundary. Apply the same ownership rule to snippet-variable tests and inline tests that construct a workbench registry or working-copy service. Verify command dispatch, selections, mode changes, split-window behavior, and snippet label/workspace resolution.

## Verification and completion

- Extend the existing token-aware [workbench checker](../scripts/check-workbench.zig) to resolve each literal `@import` relative to its source file and report the importer, line, and normalized destination. Include inline imports and tests. Report the full folder matrix with production and test edges counted separately. Completion requires zero direct workbench imports from editor or platform, and zero editor imports from platform opener and undo/redo, including their tests. For any other platform-to-editor import, verify the specific upstream importer and target; the agent-host diff worker is the sole production precedent at this pin. Review named module imports and re-exports so that a platform facade cannot silently reintroduce a concrete workbench dependency.
- Land each ownership change with its producer, consumer, and relevant tests. Use `test-core` and `test-markdown` for tokenization, `test-json` for JSON integration, `test-view` and `test-diff` for editor behavior, and `test-vim`, `test-helix`, and `test-window-cassettes` for modal integration. Register any relocated tests in their owning test roots.
- Finish with `zig build`, `zig build check-workbench`, and `zig build test`. Run the extension-host E2E suite for changes to real host adapters. Confirm both standalone editor operation and workbench-provided behavior. Record build-time measurements separately if the editor later becomes its own compiled artifact.
