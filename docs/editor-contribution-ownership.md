# Editor contribution ownership

The reference is VS Code 1.147.0 at
`e31c2e52f563620846caab877103f630ea361b9c`. This audit covers registration,
construction, resolution, model and view attachment, and disposal. It counts
the 48 calls to `registerEditorContribution` in
`vscode/src/vs/editor/contrib`. Editor actions, editor features, services and
registrations made outside that subtree have separate lifetimes.

Of the 48 registrations, **25** have an editor descriptor with the upstream
ID and phase before any native view mounts. **23** remain missing. Ten are
in directories that have other ported code and 13 are in directories absent
from the port. The tables cover all 46 local contribution directories.
Registration parity alone does not imply feature parity.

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
| cursorUndo | `editor.contrib.cursorUndoRedoController` | Eager | CursorUndoRedoController subscribes to selection and content changes and clears history on model replacement. |
| find | `editor.contrib.findController` | Eager | FindController retains the widget and query, replaces the search model and saves its own state. |
| folding | `editor.contrib.folding` | Eager | FoldingController owns model attachment and the folding memento. |
| format | `editor.contrib.autoFormat` | BeforeFirstInteraction | FormatOnType owns provider and typing subscriptions. |
| gotoError | `editor.contrib.markerController` | Lazy | MarkerController owns marker navigation, list and widget subscriptions. |
| hover | `editor.contrib.contentHover` | BeforeFirstInteraction | ContentHoverController owns the retained wrapper. MountedHover attaches participants for each view and model. |
| hover | `editor.contrib.marginHover` | BeforeFirstInteraction | GlyphHoverController listens for view changes, keeps its editor identity and releases model listeners on detach. |
| inPlaceReplace | `editor.contrib.inPlaceReplaceController` | Lazy | InPlaceReplaceController owns requests and replacement highlighting. |
| inlayHints | `editor.contrib.InlayHints` | AfterFirstRender | InlayHintsController owns provider listeners, fragments and decorations. The capital I is significant. |
| links | `editor.linkDetector` | AfterFirstRender | LinkDetector owns pending work per editor and cancels it on model, language or provider changes and disposal. Open Link uses the focused or active editor. |
| message | `editor.contrib.messageController` | Lazy | MessageController owns its widget, blur callback and listeners for the visible message. |
| multicursor | `editor.contrib.multiCursorController` | Lazy | MultiCursorSelectionController owns the selection session. |
| parameterHints | `editor.controller.parameterHints` | BeforeFirstInteraction | ParameterHintsController owns the model and widget and reacts to registry and view attachment. |
| rename | `editor.contrib.renameController` | Lazy | RenameController manages the input, model changes and provider requests. |
| semanticTokens | `editor.contrib.viewportSemanticTokens` | AfterFirstRender | ViewportSemanticTokensContribution handles visible ranges. Full-document requests belong to a separate feature. |
| smartSelect | `editor.contrib.smartSelectController` | Lazy | SmartSelectContribution owns the selection chain and provider work. |
| snippet | `snippetController2` | Lazy | SnippetController2 owns the session. Suggest and bulk edits request it through the editor. |
| stickyScroll | `store.contrib.stickyScrollController` | AfterFirstRender | StickyScrollController owns the provider and widget. It attaches the overlay when the native host arrives. |
| suggest | `editor.contrib.suggestController` | BeforeFirstInteraction | SuggestController retains the model and widgets across view reattachment. It leaves the snippet controller lazy. |
| wordHighlighter | `editor.contrib.wordHighlighter` | Eager | WordHighlighterContribution owns per-model highlighting and its view-state entry. |

## Missing owners in partially ported directories

| Directory | Missing upstream registration and phase | Current path and consequence |
| --- | --- | --- |
| dropOrPasteInto | [CopyPasteController](../vscode/src/vs/editor/contrib/dropOrPasteInto/browser/copyPasteContribution.ts), Eager. [DropIntoEditorController](../vscode/src/vs/editor/contrib/dropOrPasteInto/browser/dropIntoEditorContribution.ts), BeforeFirstInteraction. | [PasteDropHost.Binding](../src/vs/editor/contrib/dropOrPasteInto/browser/pasteDropHost.zig) constructs both controllers together. Their lifetime follows the host binding and the editor cannot resolve either by ID. Move construction and cancellation to editor registrations, retaining clipboard transport and transfer conversion at the boundary. |
| inlineCompletions | [InlineCompletionsController](../vscode/src/vs/editor/contrib/inlineCompletions/browser/inlineCompletions.contribution.ts), Eventually | [ExtensionHostAdapter](../src/vs/workbench/api/browser/extensionHostAdapter.zig) owns an [active-editor session](../src/vs/workbench/api/browser/inlineCompletionSession.zig). The editor has ghost text and model helpers. Split editors still lack independent controller lifetimes. |
| contextmenu | [ContextMenuController](../vscode/src/vs/editor/contrib/contextmenu/browser/contextmenu.ts), BeforeFirstInteraction | [editorInputActions](../src/vs/editor/contrib/editorInputActions.zig) dispatches a diff-specific right click to `contextmenu/browser/contextmenu.zig`. It bypasses the normal editor controller and event subscriptions. |
| format | [FormatOnPaste](../vscode/src/vs/editor/contrib/format/browser/formatActions.ts), BeforeFirstInteraction | Formatting actions and FormatOnType exist. The paste-range listener in `formatActions.ts` is missing. |
| indentation | [AutoIndentOnPaste](../vscode/src/vs/editor/contrib/indentation/browser/indentation.ts), BeforeFirstInteraction | The conversion and size actions exist. The upstream paste listener is missing. FormatOnPaste and AutoIndentOnPaste need the editor's `onDidPaste` event. |
| gotoError | [MarkerSelectionStatus](../vscode/src/vs/editor/contrib/gotoError/browser/markerSelectionStatus.ts), AfterFirstRender | Marker navigation exists. The selection and marker subscriptions that own `selectionHasDiagnostics` are separate upstream. |
| gotoSymbol | [GotoDefinitionAtPositionEditorContribution](../vscode/src/vs/editor/contrib/gotoSymbol/browser/link/goToDefinitionAtPosition.ts), BeforeFirstInteraction | Navigation actions and provider calls exist. The editor contribution for definition gestures is missing. |
| multicursor | [SelectionHighlighter](../vscode/src/vs/editor/contrib/multicursor/browser/multicursor.ts), AfterFirstRender | The selection controller exists. Selection highlighting and its listener lifetime have a separate owner upstream. |
| peekView | [PeekContextController](../vscode/src/vs/editor/contrib/peekView/browser/peekView.ts), Eager | PeekViewWidget renders the UI. The embedded-editor context key owner is missing. |

The 13 registrations without a local directory are HoverColorPickerContribution,
StandaloneColorPickerController, ColorDetector, DragAndDropController,
FloatingEditorToolbar, LinkedEditingContribution, LongLinesHelper,
MiddleScrollController, PlaceholderTextContribution, ReadOnlyMessageController,
SectionHeaderDetector, UnicodeHighlighter and UnusualLineTerminatorsDetector.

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
  window directly creates DocumentSemanticTokensFeature and
  TextualMultiDocumentHighlightFeature. DefaultDropProvidersFeature,
  DefaultPasteProvidersFeature, SuggestInlineCompletions and
  DefaultDocumentColorProviderFeature lack corresponding feature registrations.
* The editor registers all 25 descriptors before eager construction. The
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
  Continuous link detection, decorations and ClickLinkGesture are missing.
* ChangeIndentationSizeAction owns each pending pick and targets the original
  live model. The window queue provides the 50 ms delay. The default tab size
  still comes from configuration because the ported model service lacks
  `getCreationOptions`.

## Regression coverage

* [codeEditorWidget.test.zig](../src/vs/editor/test/browser/widget/codeEditorWidget.test.zig)
  exercises eager lookup of a later registration, phase selection before a
  view exists, lazy widget identity, model swaps, independent link requests,
  synchronous and deferred completion, multiple selections and cancellation.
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
