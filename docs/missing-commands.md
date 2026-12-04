# Missing User-Facing Commands Audit

Comparison of registered commands in `minecode` (`src/vs/workbench/workbench.common.main.zig`, `src/vs/workbench/browser/commands.zig`, `src/tui/fixtures/workbench-palette.jsonl`, `src/tui/workbenchWindow.zig`, and `src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig`) against pinned upstream VS Code 1.147.0 (`vscode/` at commit `e31c2e52f563620846caab877103f630ea361b9c`).

Commands that have been ported are removed from the missing lists as they land. Commands with upstream `f1: false` are registered but remain off the Command Palette; a registry entry does not imply a palette entry.

### Implemented registration batches

The following groups now have real command handlers, using their contribution owners
and the common Action2/CommandRegistry path (not palette-only placeholders):

- Render whitespace (the toggle and all five modes), control characters, and multi-cursor modifier.
- Undo, Redo, Select All, Home/End, cancel selection, remove secondary cursors, vertical scrolling,
  and the argument-bearing editor scroll, reveal-line and cursor-move commands.
  The extension host shares the core argument handlers.
- Word/word-part movement and deletion, line insert above/below and delete line,
  Add/Remove Line Comment, Format Document, and Detect Indentation from Content.
- Fold Level 1–7, recursive toggle, comment and marker folds, fold/unfold except
  selected, fold navigation, manual folding ranges and import folding.
- Multi-cursor line ends/top/bottom, occurrence navigation and selection, and cursor focus.
- Sticky-scroll focused-widget commands and Force Retokenize.
- Next/previous/first editor in a group, next editor across groups, editor indices 2–9,
  status bar visibility, side bar position and normal-mode editor tab layout.

- Column-selection commands and configuration toggle; cursor undo/redo; clipboard
  cut/copy/paste; move selected text and transpose letters.
- Find with selection, previous/next and selection match navigation, select all,
  replace one/all, close and find-option toggles.
- Suggest trigger, accept, hide, previous/next/page navigation, details and focus.
- Pin, unpin, keep, close tabs by direction/group/saved state, close the same editor
  across groups, close all editor groups (including sticky tabs), move tabs,
  toggle group maximization, and group locking.

- Trim trailing whitespace, join/reverse/deduplicate lines, delete to line
  boundaries, and transpose characters around the cursor.
- Toggle breadcrumbs, tree sticky scroll, editor-area visibility, and focus
  the Files Explorer.
- Navigation history (back, forward, previous and filtered edit/navigation
  locations); indentation-size pickers; find with arguments and Go to Match.
- Copy full/relative file paths (active editor, selected tab resources or focused
  Explorer item), reveal active files in Explorer, F6 part navigation and resize
  focused views, terminal scroll to top/bottom and select a native default profile.
- Open Definition to the Side, Peek Definition/Declaration/Type Definition/Implementations,
  and the peek close/open-reference commands.

Clipboard commands use the window clipboard service, including local linewise
and multi-cursor metadata. Native clipboard reads from other applications
still arrive via terminal paste input; OSC 52 writes do not imply an external
clipboard read capability. Suggest best-completion and reset-size remain outstanding. The native find
inputs remain single-line fields; the argument path supplies the search state
and Go to Match previews the match using the model decoration collection.

The Explorer port has a single-selection tree and no Open Editors view;
the file actions use the shared URI label service, including selected tabs
when a resource argument identifies one of them. F6 skips the non-focusable
activity rail and absent auxiliary bar. The default terminal profile picker
lists native discovered shells; contributed/default custom profile creation
and registration are still outside that picker.

The symbol peek commands use the existing terminal reference zone with target
rows and source-line previews rather than upstream's embedded editors and
reference tree. Provider-aware palette preconditions and the full portable
reference navigation/tree lifecycle remain to be ported.

The registry snapshot and focused workbench regressions cover the registration
and representative execution paths. These are ports through the existing
terminal editor contracts; provider availability, richer find/multi-cursor
session integration and non-editor focus targets still need further fidelity
work. In particular, Format Document uses the existing native formatting
provider path and writable precondition, and Delete Word currently uses the
default `onlyWord: false` behavior. The remaining entries below are still outstanding.

---

## 1. `workbench/contrib/codeEditor/browser/`

Currently ported from this directory:

- `editor.action.toggleWordWrap` — **View: Toggle Word Wrap** (`toggleWordWrap.zig`)
- `workbench.action.gotoSymbol` — **Go to Symbol in Editor...** (`quickaccess/gotoSymbolQuickAccess.zig`)
- `workbench.action.gotoLine` — **Go to Line/Column...** (registered in `src/vs/workbench/browser/parts/editor/editorStatus.zig`; upstream `quickaccess/gotoLineQuickAccess.ts` itself and `gotoOffset` are not ported)
- `diffEditorHelper.zig`, `diffEditorAccessibilityHelp.zig`, `outline/documentSymbolsOutline.zig`

### Missing — TUI-Relevant

| Command ID | Label (Category) | Upstream File |
| --- | --- | --- |
| `editor.action.toggleOvertypeInsertMode` | Toggle Overtype/Insert Mode (View) | `vscode/src/vs/workbench/contrib/codeEditor/browser/toggleOvertype.ts` |
| `editor.action.inspectTMScopes` | Developer: Inspect Editor Tokens and Scopes | `vscode/src/vs/workbench/contrib/codeEditor/browser/inspectEditorTokens/inspectEditorTokens.ts` |
| `workbench.action.inspectKeyMappings` | Inspect Key Mappings (Developer) | `vscode/src/vs/workbench/contrib/codeEditor/browser/inspectKeybindings.ts` |
| `workbench.action.inspectKeyMappingsJSON` | Inspect Key Mappings (JSON) (Developer) | `vscode/src/vs/workbench/contrib/codeEditor/browser/inspectKeybindings.ts` |
| `workbench.action.gotoOffset` | Go to Offset... | `vscode/src/vs/workbench/contrib/codeEditor/browser/quickaccess/gotoLineQuickAccess.ts` |
| `editor.action.toggleMinimap` | Toggle Minimap (View) *(no minimap renderer in TUI currently)* | `vscode/src/vs/workbench/contrib/codeEditor/browser/toggleMinimap.ts` |

### Missing — Accessibility / Voice

- `editor.action.toggleScreenReaderAccessibilityMode` (*Toggle Screen Reader Accessibility Mode*), `editor.action.announceCursorPosition` (*Announce Cursor Position*) — `accessibility/accessibility.ts`
- `workbench.action.editorDictation.start` / `.stop` (*Start/Stop Dictation in Editor*) — `dictation/editorDictation.ts` (voice/browser API)

---

## 2. Editor Commands (`editor/contrib/` & `editor/browser/coreCommands.ts`)

### A. Ported in Zig (or wired in `shortcut_actions`), but missing from `CommandRegistry` / Command Palette

Selection-anchor actions were already registered in this checkout and are no longer listed as missing.

- **Suggest / IntelliSense** (`suggest/browser/suggestController.ts`):
  - `insertBestCompletion`, `editor.action.resetSuggestSize`.

### B. Missing Actions Inside Partially Ported `editor/contrib/` Modules

- **Lines Operations (`linesOperations/browser/linesOperations.ts`)**:
  - Case transforms: `editor.action.transformToUppercase`, `transformToLowercase`, `transformToTitlecase`, `transformToSnakecase`, `transformToCamelcase`, `transformToPascalcase`, `transformToKebabcase`
- **Go to Symbol / Peek (`gotoSymbol/browser/goToCommands.ts`)**:
  - `editor.gotoNextSymbolFromResult`.
- **Inline Completions (`inlineCompletions/browser/controller/commands.ts`)**:
  - `editor.action.inlineSuggest.trigger`, `commit`, `hide`, `showNext`, `showPrevious`, `acceptNextWord`, `acceptNextLine`.
- **Rename (`rename/browser/rename.ts`)**:
  - `focusNextRenameSuggestion`, `focusPreviousRenameSuggestion`.

### C. Completely Unported `editor/contrib/` Contributions with User Commands

- **Context Menu**: `editor.action.showContextMenu` (*Show Editor Context Menu*) — `contextmenu/browser/contextmenu.ts`
- **Linked Editing**: `editor.action.linkedEditing` (*Start Linked Editing*), `cancelLinkedEditingInput` — `linkedEditing/browser/linkedEditing.ts`
- **Links**: `editor.action.openLink` (*Open Link*) — `links/browser/links.ts`
- **Unicode Highlighter**: `editor.action.unicodeHighlight.disableHighlightingOfAmbiguousCharacters` / `InvisibleCharacters` / `NonBasicAsciiCharacters` / `disableHighlightingInComments` / `disableHighlightingInStrings` / `showExcludeOptions` — `unicodeHighlighter/browser/unicodeHighlighter.ts`
- **Paste As**: `editor.action.pasteAs` (*Paste As...*), `editor.action.pasteAsText` (*Paste as Text*) — `dropOrPasteInto/browser/copyPasteContribution.ts`

---

## 3. Common Workbench Commands (`workbench/browser/` & `workbench/contrib/`)

### File & Explorer (`contrib/files/browser/fileActions.ts`, `fileActions.contribution.ts`, `browser/actions/workspaceActions.ts`, `windowActions.ts`)

- `workbench.action.files.newUntitledFile` — **File: New Untitled Text File**
- `workbench.action.files.openFile` — **File: Open File...**
- `workbench.action.files.openFolder` — **File: Open Folder...**
- `workbench.action.files.saveAs` — **File: Save As...**
- `workbench.action.files.saveWithoutFormatting` — **File: Save without Formatting**
- `workbench.action.files.saveFiles` / `saveAll` / `workbench.files.action.saveAllInGroup` — **File: Save All** / **Save All in Group** *(service method `EditorService.saveAll` exists for extension host `$saveAll`, not as a user command)*
- `workbench.action.toggleAutoSave` — **File: Toggle Auto Save**
- `workbench.files.action.compareWithSaved`, `compareFileWith`, `compareWithClipboard`, `compareNewUntitledTextFiles`
- `explorer.newFile`, `explorer.newFolder`, `renameFile`, `deleteFile`
- `workbench.action.files.setActiveEditorReadonlyInSession`, `setActiveEditorWriteableInSession`, `toggleActiveEditorReadonlyInSession`, `resetActiveEditorReadonlyInSession`
- `workbench.action.quickOpenRecent` — **File: Open Recent...**
- `workbench.action.closeFolder` — **File: Close Folder/Workspace**

### View, Tabs & Layout (`browser/actions/layoutActions.ts`, `browser/parts/editor/editorActions.ts`, `editorCommands.ts`, `breadcrumbsControl.ts`, `browser/actions/navigationActions.ts`, `contrib/quickaccess/browser/viewQuickAccess.ts`)

- **Appearance & Bars**:
  - `workbench.action.toggleActivityBarVisibility`
  - `breadcrumbs.copyPath`
  - `workbench.action.toggleAuxiliaryBar` / `closeAuxiliaryBar` *(if secondary sidebar is added)*
  - `workbench.action.customizeLayout`
- **Editor Tab & Group Management**:
  - `workbench.action.minimizeOtherEditors`, `toggleEditorWidths`
  - `workbench.action.reopenWithEditor`, `workbench.action.toggleEditorType`
  - `workbench.action.editorLayoutSingle`, `TwoColumns`, `ThreeColumns`, `TwoRows`, `ThreeRows`, `TwoByTwoGrid`, `TwoColumnsBottom`, `TwoRowsRight`
  - `workbench.action.showAllEditors`, `showAllEditorsByMostRecentlyUsed`, `showEditorsInActiveGroup`, `openNextRecentlyUsedEditor`, `openPreviousRecentlyUsedEditor`
- **Part & View Navigation**:
  - `workbench.action.openView` / `workbench.action.quickOpenView`

### Preferences, Themes & Snippets (`contrib/preferences/`, `contrib/themes/`, `contrib/snippets/`)

- `workbench.action.selectTheme` (*Preferences: Color Theme*)
- `workbench.action.selectIconTheme` (*Preferences: File Icon Theme*)
- `workbench.action.selectProductIconTheme` (*Preferences: Product Icon Theme*)
- `workbench.action.toggleLightDarkThemes` (*Preferences: Toggle between Light/Dark Themes*)
- `workbench.action.openGlobalKeybindings` (*Preferences: Open Keyboard Shortcuts* UI; JSON file command is ported)
- `workbench.action.openDefaultKeybindingsFile` (*Preferences: Open Default Keyboard Shortcuts (JSON)*)
- `workbench.action.openRawDefaultSettings` (*Preferences: Open Default Settings (JSON)*)
- `workbench.action.configureLanguageBasedSettings` (*Preferences: Configure Language Specific Settings...*)
- `editor.action.defineKeybinding`
- `workbench.action.openSnippets`, `editor.action.insertSnippet`, `editor.action.surroundWithSnippet`

### Tasks, Terminal & Window (`contrib/tasks/`, `contrib/terminal/`, `browser/actions/windowActions.ts`, `developerActions.ts`)

- **Tasks**: `workbench.action.tasks.build`, `test`, `reRunTask`, `restartTask`, `terminate`, `showTasks`, `configureTaskRunner`, `configureDefaultBuildTask`, `openUserTasks` *(only `workbench.action.tasks.runTask` is registered dynamically when tasks exist)*
- **Terminal**: `workbench.action.terminal.clear`, `selectAll`, `killAll`, `focusFind`, `findNext`, `findPrevious`
- **Window / Developer / Help**:
  - `workbench.action.quit` *(`Ctrl+Q` is hardcoded in `src/tui/app.zig` → `workbench.requestQuit()`, not registered as a command)*
  - `workbench.action.reloadWindow` (*Developer: Reload Window*)
  - `workbench.action.inspectContextKeys` (*Developer: Inspect Context Keys*)
  - `workbench.action.showAboutDialog` (*Help: About*)

---

## 4. Browser / Electron-Only Commands (Intentionally Excluded for TUI)

- **Window / OS Windowing**: `workbench.action.zoomIn` / `zoomOut` / `zoomReset`, `editor.action.fontZoomIn` / `fontZoomOut` / `fontZoomReset`, `workbench.action.toggleFullScreen`, `workbench.action.newWindow`, `closeWindow`, `closeOtherWindows`, `switchWindow`, `moveEditorToNewWindow`, `toggleWindowAlwaysOnTop`, `toggleMenuBar`.
- **Electron / Browser DevTools & Diagnostics**: `workbench.action.toggleDevTools`, `workbench.action.showGPUInfo`, `editor.action.debugEditorGpuRenderer`, `workbench.action.startTracing` / `stopTracing` / `startHeapTracing`, `workbench.action.toggleScreencastMode`, `workbench.action.webview.openDeveloperTools`.
- **Browser / OS Shell**: `workbench.action.keybindingsReference` (browser PDF), `workbench.action.revealUserDataFolder`, `revealFileInOS`, web upload/download commands, voice dictation (`editorDictation.*`).
