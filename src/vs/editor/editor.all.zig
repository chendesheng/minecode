// Port of `src/vs/editor/editor.all.ts`.
// The terminal entry point composes the built-in editor contributions.
const ViewBinding = @import("browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const std = @import("std");
const widget = @import("browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const Editor = widget.Editor;
const folding = @import("contrib/folding/browser/folding.zig");
const comment = @import("contrib/comment/browser/comment.zig");
const lines_operations = @import("contrib/linesOperations/browser/linesOperations.zig");
const indentation = @import("contrib/indentation/browser/indentation.zig");
const bracket_matching = @import("contrib/bracketMatching/browser/bracketMatching.zig");
const multicursor = @import("contrib/multicursor/browser/multicursor.zig");
const smart_select = @import("contrib/smartSelect/browser/smartSelect.zig");
const in_place_replace = @import("contrib/inPlaceReplace/browser/inPlaceReplace.zig");
const format = @import("contrib/format/browser/formatActions.zig");
const snippet = @import("contrib/snippet/browser/snippetController2.zig");
const cursor_undo = @import("contrib/cursorUndo/browser/cursorUndo.zig");
const CreateOptions = Editor.CreateOptions;
const LoadedText = widget.LoadedText;
const language_catalog = @import("common/services/languageCatalog.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Built-in editor commands and their upstream `kbOpts`. The window registers
/// these defaults once in its `KeybindingsRegistry`; each editor only keeps
/// the command executor table.
pub const shortcut_commands = widget.shortcut_actions ++
    folding.shortcuts ++
    comment.shortcuts ++
    lines_operations.shortcuts ++
    indentation.shortcuts ++
    bracket_matching.shortcuts ++
    multicursor.shortcuts ++
    smart_select.shortcuts ++
    in_place_replace.shortcuts;

pub fn installContributions(editor: *Editor) !void {
    const view_binding = try ViewBinding.ensure(editor);
    view_binding.contribution_input = &@import("contrib/editorInputActions.zig").view_input;
    editor.contribution_shortcuts = &(folding.shortcuts ++
        comment.shortcuts ++
        lines_operations.shortcuts ++
        indentation.shortcuts ++
        bracket_matching.shortcuts ++
        multicursor.shortcuts ++
        smart_select.shortcuts ++
        in_place_replace.shortcuts);
    try editor.registerEditorContribution(@import("contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution, .eager);
    try editor.registerEditorContribution(@import("contrib/semanticTokens/browser/viewportSemanticTokens.zig").ViewportSemanticTokensContribution, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/parameterHints/browser/parameterHints.zig").ParameterHintsController, .before_first_interaction);
    try @import("contrib/stickyScroll/browser/stickyScrollContribution.zig").install(editor);
    try editor.registerEditorContribution(@import("contrib/find/browser/findController.zig").FindController, .eager);
    try editor.registerEditorContribution(@import("contrib/rename/browser/rename.zig").RenameController, .lazy);
    try @import("contrib/hover/browser/hoverContribution.zig").register(editor);
    try editor.registerEditorContribution(@import("contrib/codelens/browser/codelensController.zig").CodeLensContribution, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/suggest/browser/suggestController.zig").SuggestController, .before_first_interaction);
    try @import("contrib/codeAction/browser/codeActionContributions.zig").register(editor);
    try editor.registerEditorContribution(@import("contrib/message/browser/messageController.zig").MessageController, .lazy);
    try editor.registerEditorContribution(@import("contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/gotoError/browser/gotoError.zig").MarkerController, .lazy);
    try editor.registerEditorContribution(@import("contrib/anchorSelect/browser/anchorSelect.zig").SelectionAnchorController, .lazy);
    try editor.registerEditorContribution(format.FormatOnType, .before_first_interaction);
    try editor.registerEditorContribution(bracket_matching.BracketMatchingContribution, .after_first_render);
    try editor.registerEditorContribution(multicursor.MultiCursorSelectionController, .lazy);
    try editor.registerEditorContribution(smart_select.SmartSelectContribution, .lazy);
    try editor.registerEditorContribution(folding.FoldingController, .eager);
    try editor.registerEditorContribution(in_place_replace.InPlaceReplaceController, .lazy);
    try editor.registerEditorContribution(@import("contrib/links/browser/links.zig").LinkDetector, .after_first_render);
    try editor.registerEditorContribution(snippet.SnippetController2, .lazy);
    try editor.registerEditorContribution(@import("contrib/dropOrPasteInto/browser/copyPasteController.zig").CopyPasteController, .eager);
    try editor.registerEditorContribution(@import("contrib/dropOrPasteInto/browser/dropIntoEditorController.zig").DropIntoEditorController, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/gotoError/browser/markerSelectionStatus.zig").MarkerSelectionStatus, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/peekView/browser/peekView.zig").PeekContextController, .eager);
    try editor.registerEditorContribution(@import("contrib/format/browser/formatActions.zig").FormatOnPaste, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/indentation/browser/indentation.zig").AutoIndentOnPaste, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/multicursor/browser/multicursor.zig").SelectionHighlighter, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/contextmenu/browser/contextmenu.zig").ContextMenuController, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/inlineCompletions/browser/controller/inlineCompletionsController.zig").InlineCompletionsController, .eventually);
    try editor.registerEditorContribution(@import("contrib/gotoSymbol/browser/link/goToDefinitionAtPosition.zig").GotoDefinitionAtPositionEditorContribution, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/unusualLineTerminators/browser/unusualLineTerminators.zig").UnusualLineTerminatorsDetector, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/longLinesHelper/browser/longLinesHelper.zig").LongLinesHelper, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/readOnlyMessage/browser/contribution.zig").ReadOnlyMessageController, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/placeholderText/browser/placeholderTextContribution.zig").PlaceholderTextContribution, .eager);
    try editor.registerEditorContribution(@import("contrib/middleScroll/browser/middleScrollController.zig").MiddleScrollController, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/dnd/browser/dnd.zig").DragAndDropController, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/linkedEditing/browser/linkedEditing.zig").LinkedEditingContribution, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/floatingMenu/browser/floatingMenu.zig").FloatingEditorToolbar, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/sectionHeaders/browser/sectionHeaders.zig").SectionHeaderDetector, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/unicodeHighlighter/browser/unicodeHighlighter.zig").UnicodeHighlighter, .after_first_render);
    try @import("contrib/colorPicker/browser/colorPickerContribution.zig").register(editor);
    try editor.registerEditorContribution(cursor_undo.CursorUndoRedoController, .eager);
}

pub fn createDetached(allocator: Allocator, io: Io, width: usize, height: usize, options: CreateOptions) !*Editor {
    registerBuiltInContributions();
    return Editor.createDetached(allocator, io, width, height, options);
}

pub fn createViewFromDocument(document: *widget.EditorDocument, width: usize, height: usize, options: CreateOptions) !*Editor {
    registerBuiltInContributions();
    return Editor.createViewFromDocument(document, width, height, options);
}

/// Creates an empty document at `path`. The editor package performs no
/// file I/O: file-backed callers resolve and decode the file in the
/// workbench first and use a `*FromLoadedText` or `createFromText`
/// constructor. This overload remains for generated and in-memory
/// documents whose initial contents are populated by their producer.
pub fn create(allocator: Allocator, io: Io, path: []const u8, width: usize, height: usize) !*Editor {
    registerBuiltInContributions();
    return Editor.create(allocator, io, path, width, height);
}

pub fn createWithOptions(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    width: usize,
    height: usize,
    options: CreateOptions,
) !*Editor {
    registerBuiltInContributions();
    return Editor.createWithOptions(allocator, io, path, width, height, options);
}

/// Creates an editor whose language detection and configuration come from
/// the workbench-owned language catalog.
pub fn createWithLanguageCatalog(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
) !*Editor {
    registerBuiltInContributions();
    return Editor.createWithLanguageCatalog(allocator, io, path, width, height, catalog);
}

pub fn createWithLanguageCatalogOptions(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
    options: CreateOptions,
) !*Editor {
    registerBuiltInContributions();
    return Editor.createWithLanguageCatalogOptions(allocator, io, path, width, height, catalog, options);
}

pub fn createFromTextWithLanguageCatalog(
    allocator: Allocator,
    io: Io,
    text: []const u8,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
) !*Editor {
    registerBuiltInContributions();
    return Editor.createFromTextWithLanguageCatalog(allocator, io, text, path, width, height, catalog);
}

pub fn createWithLanguageCatalogFromLoadedText(
    allocator: Allocator,
    io: Io,
    loaded: *const LoadedText,
    path: []const u8,
    width: usize,
    height: usize,
    catalog: ?*const language_catalog.LanguageCatalog,
    options: CreateOptions,
) !*Editor {
    registerBuiltInContributions();
    return Editor.createWithLanguageCatalogFromLoadedText(allocator, io, loaded, path, width, height, catalog, options);
}

pub fn createFromText(allocator: Allocator, io: Io, text: []const u8, path: []const u8, width: usize, height: usize) !*Editor {
    registerBuiltInContributions();
    return Editor.createFromText(allocator, io, text, path, width, height);
}

pub fn createFromTextWithOptions(allocator: Allocator, io: Io, text: []const u8, path: []const u8, width: usize, height: usize, options: CreateOptions) !*Editor {
    registerBuiltInContributions();
    return Editor.createFromTextWithOptions(allocator, io, text, path, width, height, options);
}

/// Builds an editor from text the caller already read and decoded on a
/// worker thread. Used by `Workbench.requestOpenPath` so the TUI thread
/// never performs the disk read/realpath.
pub fn createFromLoadedText(
    allocator: Allocator,
    io: Io,
    loaded: *const LoadedText,
    path: []const u8,
    width: usize,
    height: usize,
    options: CreateOptions,
) !*Editor {
    registerBuiltInContributions();
    return Editor.createFromLoadedText(allocator, io, loaded, path, width, height, options);
}

const ActionRegistrar = @import("../platform/actions/common/actions.zig").ActionRegistrar;
const sticky_actions = @import("contrib/stickyScroll/browser/stickyScrollActions.zig");
const hover_actions = @import("contrib/hover/browser/hoverActions.zig");

pub fn registerSingletonServices(registry: *@import("../platform/instantiation/common/extensions.zig").SingletonRegistry) !void {
    try @import("contrib/documentSymbols/browser/outlineModel.zig").registerSingleton(registry);
    try @import("contrib/codelens/browser/codeLensCache.zig").registerSingleton(registry);
    try @import("common/services/languageFeatureDebounce.zig").registerSingleton(registry);
    try @import("common/services/textResourceConfigurationService.zig").registerSingleton(registry);
}

pub fn registerAccessibleViews(registry: *@import("../platform/accessibility/browser/accessibleViewRegistry.zig").AccessibleViewRegistry) !void {
    try registry.register(@import("contrib/hover/browser/hoverAccessibleViews.zig").HoverAccessibleView.registration);
    try registry.register(@import("contrib/hover/browser/hoverAccessibleViews.zig").HoverAccessibilityHelp.registration);
}

pub fn registerConfigurations(registry: *@import("../platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry) !void {
    try registry.registerConfiguration("editor", &@import("contrib/codeAction/browser/codeActionContributions.zig").properties);
    try @import("common/config/editorConfigurationSchema.zig").registerEditorConfiguration(registry);
}

pub fn registerDiffEditorActions(registrar: ActionRegistrar) !void {
    const diff_contribution = @import("browser/widget/diffEditor/diffEditor.contribution.zig");
    for (diff_contribution.editor_actions) |action| try registrar.registerAction(action);
    try diff_contribution.registerMenus(registrar.menus);
    try diff_contribution.registerAliases(registrar.platform);
    try registrar.registerAction(@import("contrib/toggleTabFocusMode/browser/toggleTabFocusMode.zig").ToggleTabFocusModeAction.action);
}

pub fn registerActions(registrar: ActionRegistrar) !void {
    try registrar.registerEditorAction(@import("contrib/contextmenu/browser/contextmenu.zig").show_context_menu_action);
    for (@import("browser/coreCommands.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/cursorUndo/browser/cursorUndo.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/clipboard/browser/clipboard.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/caretOperations/browser/caretOperations.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    try registrar.registerEditorAction(@import("contrib/caretOperations/browser/transpose.zig").action);
    for (@import("contrib/wordOperations/browser/wordOperations.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/wordPartOperations/browser/wordPartOperations.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/find/browser/findController.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    try @import("contrib/suggest/browser/suggestController.zig").registerMenus(registrar.menus);
    for (@import("contrib/suggest/browser/suggestController.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/comment/browser/comment.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/linesOperations/browser/linesOperations.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/linesOperations/browser/linesOperations.zig").indent_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/insertFinalNewLine/browser/insertFinalNewLine.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/lineSelection/browser/lineSelection.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/multicursor/browser/multicursor.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    try registrar.registerEditorAction(@import("contrib/tokenization/browser/tokenization.zig").force_retokenize_action);
    for (@import("contrib/bracketMatching/browser/bracketMatching.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/smartSelect/browser/smartSelect.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/format/browser/formatActions.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    try registrar.registerEditorAction(@import("contrib/indentation/browser/indentation.zig").detect_action);
    for (@import("contrib/indentation/browser/indentation.zig").size_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/indentation/browser/indentation.zig").conversion_actions) |action| try registrar.registerEditorAction(action);
    try registrar.registerEditorAction(@import("contrib/wordHighlighter/browser/wordHighlighter.zig").trigger_action);
    for (@import("contrib/inPlaceReplace/browser/inPlaceReplace.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/indentation/browser/indentation.zig").reindent_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/folding/browser/folding.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (sticky_actions.editor_actions) |action| try registrar.registerEditorAction(action);
    try @import("contrib/colorPicker/browser/colorPickerContribution.zig").registerActions(registrar);
    try registrar.registerAction(@import("contrib/linkedEditing/browser/linkedEditing.zig").execute_provider_action);
    for (@import("contrib/unicodeHighlighter/browser/unicodeHighlighter.zig").editor_actions) |action| try registrar.registerAction(action);
    for (@import("contrib/linkedEditing/browser/linkedEditing.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/anchorSelect/browser/anchorSelect.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    try registrar.registerEditorAction(@import("contrib/codelens/browser/codelensController.zig").show_lenses_action);
    try registrar.registerAction(@import("contrib/codelens/browser/codelens.zig").execute_provider_action);
    try registrar.registerAction(@import("contrib/wordHighlighter/browser/wordHighlighter.zig").execute_provider_action);
    for (@import("contrib/hover/browser/getHover.zig").execute_provider_actions) |action| try registrar.registerAction(action);
    for (@import("contrib/gotoSymbol/browser/goToSymbol.zig").execute_provider_actions) |action| try registrar.registerAction(action);
    try registrar.registerAction(@import("contrib/codeAction/browser/codeAction.zig").execute_provider_action);
    for (@import("contrib/wordHighlighter/browser/wordHighlighter.zig").navigation_actions) |action| try registrar.registerEditorAction(action);
}

pub fn registerSymbolNavigationActions(registrar: ActionRegistrar, navigation: *SymbolNavigationActionHost) !void {
    for (navigation.actionDescriptors()) |action| try registrar.registerEditorAction(action);
    for (navigation.genericActions()) |action| try registrar.registerAction(action);
    for (navigation.referenceActions()) |action| try registrar.registerEditorAction(action);
}

pub const OpenUrlHost = @import("contrib/links/browser/links.zig").OpenUrlHost;

pub fn registerPostExtensionEditorActions(registrar: ActionRegistrar, link_opener: *OpenUrlHost) !void {
    try registrar.registerEditorAction(hover_actions.show_or_focus_hover_action);
    try registrar.registerEditorAction(hover_actions.hide_hover_action);
    for (hover_actions.scroll_actions) |action| try registrar.registerEditorAction(action);
    for (hover_actions.verbosity_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/gotoError/browser/gotoError.zig").marker_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/snippet/browser/snippetController2.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/codeAction/browser/codeActionContributions.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("../platform/actionWidget/browser/actionWidget.zig").widget_actions) |action| try registrar.registerAction(action);
    try registrar.registerEditorAction(@import("contrib/message/browser/messageController.zig").leave_message_action);
    for (@import("contrib/parameterHints/browser/parameterHints.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    for (@import("contrib/rename/browser/rename.zig").editor_actions) |action| try registrar.registerEditorAction(action);
    try registrar.registerEditorAction(@import("contrib/links/browser/links.zig").openLinkAction(link_opener));
}

pub const SymbolNavigationActionHost = @import("contrib/gotoSymbol/browser/goToCommands.zig").SymbolNavigationActionHost;

pub fn registerBuiltInContributions() void {
    @import("browser/editorExtensions.zig").EditorExtensionsRegistry(Editor).registerDefaultContributions(installContributions);
}

pub const registerStylesheets = @import("contrib/editorContribCss.zig").register;

pub fn attachDiffBreadcrumbs(accessor: @import("../platform/instantiation/common/instantiation.zig").ServicesAccessor, diff: *@import("browser/widget/diffEditor/diffEditorWidget.zig").DiffEditorWidget) !void {
    if (diff.breadcrumbs_factory != null) return;
    const features = accessor.get(@import("common/services/languageFeatures.zig").language_features_service_id) catch |err| switch (err) {
        error.UnknownService => return,
        else => return err,
    };
    const models = try accessor.get(@import("contrib/documentSymbols/browser/outlineModel.zig").outline_model_service_id);
    const factory = try @import("contrib/diffEditorBreadcrumbs/browser/contribution.zig").Factory.create(diff.allocator, features.*, models);
    try diff.attachBreadcrumbs(factory);
}
