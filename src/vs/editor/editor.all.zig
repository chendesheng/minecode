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
const shortcut_commands = widget.shortcut_actions ++
    folding.shortcuts ++
    comment.shortcuts ++
    lines_operations.shortcuts ++
    indentation.shortcuts ++
    bracket_matching.shortcuts ++
    multicursor.shortcuts ++
    smart_select.shortcuts ++
    in_place_replace.shortcuts;

pub fn registerShortcutKeybindings(registry: *@import("../platform/keybinding/common/keybindingsRegistry.zig").KeybindingsRegistry) !void {
    for (shortcut_commands) |action| {
        for (action.keybindings) |rule| {
            var keybinding = rule;
            keybinding.id = action.id;
            _ = try registry.registerKeybindingRule(keybinding);
        }
    }
    for (@import("contrib/clipboard/browser/clipboard.zig").editor_keybindings) |rule| {
        _ = try registry.registerKeybindingRule(rule);
    }
}

/// Registers the symbol icon colors that upstream contributes by importing
/// `symbolIcons.ts` for its module side effect.
pub fn registerSymbolIconColors(registry: *@import("../platform/theme/common/colorUtils.zig").ColorRegistry) !void {
    try @import("contrib/symbolIcons/browser/symbolIcons.zig").register(registry);
}

/// Raw inline-completion rules registered outside editor actions
/// (`commands.ts` calls `KeybindingsRegistry.registerKeybindingRule`).
pub fn registerInlineCompletionKeybindings(registry: *@import("../platform/keybinding/common/keybindingsRegistry.zig").KeybindingsRegistry) !void {
    try @import("contrib/inlineCompletions/browser/controller/commands.zig").registerKeybindings(registry);
}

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
    try editor.registerEditorContribution(@import("contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController, .lazy);
    try editor.registerEditorContribution(@import("contrib/links/browser/links.zig").LinkDetector, .after_first_render);
    try editor.registerEditorContribution(snippet.SnippetController2, .lazy);
    try @import("contrib/dropOrPasteInto/browser/copyPasteContribution.zig").registerEditorContribution(editor);
    try @import("contrib/dropOrPasteInto/browser/dropIntoEditorContribution.zig").registerEditorContribution(editor);
    try editor.registerEditorContribution(@import("contrib/gotoError/browser/markerSelectionStatus.zig").MarkerSelectionStatus, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/peekView/browser/peekView.zig").PeekContextController, .eager);
    try editor.registerEditorContribution(@import("contrib/format/browser/formatActions.zig").FormatOnPaste, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/indentation/browser/indentation.zig").AutoIndentOnPaste, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/multicursor/browser/multicursor.zig").SelectionHighlighter, .after_first_render);
    try editor.registerEditorContribution(@import("contrib/contextmenu/browser/contextmenu.zig").ContextMenuController, .before_first_interaction);
    try editor.registerEditorContribution(@import("contrib/inlineCompletions/browser/inlineCompletions.contribution.zig").InlineCompletionsController, .eventually);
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
    for (@import("contrib/inlineCompletions/browser/inlineCompletions.contribution.zig").editor_actions) |action| try registrar.registerEditorAction(action);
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
    try navigation.registerContextMenu(registrar.menus);
    for (navigation.actionDescriptors()) |action| try registrar.registerEditorAction(action);
    for (navigation.genericActions()) |action| try registrar.registerAction(action);
    for (navigation.referenceActions()) |action| try registrar.registerEditorAction(action);
    try registrar.platform.registerCommandAlias("goToNextReferenceFromEmbeddedEditor", "goToNextReference");
    try registrar.platform.registerCommandAlias("goToPreviousReferenceFromEmbeddedEditor", "goToPreviousReference");
    try registrar.platform.registerCommandAlias("closeReferenceSearchEditor", "closeReferenceSearch");
}

pub fn registerPostExtensionEditorActions(registrar: ActionRegistrar) !void {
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
    try registrar.registerEditorAction(@import("contrib/links/browser/links.zig").openLinkAction());
    try registrar.registerEditorAction(@import("contrib/dropOrPasteInto/browser/copyPasteContribution.zig").changePasteTypeAction);
    try registrar.registerEditorAction(@import("contrib/dropOrPasteInto/browser/dropIntoEditorContribution.zig").changeDropTypeAction);
}

pub const SymbolNavigationActionHost = @import("contrib/gotoSymbol/browser/goToCommands.zig").SymbolNavigationActionHost;

pub fn registerBuiltInContributions() void {
    @import("browser/editorExtensions.zig").EditorExtensionsRegistry(Editor).registerDefaultContributions(installContributions);
}

pub const updateDynamicCSSRules = @import("contrib/editorContribCss.zig").registerTheme;
pub const registerStylesheets = @import("contrib/editorContribCss.zig").register;

pub fn attachDiffBreadcrumbs(accessor: @import("../platform/instantiation/common/instantiation.zig").ServicesAccessor, diff: *@import("browser/widget/diffEditor/diffEditorWidget.zig").DiffEditorWidget) !void {
    if (diff.breadcrumbs_factory != null) return;
    const features = try accessor.get(@import("common/services/languageFeatures.zig").language_features_service_id);
    const models = try accessor.get(@import("contrib/documentSymbols/browser/outlineModel.zig").outline_model_service_id);
    const factory = try @import("contrib/diffEditorBreadcrumbs/browser/contribution.zig").Factory.create(diff.allocator, features.*, models);
    try diff.attachBreadcrumbs(factory);
}

/// Editor-scoped provider registrations from editor.all.ts. Minecode can
/// activate these after editors have opened. Keep the registries at a stable
/// address until the last editor and its language providers have detached.
pub const EditorFeatures = struct {
    const browser = @import("browser/editorBrowser.zig");
    const Subscription = @import("../base/common/event.zig").SignalSubscription;
    const Features = @import("common/services/languageFeaturesService.zig").LanguageFeaturesService;
    const language = @import("common/services/languageFeatures.zig");
    const PasteDropHost = @import("contrib/dropOrPasteInto/browser/pasteDropHost.zig").PasteDropHost;
    const Accessor = @import("../platform/instantiation/common/instantiation.zig").ServicesAccessor;
    const marker_service = @import("../platform/markers/common/markerService.zig");
    const Markers = marker_service.MarkerService;
    const Decorations = @import("common/services/markerDecorationsService.zig").MarkerDecorationsService;
    const navigation = @import("contrib/gotoError/browser/markerNavigationService.zig");
    const Words = @import("contrib/suggest/browser/wordBasedSuggestions.zig").WordBasedCompletionProvider;
    const Highlights = @import("contrib/wordHighlighter/browser/textualHighlightProvider.zig").TextualMultiDocumentHighlightFeature;
    const Colors = @import("contrib/colorPicker/browser/defaultDocumentColorProvider.zig").DefaultDocumentColorProviderFeature;
    const semantic = @import("contrib/semanticTokens/browser/documentSemanticTokens.zig");
    const configuration = @import("../platform/configuration/common/configuration.zig");

    allocator: Allocator,
    features: *Features,
    api: language.ILanguageFeaturesService,
    markers: *Markers,
    decorations: *Decorations,
    marker_navigation: navigation.MarkerNavigationService,
    marker_api: navigation.IMarkerNavigationService,
    words: Words,
    snippet_registration: @import("../base/common/lifecycle.zig").IDisposable = .none,
    word_registration: @import("../base/common/lifecycle.zig").IDisposable = .none,
    highlights: *Highlights,
    colors: *Colors,
    paste_drop: ?*PasteDropHost = null,
    tokens: ?*semantic.DocumentSemanticTokensFeature = null,
    code_added: ?Subscription = null,
    diff_added: ?Subscription = null,

    pub fn create(accessor: Accessor, allocator: Allocator, io: Io, snippets: @import("common/languages/completion.zig").CompletionItemProvider) !*EditorFeatures {
        const markers = try accessor.get(marker_service.marker_service_id);
        const config = (try accessor.get(configuration.configuration_service_id)).*;
        const self = try allocator.create(EditorFeatures);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .features = try @import("common/services/languageFeaturesService.zig").getService(accessor),
            .api = undefined,
            .markers = markers,
            .decorations = undefined,
            .marker_navigation = .{ .allocator = allocator, .configuration = config, .markers = markers },
            .marker_api = undefined,
            .words = Words.init(),
            .highlights = undefined,
            .colors = undefined,
        };
        self.api = self.features.interface();
        self.marker_api = self.marker_navigation.interface();
        self.highlights = try Highlights.create(allocator, self.api);
        errdefer self.highlights.dispose();
        self.colors = try Colors.create(allocator, self.api);
        errdefer self.colors.dispose();
        self.decorations = try accessor.get(@import("common/services/markerDecorations.zig").marker_decorations_service_id);
        self.paste_drop = try PasteDropHost.create(accessor, allocator, io, self.api);
        errdefer self.detachEditors();
        // Adapt suggest.ts setSnippetSuggestSupport to the window registry.
        // Keep the registration before words for equal-scoring completions.
        self.snippet_registration = try self.features.completion_provider.register(.{ .language = "*" }, snippets);
        errdefer self.snippet_registration.dispose();
        self.word_registration = try self.features.completion_provider.register(.{ .language = "*" }, self.words.interface());
        return self;
    }

    pub fn registerServices(accessor: Accessor, self: *EditorFeatures) !void {
        const owner = try accessor.get(@import("../platform/instantiation/common/instantiationService.zig").instantiation_service_id);
        const services = owner.services;
        const window = owner.idle_queue orelse return error.MissingWindowQueue;
        const editors = try accessor.get(@import("browser/services/codeEditorService.zig").code_editor_service_id);
        const models = try accessor.get(@import("common/services/modelService.zig").model_service_id);
        const resources = try @import("common/services/textResourceConfigurationService.zig").getService(accessor);
        const config = try accessor.get(configuration.configuration_service_id);
        const themes = try accessor.get(@import("../platform/theme/common/themeService.zig").theme_service_id);
        self.tokens = try semantic.DocumentSemanticTokensFeature.create(self.allocator, models.*, &self.features.document_semantic_tokens_provider, window, resources, config.on_did_change_configuration, themes.*);
        if (editors.on_code_editor_add) |added| self.code_added = try added.listenDisposable(self, onCodeEditorAdd);
        if (editors.on_diff_editor_add) |added| self.diff_added = try added.listenDisposable(self, onDiffEditorAdd);
        // Publish the two borrowed instances together. A failed allocation
        // must leave no reference to this owner in the service collection.
        inline for (.{ semantic.document_semantic_tokens_id, navigation.marker_navigation_service_id }) |Id| {
            if (services.get(Id)) |old| {
                if (!old.matchesType(Id)) return error.ServiceTypeMismatch;
            }
        }
        try services.ensureUnusedCapacity(2);
        _ = try services.set(semantic.document_semantic_tokens_id, self.tokens.?);
        _ = try services.set(navigation.marker_navigation_service_id, &self.marker_api);

        // Minecode can activate providers after restoring editors. The
        // registry includes split controls and materialized Multi Diff items.
        for (editors.listCodeEditors()) |editor| self.attachEditor(editor);
        for (editors.listDiffEditors()) |diff| self.attachDiff(diff);
    }

    fn attachEditor(self: *EditorFeatures, control: browser.ICodeEditor) void {
        const editor = Editor.fromInterface(control) orelse return;
        editor.attachLanguageServices(self.features, self.markers, self.decorations);
    }

    fn attachDiff(self: *EditorFeatures, diff: browser.IDiffEditor) void {
        if (diff.getOriginalEditor()) |original| self.attachEditor(original);
        if (diff.getModifiedEditor()) |modified| self.attachEditor(modified);
    }

    fn onCodeEditorAdd(editor: browser.ICodeEditor, self: *EditorFeatures) !void {
        self.attachEditor(editor);
    }

    fn onDiffEditorAdd(diff: browser.IDiffEditor, self: *EditorFeatures) !void {
        self.attachDiff(diff);
    }

    pub fn detachEditors(self: *EditorFeatures) void {
        if (self.paste_drop) |host| {
            host.deinit();
            self.allocator.destroy(host);
            self.paste_drop = null;
        }
        if (self.code_added) |listener| listener.dispose();
        self.code_added = null;
        if (self.diff_added) |listener| listener.dispose();
        self.diff_added = null;
    }

    // Editor contributions can outlive configuration and theme services
    // during teardown. Stop their requests while the models are still live.
    pub fn shutdown(self: *EditorFeatures) void {
        self.detachEditors();
        // The snippet provider borrows a workbench singleton. Unregister
        // while both the service and the language registry are live.
        self.snippet_registration.dispose();
        self.snippet_registration = .none;
        if (self.tokens) |tokens| tokens.shutdown();
    }

    pub fn disposeTokens(self: *EditorFeatures) void {
        if (self.tokens) |tokens| tokens.dispose();
        self.tokens = null;
    }

    pub fn deinit(self: *EditorFeatures) void {
        self.detachEditors();
        self.disposeTokens();
        self.word_registration.dispose();
        self.snippet_registration.dispose();
        self.highlights.dispose();
        self.colors.dispose();
        self.marker_navigation.deinit();
        self.allocator.destroy(self);
    }
};
