# Editor contribution ownership

The reference is VS Code 1.147.0 at
`e31c2e52f563620846caab877103f630ea361b9c`. This audit covers registration,
construction, resolution, model and view attachment, and disposal. It counts
the 48 calls to `registerEditorContribution` in
`vscode/src/vs/editor/contrib`. Editor actions, editor features, services and
registrations made outside that subtree have separate lifetimes.

Minecode registers **48 of 48** contributions with the pinned ID and phase
before a native view mounts. The tables cover all 57 local contribution
directories. The count measures registration and ownership. Behavior and
UI differences are listed separately below.

## Changes from the audit

* Previously an eager constructor could run before a later descriptor was
  registered. The editor now collects descriptors first and then runs the
  eager phase. The state reader also accepts arbitrary contribution IDs.
* Eight registrations depended on a native view. CodeLens, Suggest, both
  hover controllers, Sticky Scroll, Code Actions, Inlay Hints and marker
  navigation now obtain their resources through attachment events. Removing
  a view no longer unregisters any of their factories.
* CodeLens and Inlay Hints used different IDs from the pin. The lightbulb,
  message and link controllers lacked independent editor registrations.
  The indentation size picker was registered as a persistent contribution
  even though upstream creates it for a single action.

## Reference lifecycle

1. [EditorExtensionsRegistry](../vscode/src/vs/editor/browser/editorExtensions.ts)
   records an ID, constructor and instantiation phase. The imports in
   [editor.all.ts](../vscode/src/vs/editor/editor.all.ts) load the registrations.
2. [CodeEditorWidget](../vscode/src/vs/editor/browser/widget/codeEditor/codeEditorWidget.ts)
   supplies the chosen descriptors and its instantiation service once per editor.
   [CodeEditorContributions.initialize](../vscode/src/vs/editor/browser/widget/codeEditor/codeEditorContributions.ts)
   makes all the descriptors available before running eager constructors.
   A lookup removes a pending descriptor before calling its constructor.
3. Idle callbacks cover AfterFirstRender, BeforeFirstInteraction and
   Eventually. Model attachment adds a 50 ms deadline, input forces
   BeforeFirstInteraction, and Eventually has a 5 s deadline. Lazy descriptors
   wait for a lookup. Saving editor state only visits live instances.
4. The editor owns the instances across model changes. Each controller owns
   its own model subscriptions, requests and widgets. A caller that looks
   up another contribution may subscribe to it and release the subscription.
   The editor disposes both contributions.

Minecode uses [typed factories](../src/vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig),
[per-editor descriptions and state](../src/vs/editor/browser/widget/codeEditor/codeEditorContributions.zig)
and the window dispatch queue. [editor.all.zig](../src/vs/editor/editor.all.zig)
composes the registrations explicitly. [ViewBinding](../src/vs/editor/browser/widget/codeEditor/terminalEditorView.zig)
delivers native view and service attachment events. The bindings let a
controller release view resources while the editor retains the instance.

## Per-editor registrations

The paths below are relative to `src/vs/editor/contrib` in each checkout.
The phase column uses the names in the pinned TypeScript.

| Directory | Upstream ID | Phase | Minecode owner and lifecycle |
| --- | --- | --- | --- |
| anchorSelect | `editor.contrib.selectionAnchorController` | Lazy | SelectionAnchorController owns the model anchor and its decoration. |
| bracketMatching | `editor.contrib.bracketMatchingController` | AfterFirstRender | BracketMatchingContribution attaches model listeners and decorations. |
| codeAction | `editor.contrib.codeActionController` | Eventually | CodeActionController binds its model when the editor has the view and services. It releases its click subscription on unbind. |
| codeAction | `editor.contrib.lightbulbWidget` | Lazy | LightBulbWidget owns its observable and view registration. The content widget ID is separately `LightBulbWidget`. |
| codelens | `css.editor.codeLens` | AfterFirstRender | CodeLensContribution attaches zones, a provider listener and pending requests to its view. CodeLensCache is a shared service. |
| colorPicker | `editor.contrib.colorContribution` | BeforeFirstInteraction | HoverColorPickerContribution routes swatch clicks to the content hover and its color participant. |
| colorPicker | `editor.contrib.colorDetector` | AfterFirstRender | ColorDetector tracks provider ranges, swatches, the decorator limit and pending requests. |
| colorPicker | `editor.contrib.standaloneColorPickerController` | AfterFirstRender | StandaloneColorPickerController opens, focuses and closes a content widget and owns its visibility and focus keys. |
| contextmenu | `editor.contrib.contextmenu` | BeforeFirstInteraction | ContextMenuController handles content clicks, menu dismissal and the keyboard action for ordinary and diff editors. |
| cursorUndo | `editor.contrib.cursorUndoRedoController` | Eager | CursorUndoRedoController subscribes to selection and content changes and clears history on model replacement. |
| dnd | `editor.contrib.dragAndDrop` | BeforeFirstInteraction | DragAndDropController tracks the selection and drop target and executes DragAndDropCommand. |
| dropOrPasteInto | `editor.contrib.copyPasteActionController` | Eager | CopyPasteController subscribes to copy, cut and paste. It owns the paste operation and post-edit widget. |
| dropOrPasteInto | `editor.contrib.dropIntoEditorController` | BeforeFirstInteraction | DropIntoEditorController handles transfers and releases pending operations on model or host detach. |
| find | `editor.contrib.findController` | Eager | FindController retains the widget and query, replaces the search model and saves its own state. |
| floatingMenu | `editor.contrib.floatingToolbar` | AfterFirstRender | FloatingEditorToolbar binds the editor-scoped `EditorContent` menu and releases its widget on detach. |
| folding | `editor.contrib.folding` | Eager | FoldingController owns model attachment and the folding memento. |
| format | `editor.contrib.autoFormat` | BeforeFirstInteraction | FormatOnType owns provider and typing subscriptions. |
| format | `editor.contrib.formatOnPaste` | BeforeFirstInteraction | FormatOnPaste binds the pasted range to the available range formatter. |
| gotoError | `editor.contrib.markerController` | Lazy | MarkerController owns marker navigation, list and widget subscriptions. |
| gotoError | `editor.contrib.markerSelectionStatus` | AfterFirstRender | MarkerSelectionStatus updates `editorSelectionHasDiagnostics` from the selection and marker service. |
| gotoSymbol | `editor.contrib.gotodefinitionatposition` | BeforeFirstInteraction | GotoDefinitionAtPositionEditorContribution owns the click gesture, definition lookup and link decorations. |
| hover | `editor.contrib.contentHover` | BeforeFirstInteraction | ContentHoverController owns the retained wrapper. MountedHover attaches participants for each view and model. |
| hover | `editor.contrib.marginHover` | BeforeFirstInteraction | GlyphHoverController listens for view changes, keeps its editor identity and releases model listeners on detach. |
| indentation | `editor.contrib.autoIndentOnPaste` | BeforeFirstInteraction | AutoIndentOnPaste listens for single-cursor paste and runs a tracked indentation command. |
| inlayHints | `editor.contrib.InlayHints` | AfterFirstRender | InlayHintsController owns provider listeners, fragments and decorations. The capital I is significant. |
| inlineCompletions | `editor.contrib.inlineCompletionsController` | Eventually | InlineCompletionsController owns triggering, cancellation, ghost text, jump and acceptance. The active editor borrows the extension-host transport. |
| inPlaceReplace | `editor.contrib.inPlaceReplaceController` | Lazy | InPlaceReplaceController owns requests and replacement highlighting. |
| linkedEditing | `editor.contrib.linkedEditing` | AfterFirstRender | LinkedEditingContribution requests ranges, tracks edits and cancels pending synchronization on detach. |
| links | `editor.linkDetector` | AfterFirstRender | LinkDetector owns pending work per editor and cancels it on model, language or provider changes and disposal. Open Link uses the focused or active editor. |
| longLinesHelper | `editor.contrib.longLinesHelper` | BeforeFirstInteraction | LongLinesHelper removes the rendering limit on a click at the cutoff. |
| message | `editor.contrib.messageController` | Lazy | MessageController owns its widget, blur callback and listeners for the visible message. |
| middleScroll | `editor.contrib.middleScroll` | BeforeFirstInteraction | MiddleScrollController owns the origin marker and frame scheduling during middle-button scrolling. |
| multicursor | `editor.contrib.multiCursorController` | Lazy | MultiCursorSelectionController owns the selection session. |
| multicursor | `editor.contrib.selectionHighlighter` | AfterFirstRender | SelectionHighlighter observes selections, model edits, configuration and Find. It owns the match cache, scheduler and decorations. |
| parameterHints | `editor.controller.parameterHints` | BeforeFirstInteraction | ParameterHintsController owns the model and widget and reacts to registry and view attachment. |
| peekView | `editor.contrib.referenceController` | Eager | PeekContextController scopes `inReferenceSearchEditor` to embedded editors. |
| placeholderText | `editor.contrib.placeholderText` | Eager | PlaceholderTextContribution tracks empty models and the placeholder option in an overlay. |
| readOnlyMessage | `editor.contrib.readOnlyMessageController` | BeforeFirstInteraction | ReadOnlyMessageController routes attempted edits to MessageController. |
| rename | `editor.contrib.renameController` | Lazy | RenameController manages the input, model changes and provider requests. |
| sectionHeaders | `editor.sectionHeaderDetector` | AfterFirstRender | SectionHeaderDetector listens to token and language changes and publishes minimap decorations. |
| semanticTokens | `editor.contrib.viewportSemanticTokens` | AfterFirstRender | ViewportSemanticTokensContribution handles visible ranges. Full-document requests belong to a separate feature. |
| smartSelect | `editor.contrib.smartSelectController` | Lazy | SmartSelectContribution owns the selection chain and provider work. |
| snippet | `snippetController2` | Lazy | SnippetController2 owns the session. Suggest and bulk edits request it through the editor. |
| stickyScroll | `store.contrib.stickyScrollController` | AfterFirstRender | StickyScrollController owns the provider and widget. It attaches the overlay when the native host arrives. |
| suggest | `editor.contrib.suggestController` | BeforeFirstInteraction | SuggestController retains the model and widgets across view reattachment. It leaves the snippet controller lazy. |
| unicodeHighlighter | `editor.contrib.unicodeHighlighter` | AfterFirstRender | UnicodeHighlighter owns document or viewport highlights and the warning banner. |
| unusualLineTerminators | `editor.contrib.unusualLineTerminatorsDetector` | AfterFirstRender | UnusualLineTerminatorsDetector checks model edits and owns the pending dialog. The editor service stores per-resource decisions. |
| wordHighlighter | `editor.contrib.wordHighlighter` | Eager | WordHighlighterContribution owns per-model highlighting and its view-state entry. |

## Other lifetimes and remaining differences

* The other 13 shared directories have no per-editor contribution registration
  in this subtree. `caretOperations`, `clipboard`, `comment`, `insertFinalNewLine`,
  `lineSelection`, `linesOperations`, `toggleTabFocusMode`, `tokenization`,
  `wordOperations` and `wordPartOperations` supply actions or commands.
  `documentSymbols` supplies the outline service, `diffEditorBreadcrumbs`
  supplies the diff editor's breadcrumbs source and `zoneWidget` supplies a
  widget base. Clipboard execution still uses native command overrides.
  `helix`, `hints`, `modal` and `vim` are local additions.
* The pin separately calls `registerEditorFeature` six times. The native
  window creates DocumentSemanticTokensFeature, TextualMultiDocumentHighlightFeature
  and DefaultDocumentColorProviderFeature. DefaultDropProvidersFeature,
  DefaultPasteProvidersFeature and SuggestInlineCompletions still lack
  corresponding feature registrations.
* The editor registers all 48 descriptors before eager construction. The
  terminal still supplies views and services later than the browser. A
  controller can exist before its native widget can display anything.
  Content hover creates its wrapper on first view and model attachment.
  VS Code delays this until the first request for the widget.
* The terminal dispatches some suggestion, hover, snippet and highlight
  input in `editorInputActions.zig`. VS Code uses editor events, context keys
  and registered commands. SnippetController2 schedules choice suggestions
  on the window queue. SuggestModel consumes the options directly. The
  upstream choice completion provider, idle widget creation and some command
  preconditions remain missing. Link queries still run on demand.
  LinkDetector still lacks continuous URL detection and link decorations.
  The definition contribution uses ClickLinkGesture for editor mouse events.
* Clipboard transport and transfer conversion live in PasteDropHost. The
  service can detach and reattach without replacing the editor controllers.
  The terminal extension host exposes one active inline provider connection.
  Provider ordering, timeout and protocol list disposal remain in the adapter.
  Context menus use the ported action registrations. The scrollbar submenu,
  rich definition hover previews and editable multi-file peek previews remain
  incomplete. See [terminal boundaries](terminal-ui.md#native-context-menus).
* ChangeIndentationSizeAction owns each pending pick and targets the original
  live model. The window queue provides the 50 ms delay. The default tab size
  still comes from configuration because the ported model service lacks
  `getCreationOptions`.

* The terminal renders the color picker in its own content widget. The
  hover controller coordinates its visibility with other hover content.
  It uses a cell grid in place of the canvas. Unicode hover actions appear
  on the hover status bar. The section header detector supplies minimap
  metadata, but the terminal has no raster minimap to paint it.
* The window queue supplies the timing for color detection and linked
  editing. Both use the shared language feature debounce service, keyed by
  model and matching providers. The native execute-provider commands take a resolved
  model and an arena for their results.

## Regression coverage

* The [installed editor workflow](../scripts/e2e/cases/editor.e2e)
  confirms the unusual terminator prompt and verifies that saving removes
  line separators and paragraph separators.
* [Color picker tests](../src/vs/editor/contrib/colorPicker/test/browser)
  exercise provider fallback, tracked ranges, the swatch limit, color
  formats, focus, pointer release, undo and activation modes.
  The [installed picker workflow](../scripts/e2e/cases/color-picker.e2e)
  opens the picker from the palette, clicks a different color presentation,
  applies it and checks the saved file.
* [Linked editing tests](../src/vs/editor/contrib/linkedEditing/test/browser/linkedEditing.test.zig)
  cover all 42 active upstream cases for insertion, quick edits, selections,
  word patterns, paste, deletion, undo, redo and multiline ranges. A separate
  case checks paired edits, undo and model detachment.

* [codeEditorWidget.test.zig](../src/vs/editor/test/browser/widget/codeEditorWidget.test.zig)
  exercises eager lookup of a later registration, phase selection before a
  view exists, lazy widget identity, model swaps, independent link requests,
  synchronous and deferred completion, multiple selections and cancellation.
  It checks paste range and indentation edits, marker severity, matching text
  and Find suppression, definition link ranges and inline request cancellation.
  It also constructs Suggest before a pooled editor has a model. The initial
  selection matches [SuggestModel](../vscode/src/vs/editor/contrib/suggest/browser/suggestModel.ts)
  at line 1, column 1 until the model supplies a cursor.
* [diffEditorWidget.test.zig](../src/vs/editor/test/browser/widget/diffEditorWidget.test.zig)
  exercises separate CodeLens controllers in both panes. The multi-diff
  fixture in [extensionHostAdapter.zig](../src/vs/workbench/api/browser/extensionHostAdapter.zig)
  checks retained controllers and widgets when an editor is recycled.
* [codeEditorContributions.zig](../src/vs/editor/browser/widget/codeEditor/codeEditorContributions.zig)
  tests the instantiation phases and round-trips state for arbitrary IDs.
* [workbench.test.zig](../src/tui/workbench.test.zig) exercises Quick Fix in
  both diff editors, message listener cleanup, the delayed indentation picker,
  command registration order and Markdown navigation.
* The installed [Markdown workflow](../scripts/e2e/cases/markdown.e2e)
  opens two links from the same editor across a focus change.
  [Multi-diff folding](../scripts/e2e/cases/multi-diff-folding.e2e)
  scrolls past a folded diff and back through the editor pool.
