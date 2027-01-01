// Terminal editor widget: port of the model/view/controller subset of
// `src/vs/editor/browser/widget/codeEditor/codeEditorWidget.ts`, its
// `ViewModelImpl` and `CursorsController`.
//
// Terminal adaptation: upstream separates the `TextModel` from each editor's
// `CodeEditorWidget`/view model. This file keeps that split as
// `EditorDocument` (shared model, undo, language services, saved/dirty state)
// plus `Editor` (one independent view: wrapping, cursors, folding, scroll).
// Split editor groups create a second `Editor` over the same document.
// The stable widget address serves as the editor ID for decoration changes
// and injected-text projection, with ID zero reserved for shared decorations.
// Native block cursors may paint a selected grapheme separately. Their
// owner supplies the inverse mapping for selected-text matching.
//
// File lifecycle: upstream `TextFileEditorModel` owns save, reload and
// encoding while the editor owns only the text model. The terminal document
// therefore reaches the workbench-owned file lifecycle through the narrow
// `FileLifecycle` interface below. Editor-only documents leave it null; the
// editor never imports the text-file or working-copy services.
const offsetClamped = @import("../../../../base/common/numbers.zig").offsetClamped;
const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const editorBrowser = @import("../../editorBrowser.zig");
const view_input = @import("../../view/viewUserInputEvents.zig");
const CursorColumns = @import("../../../common/core/cursorColumns.zig").CursorColumns;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const ModelDecorationsChangeAccessor = @import("../../../common/model/textModel.zig").ModelDecorationsChangeAccessor;
const TextModelCreationOptions = @import("../../../common/model.zig").TextModelCreationOptions;
const PositionAffinity = @import("../../../common/model.zig").PositionAffinity;
const IdentifiedSingleEditOperation = @import("../../../common/model.zig").IdentifiedSingleEditOperation;
const ValidEditOperation = @import("../../../common/model.zig").ValidEditOperation;
const CursorStateComputer = @import("../../../common/model/editStack.zig").CursorStateComputer;
const UndoRedoService = @import("../../../../platform/undoRedo/common/undoRedoService.zig").UndoRedoService;
const ModelUndoRedoStore = @import("../../../common/services/modelService.zig").ModelUndoRedoStore;
const LanguageService = @import("../../../common/services/languageService.zig").LanguageService;
const LanguageIdCodec = @import("../../../common/languages.zig").LanguageIdCodec;
const languages = @import("../../../common/languages.zig");
const ProjectedViewModelLines = @import("../../../common/viewModel/viewModelLines.zig").ProjectedViewModelLines;
const ViewLayout = @import("../../../common/viewLayout/viewLayout.zig").ViewLayout;
const view_model_impl = @import("../../../common/viewModel/viewModelImpl.zig");
const scrollable_mod = @import("../../../../base/common/scrollable.zig");
const OutgoingViewModelEvent = @import("../../../common/viewModelEventDispatcher.zig").OutgoingViewModelEvent;
const CursorStateChangedEvent = @import("../../../common/viewModelEventDispatcher.zig").CursorStateChangedEvent;
const ContentSizeChangedEvent = @import("../../../common/viewModelEventDispatcher.zig").ContentSizeChangedEvent;
const ScrollChangedEvent = @import("../../../common/viewModelEventDispatcher.zig").ScrollChangedEvent;
const ViewModelEventDispatcher = @import("../../../common/viewModelEventDispatcher.zig").ViewModelEventDispatcher;
const ViewEventHandler = @import("../../../common/viewEventHandler.zig").ViewEventHandler;
const view_events = @import("../../../common/viewEvents.zig");
const CoordinatesConverter = @import("../../../common/viewModel/viewModelLines.zig").CoordinatesConverter;
const ViewLineData = @import("../../../common/viewModel.zig").ViewLineData;
const WordBreak = @import("../../../common/modelLineProjectionData.zig").WordBreak;
const WrappingIndent = @import("../../../common/config/editorOptions.zig").WrappingIndent;
const WordWrap = @import("../../../common/config/editorOptions.zig").WordWrap;
const WordWrapOverride = @import("../../../common/config/editorOptions.zig").WordWrapOverride;
const EditorOption = @import("../../../common/config/editorOptions.zig").EditorOption;
const TextEditorCursorStyle = @import("../../../common/config/editorOptions.zig").TextEditorCursorStyle;
const EditorWrappingInfo = @import("../../../common/config/editorOptions.zig").EditorWrappingInfo;
const ConfigurationChangedEvent = @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent;
const terminal_editor_config = @import("../../config/terminalEditorConfiguration.zig");
const EditorAutoIndentStrategy = @import("../../../common/config/editorOptions.zig").EditorAutoIndentStrategy;
const cursorCommon = @import("../../../common/cursorCommon.zig");
const CursorConfiguration = cursorCommon.CursorConfiguration;
const CursorContext = @import("../../../common/cursor/cursorContext.zig").CursorContext;
const CursorState = cursorCommon.CursorState;
const CursorChangeReason = @import("../../../common/cursorEvents.zig").CursorChangeReason;
const ICursorPositionChangedEvent = @import("../../../common/cursorEvents.zig").ICursorPositionChangedEvent;
const ICursorSelectionChangedEvent = @import("../../../common/cursorEvents.zig").ICursorSelectionChangedEvent;
const TextEditorSelectionSource = @import("../../../common/cursorEvents.zig").TextEditorSelectionSource;
const PartialCursorState = cursorCommon.PartialCursorState;
const SingleCursorState = cursorCommon.SingleCursorState;
const EditOperationType = cursorCommon.EditOperationType;
const CursorCollection = @import("../../../common/cursor/cursorCollection.zig").CursorCollection;
const TextModelCursorSimpleModel = @import("../../../common/cursor/textModelCursorSimpleModel.zig").TextModelCursorSimpleModel;
const CursorMoveCommands = @import("../../../common/cursor/cursorMoveCommands.zig").CursorMoveCommands;
const MoveOperations = @import("../../../common/cursor/cursorMoveOperations.zig").MoveOperations;
const DeleteOperations = @import("../../../common/cursor/cursorDeleteOperations.zig").DeleteOperations;
const TypeWithoutInterceptorsOperation = @import("../../../common/cursor/cursorTypeEditOperations.zig").TypeWithoutInterceptorsOperation;
const EnterOperation = @import("../../../common/cursor/cursorTypeEditOperations.zig").EnterOperation;
const AutoClosingOpenCharTypeOperation = @import("../../../common/cursor/cursorTypeEditOperations.zig").AutoClosingOpenCharTypeOperation;
const AutoIndentOperation = @import("../../../common/cursor/cursorTypeEditOperations.zig").AutoIndentOperation;
const EditOperationResult = cursorCommon.EditOperationResult;

const WordCharacterClassifier = @import("../../../common/core/wordCharacterClassifier.zig").WordCharacterClassifier;
const DefaultWordSeparators = @import("../../../common/core/wordCharacterClassifier.zig").DefaultWordSeparators;
const ModelLanguageChangedEvent = @import("../../../common/textModelEvents.zig").ModelLanguageChangedEvent;
const ModelContentChangedEvent = @import("../../../common/textModelEvents.zig").ModelContentChangedEvent;
const ModelTokensChangedEvent = @import("../../../common/textModelEvents.zig").ModelTokensChangedEvent;
const ModelOptionsChangedEvent = @import("../../../common/textModelEvents.zig").ModelOptionsChangedEvent;
const InternalModelContentChangeEvent = @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent;
const ModelDecorationsChangedEvent = @import("../../../common/textModelEvents.zig").ModelDecorationsChangedEvent;
const String = @import("../../../../base/common/strings.zig").String;
const strings = @import("../../../../base/common/strings.zig");
const language_configuration = @import("../../../common/languages/languageConfiguration.zig");
const EOL = @import("../../../common/core/misc/eolCounter.zig").EOL;
const editor_common = @import("../../../common/editorCommon.zig");
const ICommand = editor_common.ICommand;
const command_runner = @import("../../../common/commands/commandRunner.zig");
const ReplaceCommandCommand = @import("../../../common/commands/replaceCommand.zig").ReplaceCommand;
const FoldIcon = @import("../../viewParts/margin/foldingDecorations.zig").FoldIcon;
const language_configuration_registry = @import("../../../common/languages/languageConfigurationRegistry.zig");
const LanguageConfigurationService = language_configuration_registry.LanguageConfigurationService;
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
const CancellationTokenSource = @import("../../../../base/common/cancellation.zig").CancellationTokenSource;
const AttachedView = @import("../../../common/model/tokens/abstractSyntaxTokenBackend.zig").AttachedView;
const window_dispatch = @import("../../../../base/common/windowDispatch.zig");
const languagesAssociations = @import("../../../common/services/languagesAssociations.zig");
const input = @import("ui").input;
const ViewLines = @import("../../viewParts/viewLines/viewLines.zig").ViewLines;
const keybinding_dispatch = @import("../../services/keybindingDispatch.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybinding_registry = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const CommandRegistry = @import("../../../../platform/commands/common/commands.zig").CommandRegistry;
const ShiftCommand = @import("../../../common/commands/shiftCommand.zig").ShiftCommand;
const IShiftCommandOpts = @import("../../../common/commands/shiftCommand.zig").IShiftCommandOpts;
const ISingleEditOperation = @import("../../../common/core/editOperation.zig").ISingleEditOperation;
const auto_closing = @import("../../../common/cursor/autoClosing.zig");
const CharacterPairSupport = @import("../../../common/languages/supports/characterPair.zig");
const LanguageFeaturesService = @import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService;
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const MarkerDecorationsService = @import("../../../common/services/markerDecorationsService.zig").MarkerDecorationsService;

const MAX_STATUS: usize = 512;

const AfterEditComputer = struct {
    model: *TextModel,
    scratch: [8]Selection = undefined,

    fn compute(context: *anyopaque, inverse_edit_operations: []ValidEditOperation) ?[]Selection {
        const self: *AfterEditComputer = @ptrCast(@alignCast(context));
        if (inverse_edit_operations.len == 0) return null;
        const count = @min(inverse_edit_operations.len, self.scratch.len);
        for (inverse_edit_operations[0..count], 0..) |op, i| {
            const position = op.range.getEndPosition();
            self.scratch[i] = Selection.init(position.lineNumber, position.column, position.lineNumber, position.column);
        }
        return self.scratch[0..count];
    }

    fn state(self: *AfterEditComputer) CursorStateComputer {
        return .{ .context = self, .compute = compute };
    }
};

const ReplaceCursorTarget = struct {
    present: bool = false,
    line_offset: isize = 0,
    column_offset: isize = 0,
};

/// Computes cursor selections for `executeReplaceCommands`. Commands carry an
/// identifier, so each inverse edit operation lands on its own target even
/// when the model reverses/sorts the operations. Offsets mirror upstream
/// `ReplaceCommandWithOffsetCursorState`.
const ReplaceCursorComputer = struct {
    before: []const Selection,
    targets: []const ReplaceCursorTarget,
    scratch: []Selection,

    fn compute(context: *anyopaque, inverse_operations: []ValidEditOperation) ?[]Selection {
        const self: *ReplaceCursorComputer = @ptrCast(@alignCast(context));
        @memcpy(self.scratch, self.before);
        for (inverse_operations) |operation| {
            const identifier = operation.identifier orelse continue;
            if (identifier.major < 0) continue;
            const index: usize = @intCast(identifier.major);
            if (index >= self.targets.len or index >= self.scratch.len) continue;
            const target = self.targets[index];
            if (!target.present) continue;
            const position = operation.range.getEndPosition().delta(target.line_offset, target.column_offset);
            self.scratch[index] = Selection.init(position.lineNumber, position.column, position.lineNumber, position.column);
        }
        return self.scratch;
    }

    fn state(self: *ReplaceCursorComputer) CursorStateComputer {
        return .{ .context = self, .compute = compute };
    }
};

pub const SnippetState = @import("../../../common/snippetState.zig").SnippetState;

pub const TextEditApplyOptions = struct {
    undo_stop_before: bool = true,
    undo_group: ?*@import("../../../../platform/undoRedo/common/undoRedo.zig").UndoRedoGroup = null,
};

pub const TextEdit = editorBrowser.TextEdit;

/// The most recent model change, used by the extension-host bridge to mirror
/// the *actual* edit (including auto-indent and auto-closing text) instead of
/// only the requested character.
pub const LastContentChange = struct {
    range: Range,
    text: []u8,
};

/// The position of an applied edit after all edits in the batch were applied.
pub const AppliedTextEdit = editorBrowser.AppliedTextEdit;

const document_mod = @import("../../../common/services/editorDocument.zig");
const language_catalog = @import("../../../common/services/languageCatalog.zig");
pub const ChangeListener = document_mod.ChangeListener;
pub const SaveCompletion = document_mod.SaveCompletion;
pub const FileLifecycle = document_mod.FileLifecycle;
pub const EditorDocument = document_mod.EditorDocument;
pub const LoadedText = document_mod.LoadedText;

/// The serializable CodeEditorWidget view state, keyed by contribution id.
pub const ICodeEditorViewState = struct {
    cursorState: []editor_common.ICursorState,
    viewState: editor_common.IViewState,
    contributionsState: @import("codeEditorContributions.zig").State = .{},

    pub fn deinit(self: *ICodeEditorViewState, allocator: Allocator) void {
        allocator.free(self.cursorState);
        self.cursorState = &.{};
        self.contributionsState.deinit(allocator);
    }
};

/// Host boundary for the terminal copy/paste contribution. The workbench
/// attaches it so bracketed paste first runs through the portable
/// `CopyPasteController` (which may apply provider edits or delegate back to
/// `insertPastePayload`) and so the copy/cut commands can share the controller
/// that captured the source ranges and clipboard metadata.
pub const PasteDropBoundary = struct {
    context: *anyopaque,
    /// Returns true when the host took ownership of the paste. The host is
    /// then responsible for inserting the text, now or after asynchronous
    /// provider work, through `Editor.insertPastePayload`.
    paste: *const fn (context: *anyopaque, text: []const u8) anyerror!bool,
};

/// Port of the data `generateDataToCopy` in
/// `src/vs/editor/browser/controller/editContext/clipboardUtils.ts` captures
/// for one copy/cut. Rich text (HTML) and block selection are browser-only
/// and are not represented.
pub const DataToCopy = struct {
    allocator: Allocator,
    source_ranges: []Range,
    text: []u8,
    is_from_empty_selection: bool,
    is_block: bool = false,

    pub fn deinit(self: *DataToCopy) void {
        self.allocator.free(self.source_ranges);
        self.allocator.free(self.text);
        self.* = undefined;
    }
};

pub const Editor = struct {
    allocator: Allocator,
    io: Io,
    /// The widget survives a null-model transition. Direct model/view-model
    /// members below are valid only while hasModel() is true, corresponding
    /// to upstream's non-null _modelData/IActiveCodeEditor contract.
    model_attached: bool = false,
    /// Installed by the workbench copy/paste host while this view is mounted.
    /// The context is owned by the host and must be detached before it dies.
    paste_drop_boundary: ?PasteDropBoundary = null,
    document: *EditorDocument,
    /// Shared by the public CodeEditorWidget model/cursor emitters, matching
    /// upstream `_deliveryQueue`.
    event_delivery_queue: @import("../../../../base/common/event.zig").DeliveryQueue = .{},
    on_will_change_model: Emitter(editor_common.IModelChangedEvent),
    on_did_change_model: Emitter(editor_common.IModelChangedEvent),
    /// Path of the shared document. Borrowed from `document`; it lives as long
    /// as this view.
    path: []const u8,
    model: *TextModel,
    undo_redo: *UndoRedoService,
    codec: *LanguageIdCodec,
    language_service: *LanguageService,
    language_listener_id: usize = 0,
    view_model_registration: @import("../../../../base/common/event.zig").SignalSubscription = undefined,
    content_listener_id: Emitter(InternalModelContentChangeEvent).ListenerId = 0,
    options_listener_id: usize = 0,
    decorations_listener_id: Emitter(ModelDecorationsChangedEvent).ListenerId = 0,
    tokens_listener: @import("../../../../base/common/event.zig").SignalSubscription = undefined,
    injected_text_listener_id: usize = 0,
    /// True while this view keeps selection markers in the shared model so
    /// edits in another pane can move its cursors.
    cursor_tracking: bool = false,
    // CursorsController._isHandling: an initiating edit supplies its own
    // resulting selections; other editors still recover theirs from markers.
    cursor_is_handling: bool = false,
    view_lines: ProjectedViewModelLines,
    /// Upstream `ViewModelImpl` owns the view-event dispatcher and emits the
    /// events for line-mapping changes, content flushes and decorations. The
    /// terminal editor applies hidden areas and edits directly, so it owns the
    /// same dispatcher here and the terminal view registers its handlers with
    /// it.
    view_event_dispatcher: ViewModelEventDispatcher,
    converter: CoordinatesConverter,
    cursor_config: CursorConfiguration,
    cursor_column_select_data: ?cursorCommon.IColumnSelectData = null,
    cursor_context: ?*CursorContext,
    cursors: ?CursorCollection,
    model_adapter: TextModelCursorSimpleModel,
    word_separators: WordCharacterClassifier,
    folding_controls: ?FoldingControls = null,
    on_did_change_color_theme: Emitter(?@import("../../../../platform/theme/common/themeService.zig").IColorTheme),
    window_queue: ?*window_dispatch.Queue = null,
    range_flash: @import("ui").SelectionFlash = .{},
    flash_ranges: std.ArrayList(Range) = .empty,
    on_did_change_window: Emitter(*window_dispatch.Queue),
    pending_format: ?*FormatRequest = null,
    contribution_options: @import("../../config/editorConfiguration.zig").ComputedEditorOptions = .{},
    language_config_service: *LanguageConfigurationService,
    character_pair: ?CharacterPairSupport,
    after_edit: AfterEditComputer,
    /// Last observed dirty state. Content changes and saves fire
    /// `on_did_change_dirty` only when this flips, so tab labels can follow
    /// the editor without polling.
    dirty_state: bool,
    working_copy_dirty_listeners: std.ArrayList(ChangeListener),
    working_copy_content_listeners: std.ArrayList(ChangeListener),
    scroll_listeners: std.ArrayList(ChangeListener),
    working_copy_save_listeners: std.ArrayList(ChangeListener),
    on_did_change_dirty: Emitter(void),
    on_will_dispose: Emitter(void),
    on_did_layout_change: Emitter(void),
    on_did_change_code_lens_provider: Emitter(bool),
    on_did_change_code_action_provider: Emitter(void),
    on_did_change_word_highlights: Emitter(bool),
    on_did_change_hover_state: Emitter(void),
    on_did_change_text_focus: Emitter(bool),
    on_did_change_inline_message: Emitter(bool),
    on_did_change_parameter_hints: Emitter(void),
    on_did_change_rename: Emitter(void),
    on_did_change_markers_navigation: Emitter(bool),
    on_did_change_find_widget_visible: Emitter(bool),
    on_did_change_suggest_widget_visible: Emitter(bool),
    on_did_change_reference_search_visible: Emitter(bool),
    on_did_change_snippet_state: Emitter(SnippetState),
    on_mouse_leave: Emitter(view_input.IEditorMouseEvent),
    on_did_mouse_event: Emitter(editorBrowser.EditorMouseEvent),
    on_did_key_down: Emitter(*input.KeyEvent),
    on_did_change_quick_diff_context: Emitter(void),
    quick_diff_decoration_count: usize = 0,
    dirty_diff_visible: bool = false,
    /// An embedded editor owns the text focus inside this editor's surface.
    /// Its containing contribution clears this borrowed handle on disposal.
    has_code_lens_provider: bool = false,
    has_code_action_provider: bool = false,
    supported_code_actions: []const u8 = "",
    has_word_highlights: bool = false,
    hover_visible: bool = false,
    hover_focused: bool = false,
    /// Upstream `ViewModel.focus` projection. The terminal view forwards
    /// focus through `IViewModel.setFocus`; embedded editors keep their own.
    view_focus: bool = false,
    /// Pane visibility forwarded by `EditorPane.setEditorVisible`. Upstream's
    /// DOM-derived focus state becomes false while the editor is hidden; the
    /// terminal mirrors that in `refreshFocusState`.
    visible: bool = true,
    /// Installed by `ViewBinding.setView` while a view is attached. Keeping
    /// this as a type-erased hook avoids an editor-widget <-> view import
    /// cycle; clearing the view clears the hook.
    view_focus_refresh_context: ?*anyopaque = null,
    view_focus_refresh: ?*const fn (*anyopaque) void = null,
    /// Installed by the standalone view while attached; rebinds the terminal
    /// view host when `setModel` replaces the document.
    view_model_change_context: ?*anyopaque = null,
    view_model_change: ?*const fn (*anyopaque) void = null,
    inline_message_visible: bool = false,
    rename_available: bool = false,
    rename_input_visible: bool = false,
    rename_preview: bool = false,
    parameter_hints_available: bool = false,
    parameter_hints_visible: bool = false,
    parameter_hints_multiple: bool = false,
    markers_navigation_visible: bool = false,
    find_widget_visible: bool = false,
    suggest_widget_visible: bool = false,
    reference_search_visible: bool = false,
    linked_editing_visible: bool = false,
    standalone_color_picker_visible: bool = false,
    standalone_color_picker_focused: bool = false,
    selection_has_diagnostics: bool = false,
    in_reference_search_editor: bool = false,
    snippet_state: SnippetState = .{},
    screen_width: usize,
    screen_height: usize,
    /// Terminal default is soft wrap on; a configured `editor.wordWrap`
    /// overrides it. Zero wrapping column means no soft wrap.
    wrap_mode: WordWrap = .on,
    configured_wrap_mode: WordWrap = .on,
    word_wrap_override1: WordWrapOverride = .inherit,
    word_wrap_override2: WordWrapOverride = .inherit,
    wrap_column: i32 = 80,
    wrapping_indent: WrappingIndent = .Same,
    word_wrap_indicator: bool = false,
    is_simple_widget: bool = false,
    unicode_options: @import("../../../common/services/unicodeTextModelHighlighter.zig").UnicodeHighlighterOptions = terminal_editor_config.default_unicode_options,
    unicode_storage: ?std.heap.ArenaAllocator = null,
    mark_header_regex: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    read_only_message: ?[]const u8 = null,
    in_diff_editor: bool = false,
    embedded_parent: ?*Editor = null,
    is_word_wrap_minified: bool = false,
    is_dominated_by_long_lines: bool = false,
    on_did_change_configuration: Emitter(ConfigurationChangedEvent),
    on_did_change_view_zones: Emitter(void),
    on_did_content_size_change: Emitter(ContentSizeChangedEvent),
    on_did_scroll_change: Emitter(editor_common.IScrollEvent),
    // The extension host owns the override; the editor owns its local options.
    cursor_style_override: ?struct { owner: *const anyopaque, cursor: editorBrowser.CursorOverride } = null,
    cursor_colors_override: ?struct { owner: *const anyopaque, colors: @import("../../../common/config/editorOptions.zig").TextEditorCursorColors } = null,
    cursor_style_options: ?struct {
        context: *anyopaque,
        update: *const fn (*anyopaque, bool) void,
    } = null,
    cursor_colors_options: ?struct {
        context: *anyopaque,
        update: *const fn (*anyopaque) void,
    } = null,
    top_inset_rows: usize = 0,
    /// The screen height includes a one-row status line when true. The
    /// multi-group workbench uses a workbench-level status bar and disables
    /// this fallback row for its editor panes.
    status_row: bool,
    gutter_width: usize,
    /// Cell widths of the three gutter columns. The number width follows
    /// `editor.lineNumbers`, `editor.lineNumbersMinChars` and the digit count;
    /// the fold width follows `editor.folding`/`showFoldingControls`.
    gutter_number_width: usize,
    gutter_fold_width: usize,
    /// Glyph-margin cells before the line numbers. The terminal reserves this
    /// only while a glyph decoration exists, so an unused gutter stays compact.
    gutter_glyph_width: usize = 0,
    gutter_line_numbers: bool = true,
    gutter_line_numbers_min_chars: usize = 5,
    gutter_folding: bool = true,
    folding_override: ?bool = null,
    sticky_scroll_override: ?bool = null,
    /// Extra gutter cells after the fold cell used by quick-diff markers.
    /// `0` hides the marker column; `1` is the terminal representation of the
    /// upstream `scm.diffDecorationsGutterWidth` gutter.
    line_decorations_width: usize,
    /// Optional display line numbers for a read-only snapshot editor. Indexed by
    /// 1-based view line; `null` entries render a blank (filler) number. The
    /// slice is borrowed and owned by the caller (the diff widget).
    line_number_map: ?[]const ?usize,
    /// Read-only snapshot editors still support navigation, selection and find,
    /// but every text mutation and save is rejected with `error.ReadOnly`.
    read_only: bool,
    on_did_attempt_read_only_edit: Emitter(void),
    on_did_change_read_only: Emitter(bool),
    tab_focus_mode_configured: bool = false,
    tab_focus: ?*@import("../../config/tabFocus.zig").TabFocus = null,
    contributions: @import("codeEditorContributions.zig").CodeEditorContributions = .{},
    /// Rightmost columns reserved by the view for the overview ruler and
    /// scrollbar. Zero for editors used without the TUI view.
    scrollbar_width: usize,
    /// Vertical scroll state of this editor. Upstream keeps it on the view
    /// model's `ViewLayout`; the terminal editor is the view model, so it owns
    /// the layout directly. `top_view_line` is derived from it.
    view_layout: ViewLayout,
    /// Upstream `ViewModelImpl._viewportStart`.
    viewport_start: ?view_model_impl.ViewportStart = null,
    /// Selection slices owned by the last `ViewCursorStateChanged` event.
    /// Upstream's arrays stay alive until the next event; view parts retain
    /// these slices for their next render pass.
    cursor_event_view_selections: []Selection = &.{},
    cursor_event_model_selections: []Selection = &.{},
    on_did_change_cursor_position: Emitter(ICursorPositionChangedEvent),
    on_did_change_cursor_selection: Emitter(ICursorSelectionChangedEvent),
    on_will_type: Emitter([]const u8),
    on_will_copy: Emitter(@import("../../editorBrowser.zig").ClipboardCopyEvent),
    on_will_cut: Emitter(@import("../../editorBrowser.zig").ClipboardCopyEvent),
    on_will_paste: Emitter(*@import("../../editorBrowser.zig").ClipboardPasteEvent),
    on_drop_into_editor: Emitter(@import("../../editorBrowser.zig").IEditorDropEvent),
    on_did_paste: Emitter(@import("../../editorBrowser.zig").IPasteEvent),
    on_did_change_paste_drop_boundary: Emitter(void),
    on_did_change_marker_service: Emitter(void),
    on_did_change_linked_editing: Emitter(bool),
    on_did_change_standalone_color_picker_visible: Emitter(bool),
    on_did_change_standalone_color_picker_focused: Emitter(bool),
    on_did_change_selection_diagnostics: Emitter(bool),
    on_did_change_model_language: Emitter(ModelLanguageChangedEvent),
    on_did_change_model_content: Emitter(ModelContentChangedEvent),
    on_did_change_model_options: Emitter(ModelOptionsChangedEvent),
    on_did_change_model_tokens: Emitter(ModelTokensChangedEvent),
    on_did_change_model_decorations: Emitter(ModelDecorationsChangedEvent),
    on_did_change_view_focus: Emitter(bool),
    on_did_type: Emitter([]const u8),
    cursor_event_model_version: u32 = 0,
    cursor_event_source: ?[]const u8 = null,
    cursor_event_reason: ?CursorChangeReason = null,
    /// Source attached to the next cursor/selection event. Callers that are
    /// restoring history or performing a navigation set this first; it resets
    /// to USER after the event is emitted.
    cursor_selection_source: TextEditorSelectionSource = .USER,
    status: [MAX_STATUS]u8,
    status_len: usize,
    prev_edit_operation_type: EditOperationType,
    pending_selection: [8]Selection,
    pending_selection_count: usize,
    /// Nesting depth of an explicit undo group. While non-zero, the editor's
    /// internal stack pushes are suppressed so one user action becomes one
    /// undo element; `beginUndoGroup`/`endUndoGroup` own the boundary.
    undo_group_depth: usize,
    /// Every content change from the latest model event. The extension-host
    /// bridge mirrors the whole batch so multi-range commands (indent, comment,
    /// format) cannot leave the host document stale.
    last_content_changes: std.ArrayList(LastContentChange),
    tokens_need_refresh: bool,
    /// Model-line interval whose tokens were forced for the current content
    /// version (0 = none). Scrolling forward tokenizes only the new lines; a
    /// jump tokenizes the visible range from a guessed start state.
    tokenized_viewport_start: usize,
    tokenized_viewport_end: usize,
    tokenized_viewport_version: u32,
    decoration_generation: usize,
    /// The model stays attached for the lifetime of the terminal editor, so
    /// the ported default background tokenizer can run from the main loop.
    attached_view: ?*AttachedView = null,
    /// Whether multi-cursor paste spreads clipboard lines over cursors. The
    /// terminal has no settings service yet; upstream's default is `spread`.
    multi_cursor_paste_spread: bool = true,
    /// Host-owned keybinding dispatch for the editor action table. The
    /// workbench resolves the rules (including user overrides) and routes the
    /// resolved command back to this editor.
    keybinding_dispatch: ?keybinding_dispatch.KeybindingDispatch = null,
    /// Depth of synthetic modal editor-key dispatch, which suppresses nested
    /// wildcard resolution while the editor default action runs.
    modal_key_dispatch_depth: u32 = 0,
    composition_in_progress: bool = false,
    composition_utf16_len: usize = 0,

    shortcut_commands: CommandRegistry,
    shortcut_commands_ready: bool = false,
    contribution_shortcuts: []const ShortcutAction = &.{},
    /// Find controller hooks, installed by the per-tab controllers.
    find_context: ?*anyopaque = null,
    find_start_fn: ?*const fn (context: *anyopaque, replace: bool) anyerror!void = null,
    /// Sink for the Vim incremental-search highlights, installed by the view
    /// owner. The editor forwards portable ranges; only the sink knows class
    /// names and colors.
    search_highlight_sink: ?editorBrowser.DecorationSink = null,
    language_features: ?*LanguageFeaturesService = null,
    code_action_registry_listener: ?usize = null,
    rename_registry_listener: ?usize = null,
    signature_help_registry_listener: ?usize = null,
    code_editor_service: ?@import("../../services/codeEditorService.zig").ICodeEditorService = null,
    contribution_services: ?*@import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService = null,
    on_did_change_contribution_services: Emitter(void),
    on_did_change_language_features: Emitter(?*LanguageFeaturesService),
    marker_service: ?*MarkerService = null,
    marker_decorations: ?*MarkerDecorationsService = null,
    /// One marker-decoration registration per editor view; repeated language
    /// feature attachment must not inflate the shared-model refcount.
    marker_model_registered: bool = false,
    will_dispose_listener: ?usize = null,

    install_contributions: ?InstallContributions,

    pub const InstallContributions = *const fn (*Editor) anyerror!void;

    /// The optional folding contribution supplies the margin projection.
    pub const FoldingControls = struct {
        context: *anyopaque,
        state: *const fn (*anyopaque, usize) FoldIcon,
        toggle: *const fn (*anyopaque, usize) anyerror!bool,
        refresh: *const fn (*anyopaque) void,
        configure: *const fn (*anyopaque, bool, usize, bool) void,
        disable: *const fn (*anyopaque) void,
    };

    /// Terminal host options. `reserve_scrollbar` makes the first wrapping
    /// pass use the final text width, avoiding a second full-file wrap when
    /// the View attaches.
    pub const ContributionsMode = union(enum) {
        registered,
        none,
        custom: InstallContributions,
    };

    pub const CreateOptions = struct {
        in_diff_editor: bool = false,
        embedded_parent: ?*Editor = null,
        window: ?*window_dispatch.Queue = null,
        contributions: ContributionsMode = .registered,
        reserve_scrollbar: bool = false,
        resource: ?std.Uri = null,
        undo_store: ?*ModelUndoRedoStore = null,
    };

    pub fn overviewRulerWidthFor(screen_width: usize, gutter: usize) usize {
        const available = screen_width -| gutter;
        return if (available >= 3) 2 else 0;
    }

    /// Creates an empty document at `path`. The editor package performs no
    /// file I/O: file-backed callers resolve and decode the file in the
    /// workbench first and use a `*FromLoadedText` or `createFromText`
    /// constructor. This overload remains for generated and in-memory
    /// documents whose initial contents are populated by their producer.
    pub fn create(allocator: Allocator, io: Io, path: []const u8, width: usize, height: usize) !*Editor {
        return createInternal(allocator, io, path, width, height, null, null, .{}, null);
    }

    pub fn createWithOptions(
        allocator: Allocator,
        io: Io,
        path: []const u8,
        width: usize,
        height: usize,
        options: CreateOptions,
    ) !*Editor {
        return createInternal(allocator, io, path, width, height, null, null, options, null);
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
        return createInternal(allocator, io, path, width, height, null, catalog, .{}, null);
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
        return createInternal(allocator, io, path, width, height, null, catalog, options, null);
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
        return createInternal(allocator, io, path, width, height, text, catalog, .{}, null);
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
        return createInternal(allocator, io, path, width, height, null, catalog, options, loaded);
    }

    pub fn createFromText(allocator: Allocator, io: Io, text: []const u8, path: []const u8, width: usize, height: usize) !*Editor {
        return createInternal(allocator, io, path, width, height, text, null, .{}, null);
    }

    pub fn createFromTextWithOptions(allocator: Allocator, io: Io, text: []const u8, path: []const u8, width: usize, height: usize, options: CreateOptions) !*Editor {
        return createInternal(allocator, io, path, width, height, text, null, options, null);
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
        return createInternal(allocator, io, path, width, height, null, null, options, loaded);
    }

    fn createInternal(allocator: Allocator, io: Io, path: []const u8, width: usize, height: usize, text: ?[]const u8, catalog: ?*const language_catalog.LanguageCatalog, options: CreateOptions, loaded: ?*const LoadedText) !*Editor {
        const document = try EditorDocument.init(allocator, io, path, text, catalog, loaded, options.resource, options.undo_store);
        errdefer document.release();
        return createView(allocator, document, width, height, options);
    }

    /// Widget lifetime is independent of the attached model, as in
    /// CodeEditorWidget. Terminal View instances are model-bound and must
    /// detach on onWillChangeModel before a new View is created.
    pub fn createDetached(allocator: Allocator, io: Io, width: usize, height: usize, options: CreateOptions) !*Editor {
        const install = switch (options.contributions) {
            .registered => @import("../../editorExtensions.zig").EditorExtensionsRegistry(Editor).getDefaultInstaller(),
            .none => null,
            .custom => |callback| callback,
        };
        const editor = try allocator.create(Editor);
        errdefer allocator.destroy(editor);
        const word_separators = try WordCharacterClassifier.init(allocator, DefaultWordSeparators);
        editor.* = .{
            .allocator = allocator,
            .io = io,
            .document = undefined,
            .path = undefined,
            .model = undefined,
            .undo_redo = undefined,
            .codec = undefined,
            .language_service = undefined,
            .language_config_service = undefined,
            .view_lines = undefined,
            .view_event_dispatcher = undefined,
            .converter = undefined,
            .cursor_config = .{ .tabSize = 4, .indentSize = 4, .insertSpaces = true, .pageSize = @max(height -| 1, 1) },
            .cursor_context = null,
            .cursors = null,
            .model_adapter = undefined,
            .install_contributions = install,
            .word_separators = word_separators,
            .character_pair = null,
            .after_edit = undefined,
            .dirty_state = false,
            .working_copy_dirty_listeners = .empty,
            .working_copy_content_listeners = .empty,
            .scroll_listeners = .empty,
            .working_copy_save_listeners = .empty,
            .on_did_change_color_theme = .init(allocator),
            .in_diff_editor = options.in_diff_editor,
            .embedded_parent = options.embedded_parent,
            .window_queue = options.window,
            .on_did_change_window = .init(allocator),
            .on_will_change_model = .init(allocator),
            .on_did_change_contribution_services = .init(allocator),
            .on_did_change_language_features = .init(allocator),
            .on_did_change_model = .init(allocator),
            .on_did_change_dirty = .init(allocator),
            .on_will_dispose = .init(allocator),
            .on_did_layout_change = .init(allocator),
            .on_did_change_code_lens_provider = .init(allocator),
            .on_did_change_code_action_provider = .init(allocator),
            .on_did_change_word_highlights = .init(allocator),
            .on_did_change_hover_state = .init(allocator),
            .on_did_change_text_focus = .init(allocator),
            .on_did_change_inline_message = .init(allocator),
            .on_did_change_parameter_hints = .init(allocator),
            .on_did_change_rename = .init(allocator),
            .on_did_change_markers_navigation = .init(allocator),
            .on_did_change_find_widget_visible = .init(allocator),
            .on_did_change_suggest_widget_visible = .init(allocator),
            .on_did_change_reference_search_visible = .init(allocator),
            .on_did_change_snippet_state = .init(allocator),
            .on_mouse_leave = .init(allocator),
            .on_did_mouse_event = .init(allocator),
            .on_did_key_down = .init(allocator),
            .on_did_change_quick_diff_context = .init(allocator),
            .on_did_change_configuration = .init(allocator),
            .on_did_change_view_zones = .init(allocator),
            .on_did_content_size_change = .init(allocator),
            .on_did_scroll_change = .init(allocator),
            .screen_width = @max(width, 1),
            .screen_height = @max(height, 1),
            .status_row = true,
            .gutter_width = 6,
            .gutter_number_width = 5,
            .gutter_fold_width = 1,
            .line_decorations_width = 0,
            .line_number_map = null,
            .read_only = false,
            .on_did_attempt_read_only_edit = .init(allocator),
            .on_did_change_read_only = .init(allocator),
            .scrollbar_width = if (options.reserve_scrollbar) overviewRulerWidthFor(width, 6) else 0,
            .view_layout = undefined,
            .on_did_change_cursor_position = .init(allocator),
            .on_did_change_cursor_selection = .init(allocator),
            .on_will_type = .init(allocator),
            .on_will_copy = .init(allocator),
            .on_will_cut = .init(allocator),
            .on_will_paste = .init(allocator),
            .on_drop_into_editor = .init(allocator),
            .on_did_paste = .init(allocator),
            .on_did_change_paste_drop_boundary = .init(allocator),
            .on_did_change_marker_service = .init(allocator),
            .on_did_change_linked_editing = .init(allocator),
            .on_did_change_standalone_color_picker_visible = .init(allocator),
            .on_did_change_standalone_color_picker_focused = .init(allocator),
            .on_did_change_selection_diagnostics = .init(allocator),
            .on_did_change_model_language = .init(allocator),
            .on_did_change_model_content = .init(allocator),
            .on_did_change_model_options = .init(allocator),
            .on_did_change_model_tokens = .init(allocator),
            .on_did_change_model_decorations = .init(allocator),
            .on_did_change_view_focus = .init(allocator),
            .on_did_type = .init(allocator),
            .status = undefined,
            .status_len = 0,
            .prev_edit_operation_type = .Other,
            .pending_selection = undefined,
            .pending_selection_count = 0,
            .undo_group_depth = 0,
            .last_content_changes = .empty,
            .tokens_need_refresh = false,
            .tokenized_viewport_start = 0,
            .tokenized_viewport_end = 0,
            .tokenized_viewport_version = 0,
            .decoration_generation = 0,
            .shortcut_commands = CommandRegistry.init(allocator),
        };
        errdefer editor.deinit();
        editor.on_will_change_model.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_model.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_cursor_position.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_cursor_selection.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_model_language.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_model_content.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_model_options.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_model_tokens.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_change_model_decorations.setDeliveryQueue(&editor.event_delivery_queue);
        editor.on_did_scroll_change.setDeliveryQueue(&editor.event_delivery_queue);
        if (install) |callback| try callback(editor);
        editor.contributions.initialize();
        return editor;
    }

    /// Creates one editor view over an existing, owned document. All editor
    /// construction paths use the same model attach procedure.
    fn createView(allocator: Allocator, document: *EditorDocument, width: usize, height: usize, options: CreateOptions) !*Editor {
        const editor = try createDetached(allocator, document.io, width, height, options);
        errdefer {
            editor.deinit();
            allocator.destroy(editor);
        }
        try editor.setModel(document);
        document.release();
        return editor;
    }

    pub fn hasModel(self: *const Editor) bool {
        return self.model_attached;
    }

    pub fn interface(self: *Editor) editorBrowser.ICodeEditor {
        return .{ .context = self, .allocator = self.allocator, .vtable = &code_editor_vtable };
    }

    /// Terminal host operations require this concrete widget's native bindings.
    pub fn fromInterface(control: ?editorBrowser.ICodeEditor) ?*Editor {
        const value = control orelse return null;
        if (value.vtable != &code_editor_vtable) return null;
        return CodeEditorAdapter.editor(value.context);
    }

    const CodeEditorAdapter = struct {
        fn editor(ctx: *anyopaque) *Editor {
            return @ptrCast(@alignCast(ctx));
        }
        fn getContext(ctx: *anyopaque, key: []const u8) ?@import("../../../../platform/contextkey/common/contextkey.zig").ContextKeyValue {
            const target = editor(ctx);
            if (std.mem.eql(u8, key, "editorReadonly")) return .{ .boolean = target.isReadOnly() };
            if (std.mem.eql(u8, key, "editorHasDefinitionProvider")) return .{ .boolean = target.hasModel() and target.language_features != null and target.language_features.?.definition_provider.has(target.model) };
            if (std.mem.eql(u8, key, "editorHasDeclarationProvider")) return .{ .boolean = target.hasModel() and target.language_features != null and target.language_features.?.declaration_provider.has(target.model) };
            if (std.mem.eql(u8, key, "editorHasImplementationProvider")) return .{ .boolean = target.hasModel() and target.language_features != null and target.language_features.?.implementation_provider.has(target.model) };
            if (std.mem.eql(u8, key, "editorHasTypeDefinitionProvider")) return .{ .boolean = target.hasModel() and target.language_features != null and target.language_features.?.type_definition_provider.has(target.model) };
            if (std.mem.eql(u8, key, "editorHasReferenceProvider")) return .{ .boolean = target.hasModel() and target.language_features != null and target.language_features.?.reference_provider.has(target.model) };
            if (std.mem.eql(u8, key, "isInEmbeddedEditor")) return .{ .boolean = target.embedded_parent != null };
            if (std.mem.eql(u8, key, "editorHasRenameProvider")) return .{ .boolean = target.rename_available };
            if (std.mem.eql(u8, key, "renameInputVisible")) return .{ .boolean = target.rename_input_visible };
            if (std.mem.eql(u8, key, "config.editor.rename.enablePreview")) return .{ .boolean = target.rename_preview };
            if (std.mem.eql(u8, key, "editorHasSignatureHelpProvider")) return .{ .boolean = target.parameter_hints_available };
            if (std.mem.eql(u8, key, "parameterHintsVisible")) return .{ .boolean = target.parameter_hints_visible };
            if (std.mem.eql(u8, key, "parameterHintsMultipleSignatures")) return .{ .boolean = target.parameter_hints_multiple };
            if (std.mem.eql(u8, key, "editorHasCodeActionsProvider")) return .{ .boolean = target.has_code_action_provider };
            if (std.mem.eql(u8, key, "editorLangId")) return .{ .string = if (target.getModel()) |model| model.getLanguageId() else "" };
            if (std.mem.eql(u8, key, "resourceScheme")) return .{ .string = if (target.getModel()) |model| model.uri().scheme else "" };
            if (std.mem.eql(u8, key, "inSnippetMode")) return .{ .boolean = target.snippet_state.in_snippet_mode };
            if (std.mem.eql(u8, key, "suggestWidgetVisible")) return .{ .boolean = target.suggest_widget_visible };
            if (std.mem.eql(u8, key, "hasNextTabstop")) return .{ .boolean = target.snippet_state.has_next_tabstop };
            if (std.mem.eql(u8, key, "hasPrevTabstop")) return .{ .boolean = target.snippet_state.has_prev_tabstop };
            if (std.mem.eql(u8, key, "inSnippetChoice")) return .{ .boolean = target.snippet_state.in_snippet_choice };
            if (std.mem.eql(u8, key, "LinkedEditingInputVisible")) return .{ .boolean = target.linked_editing_visible };
            if (std.mem.eql(u8, key, "standaloneColorPickerVisible")) return .{ .boolean = target.standalone_color_picker_visible };
            if (std.mem.eql(u8, key, "standaloneColorPickerFocused")) return .{ .boolean = target.standalone_color_picker_focused };
            if (std.mem.eql(u8, key, "editorSelectionHasDiagnostics")) return .{ .boolean = target.selection_has_diagnostics };
            if (std.mem.eql(u8, key, "inReferenceSearchEditor") and target.in_reference_search_editor) return .{ .boolean = true };
            if (std.mem.eql(u8, key, "inDiffEditor")) return .{ .boolean = target.in_diff_editor };
            if (std.mem.eql(u8, key, "isWordWrapMinified")) return .{ .boolean = target.is_word_wrap_minified };
            if (std.mem.eql(u8, key, "isDominatedByLongLines")) return .{ .boolean = target.is_dominated_by_long_lines };
            return null;
        }
        fn getContribution(ctx: *anyopaque, id: []const u8, instantiate: bool) ?*anyopaque {
            return editor(ctx).contributions.getById(id, instantiate);
        }
        fn isReadOnly(ctx: *anyopaque) bool {
            return editor(ctx).isReadOnly();
        }
        fn modelCursorPosition(ctx: *anyopaque) Position {
            return editor(ctx).modelCursorPosition();
        }
        fn windowQueue(ctx: *anyopaque) ?*@import("../../../../base/common/windowDispatch.zig").Queue {
            return editor(ctx).window_queue;
        }
        fn getDocument(ctx: *anyopaque) ?*@import("../../../common/services/editorDocument.zig").EditorDocument {
            return if (editor(ctx).hasModel()) editor(ctx).document else null;
        }
        fn getWrappingInfo(ctx: *anyopaque) @import("../../../common/config/editorOptions.zig").EditorWrappingInfo {
            return editor(ctx).getWrappingInfo();
        }
        fn getTabFocusMode(ctx: *anyopaque) bool {
            return editor(ctx).getTabFocusMode();
        }
        fn reloadLanguageCatalog(ctx: *anyopaque) !void {
            return editor(ctx).reloadLanguageCatalog();
        }
        fn onVisible(ctx: *anyopaque) void {
            return editor(ctx).onVisible();
        }
        fn onHide(ctx: *anyopaque) void {
            return editor(ctx).onHide();
        }
        fn onDidChangeModel(ctx: *anyopaque) *@import("../../../../base/common/event.zig").Emitter(@import("../../../common/editorCommon.zig").IModelChangedEvent) {
            return &editor(ctx).on_did_change_model;
        }
        fn onDidChangeConfiguration(ctx: *anyopaque) *@import("../../../../base/common/event.zig").Emitter(@import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent) {
            return &editor(ctx).on_did_change_configuration;
        }
        fn onWillDispose(ctx: *anyopaque) *@import("../../../../base/common/event.zig").Emitter(void) {
            return &editor(ctx).on_will_dispose;
        }
        fn undo(ctx: *anyopaque) !void {
            return editor(ctx).undo();
        }
        fn redo(ctx: *anyopaque) !void {
            return editor(ctx).redo();
        }
        fn selectAll(ctx: *anyopaque) !void {
            return editor(ctx).selectAll();
        }
        fn cancelSelection(ctx: *anyopaque) !void {
            return editor(ctx).cancelSelection();
        }
        fn removeSecondaryCursors(ctx: *anyopaque) !void {
            return editor(ctx).removeSecondaryCursors();
        }
        fn insertLineBefore(ctx: *anyopaque) !void {
            return editor(ctx).insertLineBefore();
        }
        fn insertLineAfter(ctx: *anyopaque) !void {
            return editor(ctx).insertLineAfter();
        }
        fn indentLines(ctx: *anyopaque) !void {
            return editor(ctx).indentLines();
        }
        fn outdentLines(ctx: *anyopaque) !void {
            return editor(ctx).outdentLines();
        }
        fn moveLineStart(ctx: *anyopaque, select: bool) !void {
            return editor(ctx).moveLineStart(select);
        }
        fn moveLineEnd(ctx: *anyopaque, select: bool) !void {
            return editor(ctx).moveLineEnd(select);
        }
        fn flashRanges(ctx: *anyopaque, ranges: []const Range) void {
            editor(ctx).flashRanges(ranges);
        }
        fn getSelections(ctx: *anyopaque) ![]Selection {
            return editor(ctx).getSelections();
        }
        fn executeEditorCommands(ctx: *anyopaque, commands: []const ?@import("../../../common/editorCommon.zig").ICommand) !void {
            return editor(ctx).executeEditorCommands(commands);
        }
        fn executeCommand(ctx: *anyopaque, command: @import("../../../common/editorCommon.zig").ICommand) !void {
            return editor(ctx).executeCommand(command);
        }
        fn setSelections(ctx: *anyopaque, selections: []const Selection) !void {
            return editor(ctx).setSelections(selections);
        }
        fn applyTextEdits(ctx: *anyopaque, edits: []const TextEdit, cursors: []const Position) !void {
            return editor(ctx).applyTextEdits(edits, cursors);
        }
        fn applyTextEditsWithPositions(ctx: *anyopaque, edits: []const TextEdit) ![]AppliedTextEdit {
            return editor(ctx).applyTextEditsWithPositions(edits);
        }
        fn pushUndoStop(ctx: *anyopaque) void {
            return editor(ctx).pushUndoStop();
        }
        fn closeTypingGroup(ctx: *anyopaque) void {
            return editor(ctx).closeTypingGroup();
        }
        fn applyCommandResult(ctx: *anyopaque, after: ?[]Selection) !void {
            return editor(ctx).applyCommandResult(after);
        }
        fn cursorModel(ctx: *anyopaque) @import("../../../common/cursorCommon.zig").ICursorSimpleModel {
            return editor(ctx).model_adapter.interface();
        }
        fn cursorViewModel(ctx: *anyopaque) @import("../../../common/cursorCommon.zig").ICursorSimpleModel {
            return editor(ctx).view_lines.interface();
        }
        fn cursorConfiguration(ctx: *anyopaque) *const @import("../../../common/cursorCommon.zig").CursorConfiguration {
            return &editor(ctx).cursor_config;
        }
        fn wordSeparators(ctx: *anyopaque) *@import("../../../common/core/wordCharacterClassifier.zig").WordCharacterClassifier {
            return &editor(ctx).word_separators;
        }
        fn spreadMulticursorPaste(ctx: *anyopaque) bool {
            return editor(ctx).multi_cursor_paste_spread;
        }
        fn getCursorColumnSelectData(ctx: *anyopaque) @import("../../../common/cursorCommon.zig").IColumnSelectData {
            return editor(ctx).getCursorColumnSelectData();
        }
        fn applyColumnSelection(ctx: *anyopaque, result: @import("../../../common/cursor/cursorColumnSelection.zig").IColumnSelectResult) !void {
            return editor(ctx).applyColumnSelection(result);
        }
        fn scrollEditor(ctx: *anyopaque, direction: ScrollDirection, unit: ScrollUnit, value: usize, reveal_cursor: bool, select: bool) bool {
            return editor(ctx).scrollEditor(direction, unit, value, reveal_cursor, select);
        }
        fn revealLine(ctx: *anyopaque, line: usize, vertical_type: @import("../../../common/viewEvents.zig").VerticalRevealType) bool {
            return editor(ctx).revealLine(line, vertical_type);
        }
        fn cursorMove(ctx: *anyopaque, parsed: @import("../../../common/cursor/cursorMoveCommands.zig").CursorMoveCommands.ParsedArguments) !bool {
            return editor(ctx).cursorMove(parsed);
        }
        fn formatDocument(ctx: *anyopaque) !void {
            return editor(ctx).formatDocument();
        }
        fn formatSelection(ctx: *anyopaque) !void {
            return editor(ctx).formatSelection();
        }
        fn killSecondaryCursors(ctx: *anyopaque) !void {
            return editor(ctx).killSecondaryCursors();
        }
        fn ensureCursorVisible(ctx: *anyopaque) void {
            return editor(ctx).ensureCursorVisible();
        }
        fn refreshCursorOptions(ctx: *anyopaque) void {
            return editor(ctx).refreshCursorOptions();
        }
        fn commentRule(ctx: *anyopaque) ?@import("../../../common/languages/languageConfiguration.zig").CommentRule {
            return editor(ctx).commentRule();
        }
        fn getCursorStates(ctx: *anyopaque, a: std.mem.Allocator) ![]@import("../../../common/cursorCommon.zig").CursorState {
            return editor(ctx).getCursorStates(a);
        }
        fn applyCursorStates(ctx: *anyopaque, states: []@import("../../../common/cursorCommon.zig").PartialCursorState) !void {
            return editor(ctx).applyCursorStates(states);
        }
        fn setMouseCursorStates(ctx: *anyopaque, states: []const @import("../../../common/cursorCommon.zig").PartialCursorState, reveal: bool, horizontal: bool) !void {
            return editor(ctx).setMouseCursorStates(states, reveal, horizontal);
        }
        fn updateSelectionsWithReason(ctx: *anyopaque, selections: []const Selection, reason: @import("../../../common/cursorEvents.zig").CursorChangeReason) !void {
            return editor(ctx).updateSelectionsWithReason(selections, reason);
        }
        fn emitCursorStateChanged(ctx: *anyopaque, reason: @import("../../../common/cursorEvents.zig").CursorChangeReason) void {
            return editor(ctx).emitCursorStateChanged(reason);
        }
        fn applyEditOperations(ctx: *anyopaque, operations: []const @import("../../../common/core/editOperation.zig").ISingleEditOperation) !void {
            return editor(ctx).applyEditOperations(operations);
        }
        fn executeReplaceCommands(ctx: *anyopaque, commands: []const ?@import("../../../common/cursorCommon.zig").ReplaceCommand) !void {
            return editor(ctx).executeReplaceCommands(commands);
        }
        fn expandLineSelection(ctx: *anyopaque) !void {
            return editor(ctx).expandLineSelection();
        }
        fn clockIo(ctx: *anyopaque) std.Io {
            return editor(ctx).clockIo();
        }
        fn getModel(ctx: *anyopaque) ?*TextModel {
            return editor(ctx).getModel();
        }
        fn setPosition(ctx: *anyopaque, position: Position) !void {
            try editor(ctx).setPosition(position);
        }
        fn getSelection(ctx: *anyopaque) Selection {
            return editor(ctx).modelSelection();
        }
        fn setMessage(ctx: *anyopaque, text: []const u8) void {
            editor(ctx).setMessage("{s}", .{text});
        }
        fn isSimpleWidget(ctx: *anyopaque) bool {
            return editor(ctx).is_simple_widget;
        }
        fn inDiffEditor(ctx: *anyopaque) bool {
            return editor(ctx).in_diff_editor;
        }
    };
    const code_editor_vtable = editorBrowser.ICodeEditor.VTable{
        .get_contribution = CodeEditorAdapter.getContribution,
        .get_context_key = CodeEditorAdapter.getContext,
        .is_read_only = CodeEditorAdapter.isReadOnly,
        .model_cursor_position = CodeEditorAdapter.modelCursorPosition,
        .get_document = CodeEditorAdapter.getDocument,
        .window_queue = CodeEditorAdapter.windowQueue,
        .get_wrapping_info = CodeEditorAdapter.getWrappingInfo,
        .get_tab_focus_mode = CodeEditorAdapter.getTabFocusMode,
        .reload_language_catalog = CodeEditorAdapter.reloadLanguageCatalog,
        .on_visible = CodeEditorAdapter.onVisible,
        .on_hide = CodeEditorAdapter.onHide,
        .on_did_change_model = CodeEditorAdapter.onDidChangeModel,
        .on_did_change_configuration = CodeEditorAdapter.onDidChangeConfiguration,
        .on_will_dispose = CodeEditorAdapter.onWillDispose,
        .undo = CodeEditorAdapter.undo,
        .redo = CodeEditorAdapter.redo,
        .select_all = CodeEditorAdapter.selectAll,
        .cancel_selection = CodeEditorAdapter.cancelSelection,
        .remove_secondary_cursors = CodeEditorAdapter.removeSecondaryCursors,
        .insert_line_before = CodeEditorAdapter.insertLineBefore,
        .insert_line_after = CodeEditorAdapter.insertLineAfter,
        .indent_lines = CodeEditorAdapter.indentLines,
        .outdent_lines = CodeEditorAdapter.outdentLines,
        .move_line_start = CodeEditorAdapter.moveLineStart,
        .move_line_end = CodeEditorAdapter.moveLineEnd,
        .flash_ranges = CodeEditorAdapter.flashRanges,
        .get_selections = CodeEditorAdapter.getSelections,
        .execute_editor_commands = CodeEditorAdapter.executeEditorCommands,
        .execute_command = CodeEditorAdapter.executeCommand,
        .set_selections = CodeEditorAdapter.setSelections,
        .apply_text_edits = CodeEditorAdapter.applyTextEdits,
        .apply_text_edits_with_positions = CodeEditorAdapter.applyTextEditsWithPositions,
        .push_undo_stop = CodeEditorAdapter.pushUndoStop,
        .close_typing_group = CodeEditorAdapter.closeTypingGroup,
        .apply_command_result = CodeEditorAdapter.applyCommandResult,
        .cursor_model = CodeEditorAdapter.cursorModel,
        .cursor_view_model = CodeEditorAdapter.cursorViewModel,
        .cursor_configuration = CodeEditorAdapter.cursorConfiguration,
        .word_separators = CodeEditorAdapter.wordSeparators,
        .spread_multicursor_paste = CodeEditorAdapter.spreadMulticursorPaste,
        .get_cursor_column_select_data = CodeEditorAdapter.getCursorColumnSelectData,
        .apply_column_selection = CodeEditorAdapter.applyColumnSelection,
        .scroll_editor = CodeEditorAdapter.scrollEditor,
        .reveal_line = CodeEditorAdapter.revealLine,
        .cursor_move = CodeEditorAdapter.cursorMove,
        .format_document = CodeEditorAdapter.formatDocument,
        .format_selection = CodeEditorAdapter.formatSelection,
        .kill_secondary_cursors = CodeEditorAdapter.killSecondaryCursors,
        .ensure_cursor_visible = CodeEditorAdapter.ensureCursorVisible,
        .refresh_cursor_options = CodeEditorAdapter.refreshCursorOptions,
        .comment_rule = CodeEditorAdapter.commentRule,
        .get_cursor_states = CodeEditorAdapter.getCursorStates,
        .apply_cursor_states = CodeEditorAdapter.applyCursorStates,
        .set_mouse_cursor_states = CodeEditorAdapter.setMouseCursorStates,
        .update_selections_with_reason = CodeEditorAdapter.updateSelectionsWithReason,
        .emit_cursor_state_changed = CodeEditorAdapter.emitCursorStateChanged,
        .apply_edit_operations = CodeEditorAdapter.applyEditOperations,
        .execute_replace_commands = CodeEditorAdapter.executeReplaceCommands,
        .expand_line_selection = CodeEditorAdapter.expandLineSelection,
        .clock_io = CodeEditorAdapter.clockIo,
        .get_model = CodeEditorAdapter.getModel,
        .set_position = CodeEditorAdapter.setPosition,
        .get_selection = CodeEditorAdapter.getSelection,
        .set_message = CodeEditorAdapter.setMessage,
        .is_simple_widget = CodeEditorAdapter.isSimpleWidget,
        .in_diff_editor = CodeEditorAdapter.inDiffEditor,
    };

    pub fn getModel(self: *const Editor) ?*TextModel {
        return if (self.hasModel()) self.model else null;
    }

    /// CodeEditorWidget.setModel: the widget and its event subscribers are
    /// retained; only the view-model, cursors and model registrations change.
    pub fn setModel(self: *Editor, document: ?*EditorDocument) !void {
        const old_document = if (self.hasModel()) self.document else null;
        if (old_document == document) return;
        const had_view_focus = self.view_focus;
        self.cancelFormat();
        // Retain both event URIs across detaching even the last editor view.
        if (old_document) |old| old.retain();
        defer if (old_document) |old| old.release();
        if (document) |new| new.retain();
        errdefer if (document) |new| new.release();
        var change: editor_common.IModelChangedEvent = .{
            .oldModelUrl = if (old_document) |old| old.model.uri() else null,
            .newModelUrl = if (document) |new| new.model.uri() else null,
        };
        self.on_will_change_model.fire(change) catch {};
        self.detachModel();
        if (document) |new| self.attachModel(new) catch |err| {
            change.newModelUrl = null;
            self.on_did_change_model.fire(change) catch {};
            return err;
        };
        if (self.view_model_change) |notify| if (self.view_model_change_context) |context| notify(context);
        if (!self.hasModel()) {
            if (self.view_focus) self.setViewFocus(false);
        } else if (had_view_focus and !self.view_focus) {
            self.setViewFocus(true);
        }
        self.on_did_change_model.fire(change) catch {};
    }

    /// Takes over the reference to document only after successful attachment.
    fn attachModel(self: *Editor, document: *EditorDocument) !void {
        std.debug.assert(!self.hasModel());
        const allocator = self.allocator;
        const model = document.model;
        const language_id = model.getLanguageId();
        const resolved = model.getOptions();
        self.document = document;
        self.path = document.path;
        self.model = model;
        self.undo_redo = document.undo_redo;
        self.codec = document.codec;
        self.language_service = document.language_service;
        self.language_config_service = document.language_config_service;
        self.dirty_state = document.isDirty();
        self.gutter_number_width = if (self.gutter_line_numbers) @max(digitsFor(model.getLineCount()), self.gutter_line_numbers_min_chars) else 0;
        self.gutter_fold_width = if (self.gutter_folding) 1 else 0;
        self.gutter_width = self.gutter_number_width + self.gutter_fold_width + self.line_decorations_width;
        self.scrollbar_width = @min(self.scrollbar_width, self.screen_width -| self.gutter_width -| 1);
        const text_width = self.textAreaWidth();
        self.view_lines = try ProjectedViewModelLines.initForEditor(
            allocator,
            @intFromPtr(self),
            model,
            self.effectiveWrappingColumn(text_width),
            resolved.tabSize,
            self.wrapping_indent,
            .normal,
        );
        errdefer self.view_lines.deinit();
        self.view_event_dispatcher = .init(allocator);
        errdefer self.view_event_dispatcher.deinit();
        _ = try self.view_event_dispatcher.on_event.listen(self, onViewModelEvent);
        self.converter = CoordinatesConverter.init(&self.view_lines);
        self.model_adapter = TextModelCursorSimpleModel.init(allocator, model);
        errdefer self.model_adapter.deinit();
        self.after_edit = .{ .model = model };
        self.cursor_config.tabSize = resolved.tabSize;
        self.cursor_config.indentSize = resolved.indentSize;
        self.cursor_config.insertSpaces = resolved.insertSpaces;
        self.cursor_config.pageSize = self.textHeight();
        self.cursor_config.languageConfigurationService = self.language_config_service.interface();
        try self.configureCharacterPairs(language_id);
        self.view_layout = try ViewLayout.init(allocator, self.view_lines.getViewLineCount(), text_width, self.textHeight());
        errdefer self.view_layout.deinit();
        self.view_layout.setViewportWrapping(self.getWrappingInfo().is_viewport_wrapping);
        _ = try self.view_layout.onDidScroll().listen(self, onViewLayoutScroll);
        _ = try self.view_layout.onDidContentSizeChange().listen(self, onContentSizeChanged);
        const context = try allocator.create(CursorContext);
        errdefer allocator.destroy(context);
        context.* = CursorContext.init(model, self.view_lines.interface(), self.converter.interface(), &self.cursor_config);
        self.cursor_context = context;
        errdefer self.cursor_context = null;
        self.cursors = try CursorCollection.init(allocator, context);
        errdefer {
            self.cursors.?.deinit();
            self.cursors = null;
        }
        self.refreshAutoIndent();
        self.language_listener_id = try model.listenDidChangeLanguage(self, languageChangedCallback);
        errdefer model.removeDidChangeLanguageListener(self.language_listener_id);
        self.view_model_registration = try model.registerViewModel(self, onDidChangeContentOrInjectedText);
        errdefer self.view_model_registration.dispose();
        self.content_listener_id = try model.onDidChangeContentWithContextId(self, contentChangedCallback);
        errdefer model.removeDidChangeContentListener(self.content_listener_id);
        self.options_listener_id = try model.listenDidChangeOptions(self, optionsChangedCallback);
        errdefer model.removeDidChangeOptionsListener(self.options_listener_id);
        self.decorations_listener_id = try model.onDidChangeDecorationsWithContextId(self, decorationChangedCallback);
        errdefer model.removeDidChangeDecorationsListener(self.decorations_listener_id);
        self.injected_text_listener_id = try model.listenDidChangeInjectedText(self, injectedTextChangedCallback);
        errdefer model.removeDidChangeInjectedTextListener(self.injected_text_listener_id);
        self.tokens_listener = try model.listenDidChangeTokens(self, tokensChangedCallback);
        errdefer self.tokens_listener.dispose();
        // Upstream CodeEditorWidget._attachModel: if the model is disposed
        // from under the editor, detach first so model-bound listeners and
        // registrations (including marker decorations) are released while
        // the model is still usable for removing them.
        self.will_dispose_listener = try model.listenWillDispose(self, modelWillDisposeCallback);
        errdefer {
            model.unlistenWillDispose(self.will_dispose_listener.?);
            self.will_dispose_listener = null;
        }
        self.attached_view = try model.onBeforeAttached();
        errdefer if (self.attached_view) |view| {
            model.onBeforeDetached(view) catch {};
            allocator.destroy(view);
            self.attached_view = null;
        };
        self.viewport_start = try view_model_impl.ViewportStart.create(model);
        errdefer if (self.viewport_start) |*viewport_start| {
            viewport_start.dispose();
            self.viewport_start = null;
        };
        try document.addView(.{ .context = self, .notify = onDocumentEvent, .apply_language = applyDocumentLanguage, .is_writable = isDocumentViewWritable });
        self.model_attached = true;
        if (self.window_queue) |window| {
            model.window_io = window.io;
            model.tokenization().tokens.attachWindow(window);
        }
        self.attachLanguageServices(self.language_features, self.marker_service, self.marker_decorations);
        // Establish the initial selection for the new view-model.
        self.emitCursorStateChangedForce(.NotSet);
    }

    /// Creates a second editor view over `source`'s document, matching
    /// upstream `EditorInput.copy()` plus the new editor pane that a split
    /// group opens. The text model, undo history, language services and
    /// saved/dirty state are shared; wrapping, cursors, folding, selection and
    /// scroll position are independent view state.
    pub fn createViewFromEditor(source: *Editor, width: usize, height: usize) !*Editor {
        return createViewFromEditorWithOptions(source, width, height, .{ .reserve_scrollbar = source.scrollbar_width != 0 });
    }

    pub fn createViewFromDocument(document: *EditorDocument, width: usize, height: usize, options: CreateOptions) !*Editor {
        document.retain();
        errdefer document.release();
        return createView(document.allocator, document, width, height, options);
    }

    pub fn createViewFromEditorWithOptions(source: *Editor, width: usize, height: usize, options: CreateOptions) !*Editor {
        var split_options = options;
        if (split_options.contributions == .registered) split_options.contributions = if (source.install_contributions) |callback| .{ .custom = callback } else .none;
        const editor = try createViewFromDocument(source.document, width, height, split_options);
        editor.keybinding_dispatch = source.keybinding_dispatch;
        editor.read_only = source.read_only;
        editor.status_row = source.status_row;
        editor.gutter_line_numbers = source.gutter_line_numbers;
        editor.gutter_line_numbers_min_chars = source.gutter_line_numbers_min_chars;
        editor.gutter_folding = source.gutter_folding;
        editor.line_decorations_width = source.line_decorations_width;
        if (source.code_editor_service) |service| {
            editor.attachCodeEditorService(service, source.contribution_services) catch |err| {
                editor.deinit();
                source.allocator.destroy(editor);
                return err;
            };
        }
        if (source.language_features) |features| {
            editor.attachLanguageServices(features, source.marker_service, source.marker_decorations);
        }

        // `fillActiveEditorViewState`: carry the visible range and selections
        // into the copied pane so a split looks like a duplicate, not a reset.
        const selections = source.getSelections() catch null;
        if (selections) |value| {
            defer source.allocator.free(value);
            editor.setTextEditorSelectionSource(.PROGRAMMATIC);
            editor.setSelections(value) catch {};
        }
        _ = editor.setTopViewLine(source.topViewLine());
        editor.refreshLayout() catch {};
        return editor;
    }

    /// Installs the find/replace callbacks used by the editor keybindings.
    pub fn setFindController(
        self: *Editor,
        context: ?*anyopaque,
        start_fn: ?*const fn (context: *anyopaque, replace: bool) anyerror!void,
    ) void {
        self.find_context = context;
        self.find_start_fn = start_fn;
    }

    /// In-memory equivalent of updating the code editor's cursorStyle option.
    /// Clearing an older owner's override must not undo a newer override.
    pub fn setCursorStyleOverride(self: *Editor, owner: *const anyopaque, style: ?TextEditorCursorStyle) void {
        self.setCursorOverride(owner, if (style) |value| .{ .style = value } else null);
    }

    pub fn setCursorOverride(self: *Editor, owner: *const anyopaque, cursor: ?editorBrowser.CursorOverride) void {
        const previous = if (self.cursor_style_override) |value| value.cursor else null;
        if (cursor) |value| {
            self.cursor_style_override = .{ .owner = owner, .cursor = value };
        } else {
            if (self.cursor_style_override == null or self.cursor_style_override.?.owner != owner) return;
            self.cursor_style_override = null;
        }
        if (std.meta.eql(previous, cursor)) return;
        const old_mapper = if (previous) |value| value.text_selection else null;
        const new_mapper = if (cursor) |value| value.text_selection else null;
        if (self.cursor_style_options) |options| options.update(options.context, old_mapper != new_mapper);
    }

    pub fn cursorStyleOverride(self: *const Editor) ?TextEditorCursorStyle {
        return if (self.cursor_style_override) |value| value.cursor.style else null;
    }

    /// In-memory equivalent of overriding the cursor's theme colors for
    /// native modal extensions. Clearing an older owner's override must not
    /// undo a newer override.
    pub fn setCursorColorsOverride(
        self: *Editor,
        owner: *const anyopaque,
        colors: ?@import("../../../common/config/editorOptions.zig").TextEditorCursorColors,
    ) void {
        const previous = self.cursorColorsOverride();
        if (colors) |value| {
            self.cursor_colors_override = .{ .owner = owner, .colors = value };
        } else {
            if (self.cursor_colors_override == null or self.cursor_colors_override.?.owner != owner) return;
            self.cursor_colors_override = null;
        }
        if (std.meta.eql(previous, colors)) return;
        if (self.cursor_colors_options) |options| options.update(options.context);
    }

    pub fn cursorColorsOverride(self: *const Editor) ?@import("../../../common/config/editorOptions.zig").TextEditorCursorColors {
        return if (self.cursor_colors_override) |value| value.colors else null;
    }

    /// Installs the sink that paints vim/helix incremental-search matches.
    /// `null` detaches it when the owning tab is destroyed.
    pub fn setSearchHighlightSink(self: *Editor, sink: ?editorBrowser.DecorationSink) void {
        self.search_highlight_sink = sink;
    }

    /// Terminal copy feedback belongs to this editor view even when several
    /// editors share its model. The view projects these model ranges with
    /// the other inline decorations at render time.
    pub fn flashRanges(self: *Editor, ranges: []const Range) void {
        const window = self.window_queue orelse return;
        const host = window.selectionFlashHost() orelse return;
        self.flash_ranges.ensureTotalCapacity(self.allocator, ranges.len) catch return;
        self.flash_ranges.clearRetainingCapacity();
        for (ranges) |range| {
            if (!range.isEmpty()) self.flash_ranges.appendAssumeCapacity(range);
        }
        if (self.flash_ranges.items.len == 0) {
            self.range_flash.cancel();
            return;
        }
        self.range_flash.start(host, .{ .context = self, .notify = flashChanged });
        if (!self.range_flash.active()) self.flash_ranges.clearRetainingCapacity();
    }

    fn flashChanged(context: *anyopaque) void {
        const self: *Editor = @ptrCast(@alignCast(context));
        if (!self.range_flash.active()) self.flash_ranges.clearRetainingCapacity();
        self.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
    }

    /// Replaces the incremental-search highlights. `matches` reuse the
    /// find-match decoration kind and `current` the current-find-match kind,
    /// matching Ctrl+F colors. An empty slice clears the highlights.
    pub fn setSearchHighlights(self: *Editor, matches: []const Range, current: ?Range) void {
        const sink = self.search_highlight_sink orelse return;
        const set = sink.set orelse return;

        var decorations: ArrayList(editorBrowser.Decoration) = .empty;
        defer decorations.deinit(self.allocator);
        decorations.ensureTotalCapacity(self.allocator, matches.len + 1) catch {
            set(sink.context, &.{});
            return;
        };
        for (matches) |range| {
            decorations.appendAssumeCapacity(.{
                .range = range,
                .kind = if (Range.equalsRange(range, current)) .current_find_match else .find_match,
            });
        }
        if (current) |range| {
            var included = false;
            for (matches) |match| {
                if (Range.equalsRange(match, range)) {
                    included = true;
                    break;
                }
            }
            if (!included) decorations.appendAssumeCapacity(.{ .range = range, .kind = .current_find_match });
        }
        set(sink.context, decorations.items);
    }

    pub fn lookupShortcut(self: *Editor, id: []const u8) !?@import("../../../../base/common/keybindings.zig").ResolvedKeybinding {
        const dispatch = self.keybinding_dispatch orelse return null;
        return dispatch.lookup(dispatch.context, self.allocator, id);
    }

    /// Attaches the workbench-owned keybinding resolver/executor. A null
    /// dispatch leaves only the direct editor commands available.
    pub fn attachKeybindingDispatch(self: *Editor, dispatch: ?keybinding_dispatch.KeybindingDispatch) void {
        self.keybinding_dispatch = dispatch;
    }

    /// One editor command and, when it has one, its upstream `kbOpts` default
    /// keybindings. The command table only executes; the owning window
    /// registers `keybindings` in its `KeybindingsRegistry`.
    pub const ShortcutAction = struct {
        id: []const u8,
        run: *const fn (*anyopaque) anyerror!void,
        keybindings: []const keybinding_registry.IKeybindingRule = &.{},

        pub fn init(comptime id: []const u8, comptime action: anytype) ShortcutAction {
            return .{ .id = id, .run = struct {
                fn run(context: *anyopaque) anyerror!void {
                    const target = editorOf(context);
                    if (@typeInfo(@TypeOf(action)).@"fn".param_types[0].? == editorBrowser.ICodeEditor) return action(target.interface());
                    return action(target);
                }
            }.run };
        }

        pub fn initWithKeybindings(
            comptime id: []const u8,
            comptime action: anytype,
            comptime rules: []const keybinding_registry.IKeybindingRule,
        ) ShortcutAction {
            var result = ShortcutAction.init(id, action);
            result.keybindings = rules;
            return result;
        }
    };

    fn ensureShortcutCommands(self: *Editor) !void {
        if (self.shortcut_commands_ready) return;
        for ([_][]const ShortcutAction{ &shortcut_actions, self.contribution_shortcuts }) |actions| for (actions) |spec| {
            try self.shortcut_commands.register(.{
                .id = spec.id,
                .context = self,
                .run = spec.run,
            });
        };
        self.shortcut_commands_ready = true;
    }

    /// Executes one editor action by command id. The host keybinding executor
    /// calls this after resolving the key, so a split/diff pane executes the
    /// command on the editor that owns the key event.
    pub fn executeShortcutCommand(self: *Editor, command_id: []const u8) !bool {
        try self.ensureShortcutCommands();
        if (self.shortcut_commands.get(command_id) == null) return false;
        self.onBeforeInteractionEvent();
        self.clearMessage();
        return self.shortcut_commands.execute(command_id);
    }

    /// Resolves a shortcut through a standalone editor keybinding dispatch host
    /// (used by standalone editor tests without a workbench window listener).
    pub fn dispatchShortcut(self: *Editor, event: input.KeyEvent) !bool {
        const dispatch = self.keybinding_dispatch orelse return false;
        const dispatch_fn = dispatch.dispatch orelse return false;
        const is_char = std.meta.activeTag(event.key) == .char;
        const is_navigation = switch (event.key) {
            .left, .right, .up, .down, .home, .end, .page_up, .page_down => true,
            else => false,
        };
        const is_editing = switch (event.key) {
            .enter, .tab, .backtab, .backspace, .delete, .escape => true,
            else => false,
        };
        // Insert is the terminal-friendly copy/paste modifier key
        // (`Ctrl+Insert`/`Shift+Insert`); it is not a character and would
        // otherwise never reach the keybinding registry.
        const is_insert = std.meta.activeTag(event.key) == .insert;
        const blocked = event.mods.ctrl or event.mods.alt;
        if (!is_navigation and !is_editing and !is_insert) {
            if (!is_char or !blocked) return false;
        }

        const consumed = try dispatch_fn(dispatch.context, self, event);
        if (is_navigation or is_editing or is_insert) return consumed;
        return true;
    }

    pub fn beginModalKeyDispatch(self: *Editor) void {
        self.modal_key_dispatch_depth += 1;
    }

    pub fn endModalKeyDispatch(self: *Editor) void {
        self.modal_key_dispatch_depth -|= 1;
    }

    /// Port of `ViewModel.startComposition`: begins an IME composition session
    /// with a dedicated undo boundary and notifies view listeners.
    pub fn startComposition(self: *Editor) void {
        if (self.composition_in_progress) return;
        self.composition_in_progress = true;
        self.composition_utf16_len = 0;
        self.pushUndoStop();
        self.emitViewEvent(.{ .ViewCompositionStart = .{} });
    }

    /// Port of `ViewModel.compositionType`: replaces `replace_prev_utf16` code
    /// units before each cursor with `text` inside the active composition undo
    /// group, without running auto-closing/auto-indent typing interceptors.
    pub fn compositionType(self: *Editor, text: []const u8, replace_prev_utf16: usize) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (!self.hasModel()) return;
        self.onBeforeInteractionEvent();
        if (!self.composition_in_progress) self.startComposition();

        const selections = try self.getSelectionsCopy();
        defer self.allocator.free(selections);
        const cmds = try self.allocator.alloc(?cursorCommon.ReplaceCommand, selections.len);
        defer self.allocator.free(cmds);
        for (selections, 0..) |sel, i| {
            const start = sel.getStartPosition();
            const end = sel.getEndPosition();
            const replace_col = if (start.column > replace_prev_utf16)
                start.column - replace_prev_utf16
            else
                1;
            cmds[i] = .{
                .range = Range.init(start.lineNumber, replace_col, end.lineNumber, end.column),
                .text = text,
            };
        }
        try self.executeReplaceCommandsFor(selections, cmds);
        self.prev_edit_operation_type = .TypingOther;
        self.composition_utf16_len = utf16Length(text);
    }

    /// Port of `ViewModel.endComposition`: optionally commits final text
    /// replacing the active preedit, closes the undo boundary, and notifies
    /// view listeners.
    pub fn endComposition(self: *Editor, committed_text: ?[]const u8) !void {
        if (!self.composition_in_progress) {
            if (committed_text) |text| {
                if (text.len > 0) try self.insertText(text);
            }
            return;
        }
        if (committed_text) |text| {
            try self.compositionType(text, self.composition_utf16_len);
        }
        self.composition_in_progress = false;
        self.composition_utf16_len = 0;
        self.pushUndoStop();
        self.emitViewEvent(.{ .ViewCompositionEnd = .{} });
    }

    fn utf16Length(utf8: []const u8) usize {
        var units: usize = 0;
        var i: usize = 0;
        while (i < utf8.len) {
            const len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch 1;
            const end = @min(i + len, utf8.len);
            const cp = std.unicode.utf8Decode(utf8[i..end]) catch utf8[i];
            units += if (cp > 0xFFFF) 2 else 1;
            i = end;
        }
        return units;
    }

    /// Inserts printable text character-by-character through `typeCharacter`
    /// (the base `"default:type"` handler).
    pub fn typeText(self: *Editor, text: []const u8) !void {
        var offset: usize = 0;
        while (offset < text.len) {
            const length = std.unicode.utf8ByteSequenceLength(text[offset]) catch 1;
            const end = @min(offset + length, text.len);
            try self.typeCharacter(text[offset..end]);
            offset = end;
        }
    }

    /// Routes printable typing through the workbench `"type"` command when
    /// attached (matching upstream `CoreEditingCommands.Type`), falling back
    /// to direct `typeText` for standalone editors or re-entrant modal dispatch.
    /// Returns true when a stacked `"type"` override handled the text.
    pub fn dispatchTypeText(self: *Editor, text: []const u8) !bool {
        if (self.modal_key_dispatch_depth == 0) {
            if (self.keybinding_dispatch) |dispatch| {
                if (dispatch.execute_type) |execute_type| {
                    return execute_type(dispatch.context, self, text);
                }
            }
        }
        try self.typeText(text);
        return false;
    }

    /// Attaches the workbench's shared language services. Idempotent so both
    /// pre-existing and newly opened tabs can be wired.
    pub fn attachCodeEditorService(self: *Editor, service: @import("../../services/codeEditorService.zig").ICodeEditorService, services: ?*@import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService) !void {
        const changed = self.code_editor_service == null or self.code_editor_service.?.context != service.context;
        if (self.code_editor_service) |previous| {
            if (previous.context != service.context) {
                try service.addCodeEditor(self.interface());
                previous.removeCodeEditor(self.interface());
            }
        } else try service.addCodeEditor(self.interface());
        self.code_editor_service = service;
        if (changed or self.contribution_services != services) {
            self.contribution_services = services;
            self.on_did_change_contribution_services.fire({}) catch {};
        }
    }

    pub fn attachLanguageServices(
        self: *Editor,
        features: ?*LanguageFeaturesService,
        marker_service: ?*MarkerService,
        marker_decorations: ?*MarkerDecorationsService,
    ) void {
        const markers_changed = self.marker_service != marker_service;
        self.marker_service = marker_service;
        if (markers_changed) self.on_did_change_marker_service.fire({}) catch {};
        self.marker_decorations = marker_decorations;
        if (self.language_features != features) {
            self.detachLanguageProviderRegistries();
            self.language_features = features;
            self.on_did_change_language_features.fire(features) catch {};
        }
        if (features) |service| if (self.code_action_registry_listener == null) {
            self.code_action_registry_listener = service.code_action_provider.on_did_change.listen(self, onLanguageProviderChanged) catch null;
        };
        if (features) |service| if (self.rename_registry_listener == null) {
            self.rename_registry_listener = service.rename_provider.on_did_change.listen(self, onLanguageProviderChanged) catch null;
        };
        if (features) |service| if (self.signature_help_registry_listener == null) {
            self.signature_help_registry_listener = service.signature_help_provider.on_did_change.listen(self, onLanguageProviderChanged) catch null;
        };
        self.updateLanguageProviderContext();
        if (!self.hasModel()) return;
        if (marker_decorations) |service| {
            if (!self.marker_model_registered) {
                service.registerModel(self.model) catch {};
                self.marker_model_registered = true;
            }
        }
    }

    const FormatKind = enum { document, selection, paste };

    // The formatting action owns a cancellable window-fiber request. Model
    // and registry events invalidate it before the provider result is applied.
    const FormatRequest = struct {
        editor: *Editor,
        window: *window_dispatch.Queue,
        kind: FormatKind,
        paste_range: ?Range,
        source: CancellationTokenSource,
        future: Io.Future(anyerror!void),
        completion: window_dispatch.Task,
        listeners: [3]?@import("../../../../base/common/event.zig").SignalSubscription = @splat(null),
        content_listener: ?usize = null,
        applying: bool = false,

        fn changed(self: *FormatRequest) !void {
            if (!self.applying) self.source.cancel();
        }

        fn contentChanged(_: InternalModelContentChangeEvent, self: *FormatRequest) !void {
            try self.changed();
        }

        fn registryChanged(self: *FormatRequest) !void {
            self.source.cancel();
        }

        fn run(self: *FormatRequest) anyerror!void {
            defer self.completion.post();
            const token = try self.source.token();
            try token.throwIfCancellationRequested();
            switch (self.kind) {
                .document => try self.editor.formatDocumentWithToken(token),
                .selection => try self.editor.formatSelectionWithToken(token),
                .paste => try self.editor.formatRangeWithToken(self.paste_range.?, token),
            }
        }

        fn dispose(self: *FormatRequest) void {
            for (self.listeners) |listener| if (listener) |value| value.dispose();
            if (self.content_listener) |listener| self.editor.model.removeDidChangeContentListener(listener);
            self.source.deinit();
            self.completion.schedule(null);
            self.editor.allocator.destroy(self);
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *FormatRequest = @ptrCast(@alignCast(context));
            const editor = self.editor;
            editor.pending_format = null;
            defer self.dispose();
            self.future.await(self.window.io) catch |err| {
                if (err != error.CancellationError and err != error.Canceled) editor.setMessage("Formatting failed: {s}", .{@errorName(err)});
            };
            return true;
        }
    };

    fn cancelFormat(self: *Editor) void {
        const request = self.pending_format orelse return;
        self.pending_format = null;
        request.completion.detach();
        request.source.cancel();
        request.future.cancel(request.window.io) catch {};
        request.dispose();
    }

    fn asyncFormatter(registry: anytype, allocator: Allocator, model: *TextModel) !bool {
        const providers = try registry.ordered(allocator, model, false);
        defer allocator.free(providers);
        for (providers) |provider| if (provider.requires_window_fiber) return true;
        return false;
    }

    pub fn formatDocument(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (try self.requestFormat(.document, null)) return;
        return self.formatDocumentWithToken(.None);
    }

    pub fn formatSelection(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (try self.requestFormat(.selection, null)) return;
        return self.formatSelectionWithToken(.None);
    }

    pub fn formatPastedRange(self: *Editor, range: Range) !void {
        if (self.read_only or try self.requestFormat(.paste, range)) return;
        try self.formatRangeWithToken(range, .None);
    }

    fn requestFormat(self: *Editor, kind: FormatKind, paste_range: ?Range) !bool {
        self.cancelFormat();
        const window = self.window_queue orelse return false;
        if (window.scheduler == null) return false;
        const features = self.language_features orelse return false;
        const defer_document = kind == .document and try asyncFormatter(&features.document_formatting_edit_provider, self.allocator, self.model);
        const defer_range = try asyncFormatter(&features.document_range_formatting_edit_provider, self.allocator, self.model);
        if (!defer_document and !defer_range) return false;
        const request = try self.allocator.create(FormatRequest);
        errdefer self.allocator.destroy(request);
        var source = try CancellationTokenSource.init(self.allocator);
        errdefer source.deinit();
        request.* = .{
            .editor = self,
            .window = window,
            .kind = kind,
            .paste_range = paste_range,
            .source = source,
            .future = undefined,
            .completion = .{ .queue = window, .context = request, .run = FormatRequest.complete, .progress = true },
        };
        errdefer {
            for (request.listeners) |listener| if (listener) |value| value.dispose();
            if (request.content_listener) |listener| self.model.removeDidChangeContentListener(listener);
        }
        request.listeners[0] = try features.document_formatting_edit_provider.on_did_change.listenSignal(request, FormatRequest.registryChanged);
        request.listeners[1] = try features.document_range_formatting_edit_provider.on_did_change.listenSignal(request, FormatRequest.registryChanged);
        if (kind == .selection) request.listeners[2] = try self.on_did_change_cursor_selection.listenSignal(request, FormatRequest.changed);
        request.content_listener = try self.model.onDidChangeContentWithContextId(request, FormatRequest.contentChanged);
        request.future = try window.io.concurrent(FormatRequest.run, .{request});
        self.pending_format = request;
        return true;
    }

    fn applyFormatEdits(self: *Editor, edits: []const TextEdit) !void {
        if (self.pending_format) |request| request.applying = true;
        defer if (self.pending_format) |request| {
            request.applying = false;
        };
        try self.applyTextEdits(edits, &.{});
    }

    fn formatDocumentWithToken(self: *Editor, token: CancellationToken) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (self.language_features) |features| {
            // Port of `getRealAndSyntheticDocumentFormattersOrdered` from
            // `editor/contrib/format/browser/format.ts`: range formatters that
            // are not shadowed by a document formatter from the same extension
            // format the full model range. The TypeScript extension registers
            // only a range formatter.
            var seen: std.ArrayList([]const u8) = .empty;
            defer seen.deinit(self.allocator);
            const providers = try features.document_formatting_edit_provider.ordered(self.allocator, self.model, false);
            defer self.allocator.free(providers);
            for (providers) |provider| {
                try token.throwIfCancellationRequested();
                if (provider.extension_id.len > 0) {
                    var already_seen = false;
                    for (seen.items) |extension_id| {
                        if (std.mem.eql(u8, extension_id, provider.extension_id)) {
                            already_seen = true;
                            break;
                        }
                    }
                    if (!already_seen) try seen.append(self.allocator, provider.extension_id);
                }
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const edits = provider.provide_document_formatting_edits(
                    provider.context,
                    arena.allocator(),
                    self.model.interface(),
                    .{ .tab_size = @intCast(self.cursor_config.tabSize), .insert_spaces = self.cursor_config.insertSpaces },
                    token,
                ) catch continue;
                try token.throwIfCancellationRequested();
                if (edits.len == 0) continue;
                const text_edits = try self.allocator.alloc(TextEdit, edits.len);
                defer self.allocator.free(text_edits);
                for (edits, 0..) |edit, index| text_edits[index] = .{ .range = edit.range, .text = edit.text };
                try self.applyFormatEdits(text_edits);
                self.setMessage("Formatted document", .{});
                return;
            }
            const range_providers = try features.document_range_formatting_edit_provider.ordered(self.allocator, self.model, false);
            defer self.allocator.free(range_providers);
            const line_count = self.model.getLineCount();
            const full_range = Range.init(1, 1, line_count, self.model.getLineMaxColumn(line_count));
            for (range_providers) |provider| {
                try token.throwIfCancellationRequested();
                if (provider.extension_id.len > 0) {
                    var already_seen = false;
                    for (seen.items) |extension_id| {
                        if (std.mem.eql(u8, extension_id, provider.extension_id)) {
                            already_seen = true;
                            break;
                        }
                    }
                    if (already_seen) continue;
                    try seen.append(self.allocator, provider.extension_id);
                }
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const edits = provider.provide_document_range_formatting_edits(
                    provider.context,
                    arena.allocator(),
                    self.model.interface(),
                    full_range,
                    .{ .tab_size = @intCast(self.cursor_config.tabSize), .insert_spaces = self.cursor_config.insertSpaces },
                    token,
                ) catch continue;
                try token.throwIfCancellationRequested();
                if (edits.len == 0) continue;
                const text_edits = try self.allocator.alloc(TextEdit, edits.len);
                defer self.allocator.free(text_edits);
                for (edits, 0..) |edit, index| text_edits[index] = .{ .range = edit.range, .text = edit.text };
                try self.applyFormatEdits(text_edits);
                self.setMessage("Formatted document", .{});
                return;
            }
        }
        try token.throwIfCancellationRequested();
        self.setMessage("No formatter for {s} files", .{self.languageId()});
    }

    /// Port of `FormatSelectionAction`: run the range formatter for each
    /// selection. The first provider that returns edits wins, matching the
    /// document formatter's provider ordering.
    fn formatSelectionWithToken(self: *Editor, token: CancellationToken) !void {
        if (self.read_only) return self.readOnlyEdit();
        const features = self.language_features orelse return;
        if (!features.document_range_formatting_edit_provider.has(self.model)) return;
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        if (selections.len == 0) return;

        for (selections) |selection| {
            const range = Range.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            );
            try self.formatRangeWithToken(range, token);
        }
        try token.throwIfCancellationRequested();
        self.setMessage("Formatted selection", .{});
    }

    fn formatRangeWithToken(self: *Editor, range: Range, token: CancellationToken) !void {
        const features = self.language_features orelse return;
        const providers = try features.document_range_formatting_edit_provider.ordered(self.allocator, self.model, false);
        defer self.allocator.free(providers);
        if (providers.len == 0) return;

        for (providers) |provider| {
            try token.throwIfCancellationRequested();
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const edits = provider.provide_document_range_formatting_edits(
                provider.context,
                arena.allocator(),
                self.model.interface(),
                range,
                .{ .tab_size = @intCast(self.cursor_config.tabSize), .insert_spaces = self.cursor_config.insertSpaces },
                token,
            ) catch continue;
            try token.throwIfCancellationRequested();
            if (edits.len == 0) continue;
            const text_edits = try self.allocator.alloc(TextEdit, edits.len);
            defer self.allocator.free(text_edits);
            for (edits, 0..) |edit, index| text_edits[index] = .{ .range = edit.range, .text = edit.text };
            try self.applyFormatEdits(text_edits);
            break;
        }
    }

    /// Applies a late workbench language catalog (the extension scan runs
    /// after early editors may already be open). The document owns the
    /// registration, so a split copy reuses it instead of registering the same
    /// contributions twice.
    pub fn applyLanguageCatalog(self: *Editor, catalog: *const language_catalog.LanguageCatalog) !void {
        if (self.document.catalog == catalog) return;
        try self.applyCatalog(catalog);
    }

    /// Re-applies the current catalog after the workbench rebuilt its language
    /// and configuration entries (a late extension scan).
    pub fn reloadLanguageCatalog(self: *Editor) !void {
        const catalog = self.document.catalog orelse return;
        try self.applyCatalog(catalog);
    }

    fn applyCatalog(self: *Editor, catalog: *const language_catalog.LanguageCatalog) !void {
        try self.document.setLanguageCatalog(catalog);
    }

    pub fn deinit(self: *Editor) void {
        self.range_flash.cancel();
        self.flash_ranges.deinit(self.allocator);
        self.cancelFormat();
        if (self.code_editor_service) |service| service.removeCodeEditor(self.interface());
        self.on_will_dispose.fire({}) catch {};
        self.contributions.deinit(self.allocator);
        self.detachLanguageProviderRegistries();
        self.detachModel();
        self.on_will_dispose.deinit();
        self.on_did_change_color_theme.deinit();
        self.on_did_change_window.deinit();
        self.on_will_change_model.deinit();
        self.on_did_change_contribution_services.deinit();
        self.on_did_change_language_features.deinit();
        self.on_did_change_model.deinit();
        self.word_separators.deinit();
        self.on_did_change_cursor_position.deinit();
        self.on_did_change_cursor_selection.deinit();
        self.on_will_type.deinit();
        self.on_will_copy.deinit();
        self.on_will_cut.deinit();
        self.on_will_paste.deinit();
        self.on_drop_into_editor.deinit();
        self.on_did_paste.deinit();
        self.on_did_change_paste_drop_boundary.deinit();
        self.on_did_change_marker_service.deinit();
        self.on_did_change_linked_editing.deinit();
        self.on_did_change_standalone_color_picker_visible.deinit();
        self.on_did_change_standalone_color_picker_focused.deinit();
        self.on_did_change_selection_diagnostics.deinit();
        self.on_did_change_model_language.deinit();
        self.on_did_change_model_content.deinit();
        self.on_did_change_model_options.deinit();
        self.on_did_change_model_tokens.deinit();
        self.on_did_change_model_decorations.deinit();
        self.on_did_change_view_focus.deinit();
        self.on_did_type.deinit();
        self.on_did_attempt_read_only_edit.deinit();
        if (self.unicode_storage) |arena| arena.deinit();
        if (self.mark_header_regex) |text| self.allocator.free(text);
        if (self.placeholder) |text| self.allocator.free(text);
        if (self.read_only_message) |text| self.allocator.free(text);
        self.on_did_change_read_only.deinit();
        self.on_did_change_configuration.deinit();
        self.on_did_change_view_zones.deinit();
        self.on_did_content_size_change.deinit();
        self.on_did_scroll_change.deinit();
        self.working_copy_dirty_listeners.deinit(self.allocator);
        self.working_copy_content_listeners.deinit(self.allocator);
        self.scroll_listeners.deinit(self.allocator);
        self.working_copy_save_listeners.deinit(self.allocator);
        self.shortcut_commands.deinit();
        self.on_did_change_dirty.deinit();
        self.on_did_layout_change.deinit();
        self.on_did_change_code_lens_provider.deinit();
        self.on_did_change_code_action_provider.deinit();
        if (self.supported_code_actions.len != 0) self.allocator.free(self.supported_code_actions);
        self.on_did_change_word_highlights.deinit();
        self.on_did_change_hover_state.deinit();
        self.on_did_change_text_focus.deinit();
        self.on_did_change_inline_message.deinit();
        self.on_did_change_parameter_hints.deinit();
        self.on_did_change_rename.deinit();
        self.on_did_change_markers_navigation.deinit();
        self.on_did_change_find_widget_visible.deinit();
        self.on_did_change_suggest_widget_visible.deinit();
        self.on_did_change_reference_search_visible.deinit();
        self.on_did_change_snippet_state.deinit();
        self.on_mouse_leave.deinit();
        self.on_did_mouse_event.deinit();
        self.on_did_key_down.deinit();
        self.on_did_change_quick_diff_context.deinit();
        self.last_content_changes.deinit(self.allocator);
    }

    fn detachModel(self: *Editor) void {
        self.range_flash.cancel();
        if (!self.hasModel()) return;
        // Unregister the shared-model listeners first: the model may outlive
        // this view while a split copy stays open.
        self.model.removeDidChangeLanguageListener(self.language_listener_id);
        self.view_model_registration.dispose();
        self.model.removeDidChangeContentListener(self.content_listener_id);
        self.model.removeDidChangeOptionsListener(self.options_listener_id);
        self.model.removeDidChangeDecorationsListener(self.decorations_listener_id);
        self.model.removeDidChangeInjectedTextListener(self.injected_text_listener_id);
        self.tokens_listener.dispose();
        if (self.will_dispose_listener) |listener| {
            self.model.unlistenWillDispose(listener);
            self.will_dispose_listener = null;
        }
        if (self.viewport_start) |*viewport_start| {
            viewport_start.dispose();
            self.viewport_start = null;
        }
        if (self.marker_decorations) |service| {
            if (self.marker_model_registered) {
                service.unregisterModel(self.model);
                self.marker_model_registered = false;
            }
        }
        self.stopTrackingCursorSelections();
        if (self.cursors) |*cursors| cursors.deinit();
        self.cursors = null;
        if (self.cursor_context) |context| self.allocator.destroy(context);
        self.cursor_context = null;
        self.model_adapter.deinit();

        if (self.cursor_event_view_selections.len > 0) self.allocator.free(self.cursor_event_view_selections);
        if (self.cursor_event_model_selections.len > 0) self.allocator.free(self.cursor_event_model_selections);
        self.cursor_event_view_selections = &.{};
        self.cursor_event_model_selections = &.{};
        self.view_event_dispatcher.deinit();
        self.view_layout.deinit();
        self.view_lines.deinit();
        if (self.attached_view) |view| {
            self.model.onBeforeDetached(view) catch {};
            self.allocator.destroy(view);
            self.attached_view = null;
        }
        for (self.last_content_changes.items) |change| self.allocator.free(change.text);
        self.last_content_changes.clearRetainingCapacity();
        self.document.removeView(self);
        self.model_attached = false;
        self.updateLanguageProviderContext();
        self.document.release();
        self.document = undefined;
        self.path = undefined;
        self.model = undefined;
        self.undo_redo = undefined;
        self.codec = undefined;
        self.language_service = undefined;
        self.language_config_service = undefined;
        self.cursor_config.languageConfigurationService = null;
        self.character_pair = null;
        self.cursor_config.auto_closing_pairs = &.{};
        self.cursor_config.blockCommentStartToken = null;
        self.line_number_map = null;
        self.gutter_glyph_width = 0;
        self.top_inset_rows = 0;
        self.status_len = 0;
        self.dirty_state = false;
        self.cursor_event_model_version = 0;
        self.cursor_event_source = null;
        self.cursor_event_reason = null;
        self.cursor_selection_source = .USER;
        self.prev_edit_operation_type = .Other;
        self.pending_selection_count = 0;
        self.undo_group_depth = 0;
        self.tokens_need_refresh = false;
        self.tokenized_viewport_start = 0;
        self.tokenized_viewport_end = 0;
        self.tokenized_viewport_version = 0;
        self.decoration_generation = 0;
        self.find_context = null;
        self.find_start_fn = null;
        self.search_highlight_sink = null;
        self.has_code_lens_provider = false;
        self.quick_diff_decoration_count = 0;
        self.dirty_diff_visible = false;
    }

    fn languageChangedCallback(e: ModelLanguageChangedEvent, editor: *Editor) !void {
        editor.refreshCursorOptions();
        editor.view_event_dispatcher.emitOutgoingEvent(.{ .ModelLanguageChanged = .{ .event = e } });
    }

    fn modelWillDisposeCallback(_: void, editor: *Editor) anyerror!void {
        if (!editor.hasModel()) return;
        editor.setModel(null) catch |err| {
            std.log.scoped(.editor).err("detaching disposed model failed: {s}", .{@errorName(err)});
        };
    }

    fn tokensChangedCallback(event: ModelTokensChangedEvent, editor: *Editor) !void {
        try view_model_impl.onModelTokensChanged(editor.model, editor.converter.interface(), &editor.view_event_dispatcher, event);
    }

    fn optionsChangedCallback(event: ModelOptionsChangedEvent, editor: *Editor) anyerror!void {
        if (try editor.view_lines.setTabSize(editor.model.getOptions().tabSize)) {
            editor.emitViewEvent(.{ .ViewFlushed = .{} });
            editor.emitViewEvent(.{ .ViewLineMappingChanged = .{} });
            editor.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
            try editor.resetCursorViewState();
            editor.view_layout.onFlushed(editor.view_lines.getViewLineCount());
        }
        editor.refreshCursorOptions();
        editor.view_event_dispatcher.emitOutgoingEvent(.{ .ModelOptionsChanged = .{ .event = event } });
    }

    fn contentChangedCallback(event: InternalModelContentChangeEvent, editor: *Editor) anyerror!void {
        try editor.onModelContentChanged(event);
    }

    fn decorationChangedCallback(event: @import("../../../common/textModelEvents.zig").ModelDecorationsChangedEvent, editor: *Editor) anyerror!void {
        editor.decoration_generation +%= 1;
        editor.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(event) });
        editor.view_event_dispatcher.emitOutgoingEvent(.{ .ModelDecorationsChanged = .{ .event = event } });
    }

    /// ViewModelImpl.onDidChangeContentOrInjectedText: only view projections
    /// change for an injection event. The text model/version and undo state
    /// are untouched; the view events precede the model decoration event.
    fn injectedTextChangedCallback(event: @import("../../../common/textModelEvents.zig").ModelInjectedTextChangedEvent, editor: *Editor) anyerror!void {
        _ = editor.view_event_dispatcher.beginEmitViewEvents();
        var emitting = true;
        defer if (emitting) editor.view_event_dispatcher.endEmitViewEvents();
        var mapping_changed = false;
        for (event.changes) |change| {
            const line = change.lineNumber;
            const old_count = editor.view_lines.getModelLineViewLineCount(line);
            const start = editor.view_lines.getViewLineNumber(line, 0);
            try editor.view_lines.replaceLine(line);
            const new_count = editor.view_lines.getModelLineViewLineCount(line);
            const changed = @min(old_count, new_count);
            if (changed > 0) editor.emitViewEvent(.{ .ViewLinesChanged = .{ .fromLineNumber = start, .count = changed } });
            if (new_count > old_count) {
                editor.emitViewEvent(.{ .ViewLinesInserted = .{ .fromLineNumber = start + old_count, .toLineNumber = start + new_count - 1 } });
                mapping_changed = true;
            } else if (new_count < old_count) {
                editor.emitViewEvent(.{ .ViewLinesDeleted = .{ .fromLineNumber = start + new_count, .toLineNumber = start + old_count - 1 } });
                mapping_changed = true;
            }
        }
        if (mapping_changed) {
            editor.emitViewEvent(.{ .ViewLineMappingChanged = .{} });
            editor.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
        }
        try editor.resetCursorViewState();
        editor.view_event_dispatcher.endEmitViewEvents();
        emitting = false;
        editor.onViewportStartContentChanged();
    }

    fn emitModelContentChangedEvents(self: *Editor) void {
        // Port of the conservative event set emitted by
        // `ViewModelImpl.onModelContentChanged` for content changes.
        const line_count = self.view_lines.getViewLineCount();
        self.emitViewEvent(.{ .ViewFlushed = .{} });
        self.emitViewEvent(.{ .ViewLineMappingChanged = .{} });
        self.emitViewEvent(.{ .ViewLinesChanged = .{
            .fromLineNumber = 1,
            .count = line_count,
        } });
        self.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
        var token_ranges = [_]view_events.ViewTokensChangedRange{.{
            .fromLineNumber = 1,
            .toLineNumber = line_count,
        }};
        self.emitViewEvent(.{ .ViewTokensChanged = .{ .ranges = &token_ranges } });
    }

    // TextModel calls each attached view directly before deferred public
    // events can merge changes with different post-edit line numbers.
    fn onDidChangeContentOrInjectedText(event: InternalModelContentChangeEvent, self: *Editor) !void {
        self.view_lines.applyRawChanges(&event.rawContentChangedEvent) catch {
            self.tokens_need_refresh = true;
            try self.view_lines.rebuildAll();
        };
    }

    fn onModelContentChanged(self: *Editor, event: InternalModelContentChangeEvent) anyerror!void {
        {
            const collector = self.view_event_dispatcher.beginEmitViewEvents();
            _ = collector;
            defer self.view_event_dispatcher.endEmitViewEvents();

            self.range_flash.cancel();
            if (event.rawContentChangedEvent.isUndoing or event.rawContentChangedEvent.isRedoing) {
                if (event.rawContentChangedEvent.resultingSelection) |selections| {
                    const count = @min(selections.len, self.pending_selection.len);
                    for (selections[0..count], 0..) |selection, i| self.pending_selection[i] = selection;
                    self.pending_selection_count = count;
                }
            }
            if (event.contentChangedEvent.changes.items.len > 0) {
                for (self.last_content_changes.items) |old| self.allocator.free(old.text);
                self.last_content_changes.clearRetainingCapacity();
                for (event.contentChangedEvent.changes.items) |change| {
                    const text = self.allocator.dupe(u8, change.text.items) catch continue;
                    self.last_content_changes.append(self.allocator, .{ .range = change.range, .text = text }) catch {
                        self.allocator.free(text);
                    };
                }
            }
            self.refreshDirtyState();
            self.emitModelContentChangedEvents();
        }

        // ViewModelImpl.emitContentChangeEvent: the public model content event
        // is queued before the cursor recovery event so listeners observe the
        // restored selection and receive content changes before selection
        // changes.
        {
            const collector = self.view_event_dispatcher.beginEmitViewEvents();
            _ = collector;
            defer self.view_event_dispatcher.endEmitViewEvents();

            const content_copy = try event.contentChangedEvent.clone(self.allocator);
            self.view_event_dispatcher.emitOutgoingEvent(.{ .ModelContentChanged = .{ .event = content_copy } });
            self.recoverCursorFromModel(event);
            self.onViewportStartContentChanged();
            for (self.working_copy_content_listeners.items) |listener| listener.callback(listener.context);
        }
    }

    /// Port of `CursorsController.onModelContentChanged`: recover the
    /// selection from markers for edits that did not originate in this editor.
    /// An initiating command publishes its computed cursor state instead.
    fn recoverCursorFromModel(self: *Editor, event: InternalModelContentChangeEvent) void {
        if (self.cursor_is_handling) return;
        const raw_change = event.rawContentChangedEvent;
        if (raw_change.isUndoing or raw_change.isRedoing) {
            // Async workspace preparation may deliver the undo result after
            // the original editor command returned. Like CursorsController,
            // the focused pane consumes the resulting selection on the event.
            const focused = if (self.code_editor_service) |service| editorBrowser.ICodeEditor.same(service.getFocusedCodeEditor(), self.interface()) else true;
            if (focused) if (raw_change.resultingSelection) |selections| {
                if (selections.len != 0) {
                    self.updateSelectionsWithReason(selections, if (raw_change.isUndoing) .Undo else .Redo) catch {};
                    self.ensureCursorVisible();
                    return;
                }
            };
        }
        var flushed = false;
        for (event.rawContentChangedEvent.changes.items) |change| {
            if (change == .flush) {
                flushed = true;
                break;
            }
        }
        if (flushed) {
            self.updateSelections(&[_]Selection{Selection.init(1, 1, 1, 1)}) catch {};
            return;
        }
        if (!self.cursor_tracking) return;
        const tracked = self.cursorsRef().readSelectionFromMarkers(self.allocator) catch return;
        defer self.allocator.free(tracked);
        self.updateSelections(tracked) catch {};
    }

    /// Transfers ownership of the queued change batch to the caller. Each
    /// `LastContentChange.text` and the returned slice must be freed by it.
    pub fn takeContentChanges(self: *Editor, allocator: Allocator) ![]LastContentChange {
        const result = try allocator.alloc(LastContentChange, self.last_content_changes.items.len);
        for (self.last_content_changes.items, 0..) |change, index| result[index] = change;
        self.last_content_changes.clearRetainingCapacity();
        return result;
    }

    /// Recomputes the dirty bit and emits the change event when it flips.
    /// Called after content changes and saves.
    pub fn refreshDirtyState(self: *Editor) void {
        const dirty = self.isDirty();
        if (dirty == self.dirty_state) return;
        self.dirty_state = dirty;
        self.on_did_change_dirty.fire({}) catch {};
        for (self.working_copy_dirty_listeners.items) |listener| listener.callback(listener.context);
    }

    fn cursorsRef(self: *Editor) *CursorCollection {
        return &self.cursors.?;
    }

    /// Enables model-backed selection markers for a shared document. Used when
    /// a split creates the second view of this model.
    pub fn startTrackingCursorSelections(self: *Editor) void {
        if (self.cursor_tracking) return;
        self.cursor_tracking = true;
        if (self.cursors) |*cursors| cursors.startTrackingSelections();
    }

    pub fn stopTrackingCursorSelections(self: *Editor) void {
        if (!self.cursor_tracking) return;
        self.cursor_tracking = false;
        if (self.cursors) |*cursors| cursors.stopTrackingSelections();
    }

    pub fn horizontalScrollbarHeight(self: *const Editor) usize {
        return if (self.hasModel()) self.view_layout.horizontal_scrollbar_height else 0;
    }

    pub fn textHeight(self: *const Editor) usize {
        return @max(1, self.scrollableAreaHeight() -| self.horizontalScrollbarHeight());
    }

    pub fn scrollableAreaHeight(self: *const Editor) usize {
        const reserved: usize = if (self.status_row) 1 else 0;
        return @max(@as(usize, 1), self.screen_height -| reserved -| self.top_inset_rows);
    }

    /// Native editor-pane header space outside the scrollable content.
    pub fn setTopInset(self: *Editor, rows: usize) void {
        const clamped = @min(rows, self.screen_height -| 1);
        if (clamped == self.top_inset_rows) return;
        self.top_inset_rows = clamped;
        self.refreshLayoutPreservingViewport() catch {};
    }

    /// Enables or disables the editor's own fallback status row. Workbench
    /// panes disable it because the status bar is a workbench part.
    pub fn setStatusRow(self: *Editor, visible: bool) void {
        if (self.status_row == visible) return;
        self.status_row = visible;
        if (!self.hasModel()) return;
        self.refreshLayoutPreservingViewport() catch {};
    }

    pub fn viewLineCount(self: *Editor) usize {
        return self.view_lines.getViewLineCount();
    }

    pub fn tabSize(self: *const Editor) usize {
        return self.cursor_config.tabSize;
    }

    pub fn indentSize(self: *const Editor) usize {
        return self.cursor_config.indentSize;
    }

    /// The first line at or after the viewport's vertical offset. A view
    /// zone can occupy cells before it, so this is not a scroll coordinate.
    pub fn topViewLine(self: *const Editor) usize {
        return @constCast(&self.view_layout).getLineNumberAtVerticalOffset(self.view_layout.getCurrentScrollTop());
    }

    pub fn scrollTop(self: *const Editor) usize {
        return @intFromFloat(self.view_layout.getCurrentScrollTop());
    }

    pub fn setScrollTop(self: *Editor, offset: usize) bool {
        const previous = self.scrollTop();
        self.view_layout.setScrollPositionNow(.{ .scrollTop = @floatFromInt(offset) });
        return previous != self.scrollTop();
    }

    /// Cell position of the line's content relative to the viewport, or
    /// null if it is not visible. View zones take up rows but have no line.
    pub fn visibleRowOfViewLine(self: *const Editor, line: usize) ?usize {
        if (line == 0 or line > self.view_layout.getLineCount()) return null;
        const offset = @constCast(&self.view_layout).getVerticalOffsetForLineNumber(line, false);
        const row = offset - self.view_layout.getCurrentScrollTop();
        if (row < 0 or row >= @as(f64, @floatFromInt(self.textHeight()))) return null;
        return @intFromFloat(row);
    }

    pub fn viewLineAtViewportRow(self: *const Editor, row: usize) ?usize {
        return @constCast(&self.view_layout).viewLineAtViewportRow(row);
    }

    /// The vertical scroll state (upstream `IViewModel.viewLayout`).
    pub fn viewLayout(self: *Editor) *ViewLayout {
        return &self.view_layout;
    }

    pub fn viewLayoutConst(self: *const Editor) *const ViewLayout {
        return &self.view_layout;
    }

    pub fn gutterWidth(self: *const Editor) usize {
        return self.gutter_width;
    }

    /// Width of the glyph-margin column (0 or 1 in the terminal).
    pub fn gutterGlyphWidth(self: *const Editor) usize {
        return self.gutter_glyph_width;
    }

    /// Reserves or releases the single terminal glyph-margin cell.
    pub fn setGlyphMarginWidth(self: *Editor, width: usize) void {
        const clamped = @min(width, 3);
        if (self.gutter_glyph_width == clamped) return;
        self.gutter_glyph_width = clamped;
        self.refreshLayoutPreservingViewport() catch {};
    }

    /// Width of the line-number column.
    pub fn gutterNumberWidth(self: *const Editor) usize {
        return self.gutter_number_width;
    }

    /// Width of the folding-control column (0 or 1).
    pub fn gutterFoldWidth(self: *const Editor) usize {
        return self.gutter_fold_width;
    }

    pub fn hasFoldControl(self: *const Editor) bool {
        return self.gutter_fold_width > 0;
    }

    /// Applies `editor.lineNumbers`, `editor.lineNumbersMinChars` and the
    /// folding options to the gutter layout.
    pub fn setGutterOptions(
        self: *Editor,
        line_numbers: bool,
        line_numbers_min_chars: usize,
        folding_enabled: bool,
    ) void {
        const effective_folding = self.folding_override orelse folding_enabled;
        const min_chars = @max(line_numbers_min_chars, 1);
        if (self.gutter_line_numbers == line_numbers and
            self.gutter_line_numbers_min_chars == min_chars and
            self.gutter_folding == effective_folding)
        {
            return;
        }
        self.gutter_line_numbers = line_numbers;
        self.gutter_line_numbers_min_chars = min_chars;
        self.gutter_folding = effective_folding;
        if (!self.hasModel()) return;
        self.refreshLayoutPreservingViewport() catch {};
    }

    /// Extension API `TextEditor.options.lineNumbers` supports the on/off
    /// forms through the terminal gutter. Relative and interval numbering are
    /// not representable here and are rejected by the API adapter.
    pub fn setLineNumbersVisible(self: *Editor, visible: bool) void {
        self.setGutterOptions(visible, self.gutter_line_numbers_min_chars, self.gutter_folding);
    }

    pub fn setFoldingOptions(self: *Editor, use_syntax: bool, maximum_regions: usize, fold_imports_by_default: bool) void {
        if (self.folding_controls) |c| c.configure(c.context, use_syntax, maximum_regions, fold_imports_by_default);
    }

    /// Diff sub-editors disable the ordinary folding contribution; their
    /// hidden areas are owned by HideUnchangedRegionsFeature instead.
    pub fn disableFolding(self: *Editor) void {
        self.folding_override = false;
        if (self.folding_controls) |c| c.disable(c.context);
        self.setGutterOptions(self.gutter_line_numbers, self.gutter_line_numbers_min_chars, false);
    }

    /// Extra gutter cells reserved for the quick-diff marker column.
    pub fn lineDecorationsWidth(self: *const Editor) usize {
        return self.line_decorations_width;
    }

    /// Enables the quick-diff marker cell after the fold cell. The terminal
    /// maps the upstream `scm.diffDecorationsGutterWidth` to one cell.
    pub fn setLineDecorationsWidth(self: *Editor, width: usize) void {
        const clamped = @min(width, 3);
        if (clamped == self.line_decorations_width) return;
        self.line_decorations_width = clamped;
        if (!self.hasModel()) return;
        self.refreshLayoutPreservingViewport() catch {};
    }

    /// Column of the folding control cell in the gutter.
    pub fn foldCellColumn(self: *const Editor) usize {
        return self.gutter_glyph_width + self.gutter_number_width;
    }

    /// Column of the quick-diff marker cell in the gutter.
    pub fn quickDiffCellColumn(self: *const Editor) usize {
        if (self.line_decorations_width == 0) return 0;
        return self.gutter_glyph_width + self.gutter_number_width + self.gutter_fold_width;
    }

    /// Sets the borrowed display line-number map used by diff snapshot editors.
    pub fn setLineNumberMap(self: *Editor, map: ?[]const ?usize) void {
        self.line_number_map = map;
    }

    pub fn clearLineNumberMap(self: *Editor) void {
        self.line_number_map = null;
    }

    /// The number rendered in the gutter for a view line: the snapshot map
    /// value when one is set, otherwise the model line. `null` means a filler
    /// row with a blank number.
    pub fn displayLineNumber(self: *Editor, view_line: usize) ?usize {
        if (view_line == 0) return null;
        if (view_line > self.viewLineCount()) return null;
        const model_line = self.modelLineNumber(view_line);
        if (self.line_number_map) |map| {
            if (model_line == 0 or model_line > map.len) return null;
            return map[model_line - 1];
        }
        return model_line;
    }

    /// Native registration of a view-bound adapter. Widget-level contributions
    /// use registerOwnedContribution and survive setModel.
    pub fn registerContribution(self: *Editor, comptime Contribution: type, value: *Contribution) !void {
        try self.contributions.register(self.allocator, Contribution, value, .none);
    }

    pub fn registerOwnedContribution(self: *Editor, comptime Contribution: type, value: *Contribution, comptime dispose: fn (*Contribution) void) !void {
        const Disposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
        try self.contributions.register(self.allocator, Contribution, value, Disposable.from(Contribution, value, dispose));
    }

    pub fn changeDecorations(
        self: *Editor,
        comptime T: type,
        context: anytype,
        comptime callback: fn (*ModelDecorationsChangeAccessor, @TypeOf(context)) anyerror!T,
    ) !?T {
        const model = self.getModel() orelse return null;
        return try model.changeDecorations(T, context, callback, @intFromPtr(self));
    }

    pub fn createDecorationsCollection(self: *Editor) EditorDecorationsCollection {
        return .{ .editor = self };
    }

    pub fn getContribution(self: *Editor, comptime Contribution: type) ?*Contribution {
        return self.contributions.get(Contribution);
    }

    pub fn getInstantiatedContribution(self: *const Editor, comptime Contribution: type) ?*Contribution {
        return self.contributions.getInstantiated(Contribution);
    }

    pub fn registerEditorContribution(self: *Editor, comptime T: type, phase: @import("../../editorExtensions.zig").EditorContributionInstantiation) !void {
        try self.contributions.registerFactory(self.allocator, .{ .id = T.ID, .instantiation = phase, .context = self, .instantiate = struct {
            fn instantiate(context: *anyopaque) !void {
                const editor = editorOf(context);
                const value = try T.create(editor);
                errdefer value.dispose();
                try editor.registerOwnedContribution(T, value, T.dispose);
            }
        }.instantiate });
    }

    pub fn attachContributionWindow(self: *Editor, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
        self.contributions.attachWindow(window);
        self.contributions.onAfterModelAttached();
    }

    pub fn bindViewUserInputEvents(self: *Editor, events: *view_input.ViewUserInputEvents) void {
        events.onKeyDown = .{ .context = self, .call = onKeyDown };
        events.onMouseLeave = .{ .context = self, .call = onMouseLeave };
    }

    fn onKeyDown(context: *anyopaque, event: *input.KeyEvent) void {
        const self: *Editor = @ptrCast(@alignCast(context));
        self.onBeforeInteractionEvent();
        self.on_did_key_down.fire(event) catch {};
    }

    fn onMouseLeave(context: *anyopaque, event: view_input.IEditorMouseEvent) void {
        const self: *Editor = @ptrCast(@alignCast(context));
        self.onBeforeInteractionEvent();
        self.on_mouse_leave.fire(event) catch {};
    }

    pub fn onBeforeInteractionEvent(self: *Editor) void {
        self.contributions.onBeforeInteractionEvent();
    }

    pub fn unregisterContribution(self: *Editor, comptime Contribution: type, value: *Contribution) void {
        self.contributions.unregister(Contribution, value);
    }

    pub fn getTabFocusMode(self: *const Editor) bool {
        return self.tab_focus_mode_configured or (if (self.tab_focus) |mode| mode.getTabFocusMode() else false);
    }

    pub fn setQuickDiffDecorationCount(self: *Editor, count: usize) void {
        if (self.quick_diff_decoration_count == count) return;
        self.quick_diff_decoration_count = count;
        self.on_did_change_quick_diff_context.fire({}) catch {};
    }

    pub fn setDirtyDiffVisible(self: *Editor, visible: bool) void {
        if (self.dirty_diff_visible == visible) return;
        self.dirty_diff_visible = visible;
        self.on_did_change_quick_diff_context.fire({}) catch {};
    }

    pub fn setViewFocus(self: *Editor, focused: bool) void {
        if (self.view_focus == focused) return;
        self.view_focus = focused;
        self.on_did_change_view_focus.fire(focused) catch {};
    }

    /// Port of `CodeEditorWidget.onVisible`: after a visibility transition,
    /// reconcile the view's focus state with actual terminal focus.
    pub fn onVisible(self: *Editor) void {
        self.visible = true;
        self.refreshViewFocusState();
    }

    /// Port of `CodeEditorWidget.onHide`.
    pub fn onHide(self: *Editor) void {
        self.visible = false;
        self.refreshViewFocusState();
    }

    fn refreshViewFocusState(self: *Editor) void {
        if (!self.hasModel()) return;
        const context = self.view_focus_refresh_context orelse return;
        const refresh = self.view_focus_refresh orelse return;
        refresh(context);
    }

    pub fn isVisible(self: *const Editor) bool {
        return self.visible;
    }

    /// Port of upstream `ViewModelImpl.setViewport`: only the start line is
    /// used; `endLineNumber` and `centeredLineNumber` are part of the
    /// `IViewModel` hint contract.
    pub fn setViewportHint(self: *Editor, start_line: usize, end_line: usize, centered_line: usize) void {
        _ = end_line;
        _ = centered_line;
        const viewport_start = &(self.viewport_start orelse return);
        viewport_start.update(
            self.converter.interface(),
            self.view_lines.getLineMinColumn(start_line),
            self.view_layout.interface(),
            start_line,
        );
    }

    /// CodeEditorWidget.hasTextFocus. The mounted view publishes text focus
    /// through setViewFocus, including blur when the editor is hidden.
    pub fn hasTextFocus(self: *const Editor) bool {
        return self.hasModel() and self.hasViewFocus();
    }

    pub fn hasViewFocus(self: *const Editor) bool {
        return self.view_focus;
    }

    pub fn setHoverState(self: *Editor, visible: bool, focused: bool) void {
        if (self.hover_visible == visible and self.hover_focused == focused) return;
        self.hover_visible = visible;
        self.hover_focused = focused;
        self.on_did_change_hover_state.fire({}) catch {};
    }

    pub fn setRenameState(self: *Editor, available: bool, visible: bool, preview: bool) void {
        if (self.rename_available == available and self.rename_input_visible == visible and self.rename_preview == preview) return;
        self.rename_available = available;
        self.rename_input_visible = visible;
        self.rename_preview = preview;
        self.on_did_change_rename.fire({}) catch {};
    }

    pub fn setParameterHintsState(self: *Editor, visible: bool, multiple: bool) void {
        if (self.parameter_hints_visible == visible and self.parameter_hints_multiple == multiple) return;
        self.parameter_hints_visible = visible;
        self.parameter_hints_multiple = multiple;
        self.on_did_change_parameter_hints.fire({}) catch {};
    }

    pub fn setInlineMessageVisible(self: *Editor, visible: bool) void {
        if (self.inline_message_visible == visible) return;
        self.inline_message_visible = visible;
        self.on_did_change_inline_message.fire(visible) catch {};
    }

    pub fn setSnippetState(self: *Editor, state: SnippetState) void {
        if (std.meta.eql(self.snippet_state, state)) return;
        self.snippet_state = state;
        self.on_did_change_snippet_state.fire(state) catch {};
    }

    pub fn setReferenceSearchVisible(self: *Editor, visible: bool) void {
        if (self.reference_search_visible == visible) return;
        self.reference_search_visible = visible;
        self.on_did_change_reference_search_visible.fire(visible) catch {};
    }

    pub fn setFindWidgetVisible(self: *Editor, visible: bool) void {
        if (self.find_widget_visible == visible) return;
        self.find_widget_visible = visible;
        self.on_did_change_find_widget_visible.fire(visible) catch {};
    }

    pub fn setSuggestWidgetVisible(self: *Editor, visible: bool) void {
        if (self.suggest_widget_visible == visible) return;
        self.suggest_widget_visible = visible;
        self.on_did_change_suggest_widget_visible.fire(visible) catch {};
    }

    pub fn setMarkersNavigationVisible(self: *Editor, visible: bool) void {
        if (self.markers_navigation_visible == visible) return;
        self.markers_navigation_visible = visible;
        self.on_did_change_markers_navigation.fire(visible) catch {};
    }

    pub fn setHasWordHighlights(self: *Editor, has_highlights: bool) void {
        if (self.has_word_highlights == has_highlights) return;
        self.has_word_highlights = has_highlights;
        self.on_did_change_word_highlights.fire(has_highlights) catch {};
    }

    fn onLanguageProviderChanged(_: usize, self: *Editor) !void {
        self.updateLanguageProviderContext();
    }

    fn detachLanguageProviderRegistries(self: *Editor) void {
        if (self.language_features) |features| if (self.code_action_registry_listener) |id| features.code_action_provider.on_did_change.unlisten(id);
        self.code_action_registry_listener = null;
        if (self.language_features) |features| if (self.rename_registry_listener) |id| features.rename_provider.on_did_change.unlisten(id);
        self.rename_registry_listener = null;
        if (self.language_features) |features| if (self.signature_help_registry_listener) |id| features.signature_help_provider.on_did_change.unlisten(id);
        self.signature_help_registry_listener = null;
    }

    fn updateLanguageProviderContext(self: *Editor) void {
        const rename_available = if (self.language_features) |features| if (self.getModel()) |model| features.rename_provider.has(model) else false else false;
        self.setRenameState(rename_available, self.rename_input_visible, self.rename_preview);
        const signature_help_available = if (self.language_features) |features| if (self.getModel()) |model| features.signature_help_provider.has(model) else false else false;
        if (self.parameter_hints_available != signature_help_available) {
            self.parameter_hints_available = signature_help_available;
            self.on_did_change_parameter_hints.fire({}) catch {};
        }
        const has_provider = if (self.language_features) |features| if (self.getModel()) |model| features.code_action_provider.has(model) else false else false;
        if (self.has_code_action_provider == has_provider) return;
        self.has_code_action_provider = has_provider;
        self.on_did_change_code_action_provider.fire({}) catch {};
    }

    pub fn setSupportedCodeActions(self: *Editor, kinds: []const u8) void {
        if (std.mem.eql(u8, self.supported_code_actions, kinds)) return;
        const owned = if (kinds.len > 0) self.allocator.dupe(u8, kinds) catch return else "";
        if (self.supported_code_actions.len > 0) self.allocator.free(self.supported_code_actions);
        self.supported_code_actions = owned;
        self.on_did_change_code_action_provider.fire({}) catch {};
    }

    pub fn setHasCodeLensProvider(self: *Editor, has_provider: bool) void {
        if (self.has_code_lens_provider == has_provider) return;
        self.has_code_lens_provider = has_provider;
        self.on_did_change_code_lens_provider.fire(has_provider) catch {};
    }

    pub fn updateOption(self: *Editor, comptime key: EditorOption, value: if (key == .placeholder or key == .readOnlyMessage) ?[]const u8 else @import("../../../common/config/editorOptions.zig").OptionValueType(key)) !void {
        if (comptime key == .placeholder or key == .readOnlyMessage) {
            const dest = if (key == .placeholder) &self.placeholder else &self.read_only_message;
            const new = if (value) |text| try self.allocator.dupe(u8, text) else null;
            if (dest.*) |old| self.allocator.free(old);
            dest.* = new;
        } else {
            if (self.contribution_options.get(key) == value) return;
            self.contribution_options.set(key, value);
        }
        var changed: terminal_editor_config.ChangeSet = @splat(false);
        changed[@backingInt(key)] = true;
        try self.on_did_change_configuration.fire(ConfigurationChangedEvent.init(&changed));
    }

    fn readOnlyEdit(self: *Editor) error{ReadOnly} {
        self.onBeforeInteractionEvent();
        self.on_did_attempt_read_only_edit.fire({}) catch {};
        return error.ReadOnly;
    }

    pub fn setReadOnly(self: *Editor, read_only: bool) void {
        if (self.read_only == read_only) return;
        self.read_only = read_only;
        self.on_did_change_read_only.fire(read_only) catch {};
    }

    pub fn isReadOnly(self: *const Editor) bool {
        return self.read_only;
    }

    /// Width of the visible text columns after the gutter and the view's
    /// scrollbar/overview-ruler columns.
    pub fn textAreaWidth(self: *const Editor) usize {
        return @max(
            @as(usize, 1),
            self.screen_width -| self.gutter_width -| self.scrollbar_width,
        );
    }

    /// First terminal column after the text area.
    pub fn textAreaRight(self: *const Editor) usize {
        return @min(self.screen_width, self.gutter_width + self.textAreaWidth());
    }

    /// Scrollable height in view lines. This port has no
    /// `scrollBeyondLastLine`, so the viewport and the content never require
    /// more than the line count, but a short document still reports its
    /// viewport height.
    pub fn scrollHeight(self: *Editor) usize {
        return @intFromFloat(self.view_layout.getScrollHeight());
    }

    pub fn viewLineData(self: *Editor, view_line: usize) !ViewLineData {
        return self.view_lines.getViewLineData(view_line);
    }

    pub fn modelLineNumber(self: *Editor, view_line: usize) usize {
        return self.view_lines.getModelLineNumber(view_line);
    }

    pub fn outputLineIndex(self: *Editor, view_line: usize) usize {
        return self.view_lines.getOutputLineIndex(view_line);
    }

    pub fn viewCursorPosition(self: *Editor) Position {
        return self.cursorsRef().getPrimaryCursor().viewState.position;
    }

    pub fn modelCursorPosition(self: *Editor) Position {
        return self.cursorsRef().getPrimaryCursor().modelState.position;
    }

    pub fn viewSelection(self: *Editor) Selection {
        return self.cursorsRef().getPrimaryCursor().viewState.selection;
    }

    pub fn modelSelection(self: *Editor) Selection {
        return self.cursorsRef().getPrimaryCursor().modelState.selection;
    }

    pub fn isDirty(self: *Editor) bool {
        return self.document.isDirty();
    }

    pub fn clockIo(self: *const Editor) Io {
        return if (self.window_queue) |window| window.io else self.io;
    }

    pub fn attachWindow(self: *Editor, window: *window_dispatch.Queue) void {
        if (self.window_queue == window) return;
        self.cancelFormat();
        self.window_queue = window;
        self.on_did_change_window.fire(window) catch {};
        if (self.hasModel()) {
            self.model.window_io = window.io;
            self.model.tokenization().tokens.attachWindow(window);
        }
    }

    pub fn setTextEditorSelectionSource(self: *Editor, source: TextEditorSelectionSource) void {
        self.cursor_selection_source = source;
    }

    pub fn addViewEventHandler(self: *Editor, handler: *ViewEventHandler) void {
        self.view_event_dispatcher.addViewEventHandler(handler);
    }

    pub fn removeViewEventHandler(self: *Editor, handler: *ViewEventHandler) void {
        self.view_event_dispatcher.removeViewEventHandler(handler);
    }

    pub fn emitViewEvent(self: *Editor, event: view_events.ViewEvent) void {
        // Vertical layout state follows the line-count changes, exactly like
        // upstream `ViewLayout.onFlushed/onLinesInserted/onLinesDeleted`.
        switch (event) {
            .ViewFlushed => self.view_layout.onFlushed(self.view_lines.getViewLineCount()),
            .ViewLinesInserted => |e| self.view_layout.onLinesInserted(e.fromLineNumber, e.toLineNumber),
            .ViewLinesDeleted => |e| self.view_layout.onLinesDeleted(e.fromLineNumber, e.toLineNumber),
            else => {},
        }
        self.view_event_dispatcher.emitSingleViewEvent(event);
        if (event == .ViewFocusChanged) self.on_did_change_text_focus.fire(event.ViewFocusChanged.isFocused) catch {};
    }

    /// Terminal implementation of ViewModel.changeWhitespace. Consumers see
    /// the updated layout before the matching view and outgoing zone events.
    pub fn changeWhitespace(
        self: *Editor,
        context: anytype,
        comptime callback: fn (@TypeOf(context), @import("../../../common/viewModel.zig").IWhitespaceChangeAccessor) anyerror!void,
    ) !void {
        if (try self.view_layout.changeWhitespace(context, callback)) {
            self.emitViewEvent(.{ .ViewZonesChanged = .{} });
            self.view_event_dispatcher.emitOutgoingEvent(.{ .ViewZonesChanged = .{} });
        }
    }

    // CodeEditorWidget forwards outgoing events after the view has finished
    // handling the batch. Internal view invalidations are not public events.
    fn onViewModelEvent(event: OutgoingViewModelEvent, editor: *Editor) !void {
        switch (event) {
            .ViewZonesChanged => try editor.on_did_change_view_zones.fire({}),
            .ContentSizeChanged => |change| try editor.on_did_content_size_change.fire(change),
            .ScrollChanged => |change| try editor.on_did_scroll_change.fire(.{
                .scrollTop = change.scroll_top,
                .scrollLeft = change.scroll_left,
                .scrollWidth = change.scroll_width,
                .scrollHeight = change.scroll_height,
                .scrollTopChanged = change.scroll_top_changed,
                .scrollLeftChanged = change.scroll_left_changed,
                .scrollWidthChanged = change.scroll_width_changed,
                .scrollHeightChanged = change.scroll_height_changed,
            }),
            .CursorStateChanged => |change| try editor.fireCursorStateChangedFromOutgoing(change),
            .ModelDecorationsChanged => |change| try editor.on_did_change_model_decorations.fire(change.event),
            .ModelLanguageChanged => |change| try editor.on_did_change_model_language.fire(change.event),
            .ModelContentChanged => |change| try editor.on_did_change_model_content.fire(change.event),
            .ModelOptionsChanged => |change| try editor.on_did_change_model_options.fire(change.event),
            .ModelTokensChanged => |change| try editor.on_did_change_model_tokens.fire(change.event),
            else => {},
        }
    }

    fn onContentSizeChanged(event: ContentSizeChangedEvent, editor: *Editor) anyerror!void {
        editor.view_event_dispatcher.emitOutgoingEvent(.{ .ContentSizeChanged = event });
    }

    fn onViewLayoutScroll(event: scrollable_mod.ScrollEvent, editor: *Editor) anyerror!void {
        editor.cursor_config.pageSize = editor.textHeight();
        if (event.scrollTopChanged) {
            if (editor.viewport_start) |*viewport_start| viewport_start.invalidate();
        }
        editor.emitViewEvent(.{ .ViewScrollChanged = view_events.ViewScrollChangedEvent.init(event) });
        editor.view_event_dispatcher.emitOutgoingEvent(.{ .ScrollChanged = ScrollChangedEvent.init(
            event.oldScrollWidth,
            event.oldScrollLeft,
            event.oldScrollHeight,
            event.oldScrollTop,
            event.scrollWidth,
            event.scrollLeft,
            event.scrollHeight,
            event.scrollTop,
        ) });
        for (editor.scroll_listeners.items) |listener| listener.callback(listener.context);
    }

    pub fn refreshFoldingIfDirty(self: *Editor) void {
        if (self.folding_controls) |c| c.refresh(c.context);
    }

    pub fn foldStateAtModelLine(self: *Editor, line: usize) FoldIcon {
        const c = self.folding_controls orelse return .none;
        return c.state(c.context, line);
    }

    /// Port of `ICodeEditor.setHiddenAreas`. Folding remains the normal writer
    /// of hidden ranges; this entry point exists for callers/tests that hide
    /// model lines directly.
    pub fn setHiddenAreas(self: *Editor, ranges: []const Range) !void {
        const stable_viewport = self.captureStableViewport();
        const top_model_line = self.modelLineNumber(self.topViewLine());
        const changed = try self.view_lines.setHiddenAreas(ranges);
        if (!changed) return;
        self.emitViewEvent(.{ .ViewFlushed = .{} });
        self.emitViewEvent(.{ .ViewLineMappingChanged = .{} });
        self.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
        try self.resetCursorViewState();
        if (stable_viewport.viewport_start_model_position) |start_position| {
            var first_model_line_is_hidden = false;
            for (ranges) |range| {
                if (range.startLineNumber <= start_position.lineNumber and start_position.lineNumber <= range.endLineNumber) {
                    first_model_line_is_hidden = true;
                    break;
                }
            }
            if (!first_model_line_is_hidden) {
                stable_viewport.recoverViewportStart(self.converter.interface(), &self.view_layout);
            } else {
                // Terminal adaptation: the hidden anchor has no view line to
                // recover to, so keep the previous top-line remap contract.
                const top_position = self.viewPositionOfModelPosition(Position.init(top_model_line, 1));
                _ = self.setTopViewLine(top_position.lineNumber);
            }
        } else {
            const top_position = self.viewPositionOfModelPosition(Position.init(top_model_line, 1));
            _ = self.setTopViewLine(top_position.lineNumber);
        }
    }

    /// Hidden model lines still have content, but no view row. View parts that
    /// translate a model line (such as indentation guides) must skip them: the
    /// converter maps a hidden line to the preceding visible line, which would
    /// paint the hidden line's guides over that line's text.
    pub fn isModelLineVisible(self: *Editor, line: usize) bool {
        return self.view_lines.isModelLineVisible(line);
    }

    pub fn toggleFoldAtViewLine(self: *Editor, view_line: usize) !bool {
        const c = self.folding_controls orelse return false;
        return c.toggle(c.context, view_line);
    }

    pub fn languageId(self: *Editor) []const u8 {
        return self.model.getLanguageId();
    }

    pub fn applyFileAssociations(self: *Editor, associations: []const languagesAssociations.ILanguageAssociation) !void {
        try self.document.applyFileAssociations(associations);
    }

    /// Switches the active language and refreshes every view of the shared
    /// document. Mirrors the model-language branch of the browser status item:
    /// the model language changes once, then each editor pane updates its
    /// cursor/auto-closing/folding view state.
    pub fn setLanguage(self: *Editor, language_id: []const u8) !void {
        try self.document.setLanguage(language_id);
    }

    fn applyLanguageState(self: *Editor, language_id: []const u8) !void {
        self.refreshAutoIndent();
        try self.configureCharacterPairs(language_id);
    }

    fn configureCharacterPairs(self: *Editor, language_id: []const u8) !void {
        const defaults: CursorConfiguration = .{ .tabSize = 4, .indentSize = 4, .insertSpaces = true, .pageSize = 1 };
        self.cursor_config.auto_closing_pairs = &.{};
        self.cursor_config.auto_close_before_quotes = defaults.auto_close_before_quotes;
        self.cursor_config.auto_close_before_brackets = defaults.auto_close_before_brackets;
        self.cursor_config.blockCommentStartToken = null;
        self.character_pair = null;
        const config = self.language_service.getLanguageConfiguration(language_id) orelse return;
        self.character_pair = try CharacterPairSupport.init(config);
        const support = &self.character_pair.?;
        self.cursor_config.auto_closing_pairs = support.getAutoClosingPairs();
        self.cursor_config.auto_close_before_quotes = support.getAutoCloseBeforeSet(true);
        self.cursor_config.auto_close_before_brackets = support.getAutoCloseBeforeSet(false);
        if (config.comments) |comments| {
            if (comments.blockComment) |block| self.cursor_config.blockCommentStartToken = block[0];
        }
    }

    /// Workbench encoding identity for the document. Upstream reads it from
    /// the text-file service (`getEncoding`); the workbench file lifecycle
    /// resolves it while loading and saves with it.
    pub fn getEncoding(self: *const Editor) []const u8 {
        return self.document.encodingName();
    }

    pub fn setEncoding(self: *Editor, encoding_name: []const u8) void {
        self.document.setEncoding(encoding_name);
    }

    pub fn message(self: *Editor) []const u8 {
        return self.status[0..self.status_len];
    }

    pub fn setMessage(self: *Editor, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.status, fmt, args) catch self.status[0..0];
        self.status_len = written.len;
    }

    pub fn clearMessage(self: *Editor) void {
        self.status_len = 0;
    }

    /// Applies completed async worker deltas without advancing the fallback
    /// tokenizer.
    pub fn drainBackgroundTokenization(self: *Editor) bool {
        return self.model.drainBackgroundTokenization();
    }

    /// Advances the ported default background tokenizer by one ~1 ms chunk.
    /// Returns true when tokens changed and the view should repaint.
    pub fn pollBackgroundTokenization(self: *Editor) bool {
        return self.model.pollBackgroundTokenization();
    }

    pub fn backgroundTokenizationPending(self: *Editor) bool {
        return self.model.backgroundTokenizationPending();
    }

    /// Forces the visible-range tokenization after the first paint. Returns
    /// true when a repaint with syntax colors is needed.
    fn ensureLinesTokenized(self: *Editor, selections: []const Selection) void {
        for (selections) |selection| {
            const line = selection.getStartPosition().lineNumber;
            if (!self.model.hasAccurateTokensForLine(line)) {
                self.model.forceTokenization(line);
            }
        }
    }

    pub fn ensureTokensVisible(self: *Editor) void {
        const line_count = self.model.getLineCount();
        if (self.view_lines.isStale(line_count)) {
            // A failed or interrupted undo/redo can leave the wrapping model
            // out of step with the text model. Rebuild before asking for
            // tokens so an out-of-range line never reaches forceTokenization.
            self.view_lines.rebuildAll() catch return;
            self.resetCursorViewState() catch {};
            self.ensureCursorVisible();
        }

        const count = self.view_lines.getViewLineCount();
        if (count == 0) return;
        const last = @min(self.visibleViewRange().endLineNumber -| 1, count);
        const model_line = @min(self.view_lines.getModelLineNumber(last), line_count);
        if (self.tokens_need_refresh) {
            const first_model_line = self.view_lines.getModelLineNumber(self.topViewLine());
            self.model.tokenization().forceRefreshRange(first_model_line, model_line);
            self.tokens_need_refresh = false;
            self.tokenized_viewport_start = first_model_line;
            self.tokenized_viewport_end = model_line;
            self.tokenized_viewport_version = self.model.getVersionId();
            return;
        }
        // Tokenize only the viewport. An edit or a short scroll walks
        // sequentially from the first invalid line (cheap and exact); a jump
        // tokenizes the visible range from a guessed start state instead of
        // every line in between. The content version makes an edit inside the
        // forced interval re-tokenize, while the prefix gap a jump leaves
        // behind does not force the viewport on every later frame.
        const version = self.model.getVersionId();
        const first_model_line = self.view_lines.getModelLineNumber(self.topViewLine());
        const same_version = self.tokenized_viewport_version == version;
        const height = self.textHeight();

        if (same_version and
            self.tokenized_viewport_start > 0 and
            model_line >= self.tokenized_viewport_start and
            model_line <= self.tokenized_viewport_end)
        {
            return;
        }

        if (same_version and
            self.tokenized_viewport_end > 0 and
            model_line > self.tokenized_viewport_end and
            first_model_line <= self.tokenized_viewport_end + 1 + height)
        {
            // Continue the forced range instead of re-tokenizing the overlap.
            self.model.tokenization().forceTokenizeRange(self.tokenized_viewport_end + 1, model_line);
        } else if (!self.model.hasAccurateTokensForLine(model_line) and blk: {
            const first_invalid = self.model.tokenization().firstInvalidTokenLine() orelse break :blk false;
            break :blk first_invalid + height >= first_model_line;
        }) {
            // The first invalid line is at/after the viewport (an edit or a
            // small forward scroll): walk from it to the viewport end.
            self.model.forceTokenization(model_line);
        } else if (!self.model.hasAccurateTokensForLine(model_line)) {
            self.model.tokenization().forceTokenizeRange(first_model_line, model_line);
        }

        self.tokenized_viewport_start = first_model_line;
        self.tokenized_viewport_end = model_line;
        self.tokenized_viewport_version = version;
    }

    fn recoverWrapping(self: *Editor) void {
        self.tokens_need_refresh = true;
        self.view_lines.rebuildAll() catch return;
        self.resetCursorViewState() catch {};
        self.refreshLayout() catch {};
        self.ensureCursorVisible();
    }

    pub fn setViewport(self: *Editor, width: usize, height: usize) void {
        const next_width = @max(width, 1);
        const next_height = @max(height, 1);
        // EditorConfiguration.observeContainer emits no configuration event
        // for unchanged dimensions. Layout is not a cursor operation.
        if (self.screen_width == next_width and self.screen_height == next_height) return;
        self.screen_width = next_width;
        self.screen_height = next_height;
        if (self.hasModel()) {
            self.refreshLayoutPreservingViewport() catch |err| self.setMessage("layout error: {s}", .{@errorName(err)});
        }
        self.on_did_layout_change.fire({}) catch {};
    }

    /// Reserves rightmost text columns for the view's scrollbar/overview ruler.
    /// The editor wraps around them so text never paints underneath. The value
    /// is clamped so at least one text column remains.
    pub fn setScrollbarWidth(self: *Editor, width: usize) void {
        const available = self.screen_width -| self.gutter_width;
        const clamped = @min(width, available -| 1);
        if (clamped == self.scrollbar_width) return;
        self.scrollbar_width = clamped;
        if (!self.hasModel()) return;
        self.refreshLayoutPreservingViewport() catch |err| self.setMessage("layout error: {s}", .{@errorName(err)});
    }

    /// Applies `editor.wordWrap`, `editor.wordWrapColumn` and
    /// `editor.wrappingIndent`; rewraps when any value changes.
    pub fn setWordWrapOptions(
        self: *Editor,
        configured_mode: WordWrap,
        column: i32,
        indent: WrappingIndent,
        indicator: bool,
    ) void {
        self.applyWordWrapState(configured_mode, self.word_wrap_override1, self.word_wrap_override2, column, indent, indicator);
    }

    /// Upstream `wordWrapOverride1` (for example diff editor or accessible view).
    pub fn setWordWrapOverride1(self: *Editor, mode: WordWrapOverride) void {
        self.applyWordWrapState(self.configured_wrap_mode, mode, self.word_wrap_override2, self.wrap_column, self.wrapping_indent, self.word_wrap_indicator);
    }

    /// Upstream `wordWrapOverride2` (used by `ToggleWordWrapController` and
    /// inline diff hidden original editor; takes precedence over `wordWrapOverride1`).
    pub fn setWordWrapOverride2(self: *Editor, mode: WordWrapOverride) void {
        self.applyWordWrapState(self.configured_wrap_mode, self.word_wrap_override1, mode, self.wrap_column, self.wrapping_indent, self.word_wrap_indicator);
    }

    /// Convenience adapter for callers overriding `wordWrapOverride1` with a
    /// nullable `WordWrap`.
    pub fn setWordWrapOverride(self: *Editor, mode: ?WordWrap) void {
        const override: WordWrapOverride = if (mode) |value| switch (value) {
            .off => .off,
            .on, .word_wrap_column, .bounded => .on,
        } else .inherit;
        self.setWordWrapOverride1(override);
    }

    fn effectiveWordWrap(self: *const Editor) WordWrap {
        const override = if (self.word_wrap_override2 == .inherit)
            self.word_wrap_override1
        else
            self.word_wrap_override2;
        return switch (override) {
            .inherit => self.configured_wrap_mode,
            .off => .off,
            .on => .on,
        };
    }

    /// Upstream `EditorOption.wrappingInfo` projection for the terminal grid.
    pub fn getWrappingInfo(self: *const Editor) EditorWrappingInfo {
        const dominated = if (self.hasModel()) self.model.isDominatedByLongLines() else false;
        const col = self.effectiveWrappingColumn(self.textAreaWidth());
        return .{
            .is_dominated_by_long_lines = dominated,
            .is_word_wrap_minified = self.is_word_wrap_minified,
            .is_viewport_wrapping = self.wrap_mode == .on or self.wrap_mode == .bounded,
            .wrapping_column = if (col == 0) -1 else @floatFromInt(col),
        };
    }

    fn applyWordWrapState(
        self: *Editor,
        configured_mode: WordWrap,
        override1: WordWrapOverride,
        override2: WordWrapOverride,
        column: i32,
        indent: WrappingIndent,
        indicator: bool,
    ) void {
        const prev_configured = self.configured_wrap_mode;
        const prev_override1 = self.word_wrap_override1;
        const prev_override2 = self.word_wrap_override2;
        const prev_column = self.wrap_column;
        const prev_indent = self.wrapping_indent;
        const prev_indicator = self.word_wrap_indicator;
        const prev_wrapping = self.getWrappingInfo();

        self.configured_wrap_mode = configured_mode;
        self.word_wrap_override1 = override1;
        self.word_wrap_override2 = override2;
        self.wrap_column = column;
        self.wrapping_indent = indent;
        self.word_wrap_indicator = indicator;
        const mode = self.effectiveWordWrap();
        const mode_changed = self.wrap_mode != mode;
        self.wrap_mode = mode;

        const any_option_changed = prev_configured != configured_mode or
            prev_override1 != override1 or
            prev_override2 != override2 or
            prev_column != column or
            prev_indent != indent or
            prev_indicator != indicator or
            mode_changed;
        if (!any_option_changed) return;

        if (self.hasModel()) {
            self.refreshLayoutPreservingViewport() catch |err| self.setMessage("layout error: {s}", .{@errorName(err)});
            if (self.wrap_mode != .off) _ = self.setScrollLeft(0);
        }

        const next_wrapping = self.getWrappingInfo();
        var changed: [@typeInfo(EditorOption).@"enum".field_names.len]bool = @splat(false);
        changed[@backingInt(EditorOption.wordWrap)] = prev_configured != configured_mode;
        changed[@backingInt(EditorOption.wordWrapOverride1)] = prev_override1 != override1;
        changed[@backingInt(EditorOption.wordWrapOverride2)] = prev_override2 != override2;
        changed[@backingInt(EditorOption.wordWrapColumn)] = prev_column != column;
        changed[@backingInt(EditorOption.wrappingIndent)] = prev_indent != indent;
        changed[@backingInt(EditorOption.wordWrapIndicator)] = prev_indicator != indicator;
        changed[@backingInt(EditorOption.wrappingInfo)] = !std.meta.eql(prev_wrapping, next_wrapping) or
            prev_override1 != override1 or
            prev_override2 != override2;
        const event = ConfigurationChangedEvent.init(&changed);
        if (self.hasModel()) {
            self.emitViewEvent(.{ .ViewConfigurationChanged = view_events.ViewConfigurationChangedEvent.init(event) });
        }
        self.on_did_change_configuration.fire(event) catch {};
    }

    /// Upstream `EditorLayoutInfoComputer` wrapping decision, expressed in
    /// terminal cells. Zero means no soft wrap.
    fn effectiveWrappingColumn(self: *const Editor, text_width: usize) usize {
        const viewport_column = @max(
            @as(usize, 1),
            text_width -| @intFromBool(self.word_wrap_indicator),
        );
        return switch (self.wrap_mode) {
            .off => 0,
            .on => viewport_column,
            .bounded => @min(viewport_column, @as(usize, @intCast(@max(self.wrap_column, 1)))),
            .word_wrap_column => @intCast(@max(self.wrap_column, 1)),
        };
    }

    /// ViewModelImpl._onConfigurationChanged captures the stable viewport
    /// before reflowing lines and recovers its model position afterwards.
    /// The terminal layout uses the existing model/view scroll-state mapping
    /// rather than implicitly revealing the (possibly off-screen) caret.
    fn refreshLayoutPreservingViewport(self: *Editor) !void {
        const stable = self.captureStableViewport();
        const fallback = if (stable.viewport_start_model_position == null and self.view_layout.getCurrentScrollTop() > 0)
            view_model_impl.StableViewport.capture(&self.view_lines, self.converter.interface(), &self.view_layout)
        else
            null;
        try self.refreshLayout();
        if (stable.viewport_start_model_position != null) {
            stable.recoverViewportStart(self.converter.interface(), &self.view_layout);
        } else if (fallback) |fallback_stable| {
            fallback_stable.recoverViewportStart(self.converter.interface(), &self.view_layout);
        }
    }

    /// Port of upstream `ViewModelImpl._captureStableViewport`.
    fn captureStableViewport(self: *Editor) view_model_impl.StableViewport {
        if (self.viewport_start) |*viewport_start| {
            if (viewport_start.is_valid and self.view_layout.getCurrentScrollTop() > 0) {
                return view_model_impl.captureStableViewport(
                    viewport_start,
                    self.converter.interface(),
                    self.view_lines.getLineMinColumn(viewport_start.view_line_number),
                    self.view_layout.interface(),
                );
            }
        }
        return .{ .viewport_start_model_position = null, .start_line_delta = 0 };
    }

    /// Port of the viewport-start invalidation and the unfocused shared-model
    /// recovery at the end of
    /// `ViewModelImpl.onDidChangeContentOrInjectedText`.
    fn onViewportStartContentChanged(self: *Editor) void {
        const viewport_start = &(self.viewport_start orelse return);
        const viewport_start_was_valid = viewport_start.is_valid;
        viewport_start.invalidate();
        if (self.view_focus) return;
        if (self.model.getAttachedEditorCount() < 2) return;
        if (!viewport_start_was_valid) return;
        const range_id = viewport_start.model_tracked_range orelse return;
        const model_range = self.model.getTrackedRange(range_id) orelse return;
        const converter = self.converter.interface();
        const view_position = converter.convertModelPositionToViewPosition(
            converter.context,
            model_range.getStartPosition(),
            .None,
            false,
            false,
        );
        const view_position_top = self.view_layout.getVerticalOffsetForLineNumber(view_position.lineNumber, false);
        self.view_layout.setScrollPosition(
            .{ .scrollTop = view_position_top + viewport_start.start_line_delta },
            true,
        );
    }

    fn refreshLayout(self: *Editor) !void {
        const digits = digitsFor(self.model.getLineCount());
        self.gutter_number_width = if (self.gutter_line_numbers)
            @max(digits, self.gutter_line_numbers_min_chars)
        else
            0;
        self.gutter_fold_width = if (self.gutter_folding) 1 else 0;
        const new_gutter = self.gutter_glyph_width + self.gutter_number_width +
            self.gutter_fold_width + self.line_decorations_width;
        const available = self.screen_width -| new_gutter;
        const text_width = @max(@as(usize, 1), available -| self.scrollbar_width);
        self.gutter_width = new_gutter;
        self.cursor_config.pageSize = self.textHeight();
        self.syncViewportDimensions();

        if (try self.view_lines.setWrappingOptions(
            self.effectiveWrappingColumn(text_width),
            self.wrapping_indent,
        )) {
            self.view_layout.setMaxLineWidth(0);
            self.view_layout.onFlushed(self.view_lines.getViewLineCount());
            self.emitViewEvent(.{ .ViewFlushed = .{} });
            self.emitViewEvent(.{ .ViewLineMappingChanged = .{} });
            self.emitViewEvent(.{ .ViewDecorationsChanged = view_events.ViewDecorationsChangedEvent.init(null) });
            try self.resetCursorViewState();
        }
    }

    /// Keeps the view layout's viewport size and content height in step with
    /// the terminal size, status row and scrollbar reservation.
    fn syncViewportDimensions(self: *Editor) void {
        self.view_layout.onFlushed(self.view_lines.getViewLineCount());
        self.view_layout.setViewportWrapping(self.getWrappingInfo().is_viewport_wrapping);
        self.view_layout.setViewport(self.textAreaWidth(), self.scrollableAreaHeight());
    }

    fn resetCursorViewState(self: *Editor) !void {
        const selections = try self.cursorsRef().getSelections(self.allocator);
        defer self.allocator.free(selections);
        try self.updateSelections(selections);
    }

    /// Emits the current cursor and scroll state for a view that has just
    /// attached. Upstream normally delivers these through the events raised
    /// while the view model applies its initial state; the terminal view is
    /// created after the editor, so the first frame asks for them explicitly.
    pub fn emitCurrentViewState(self: *Editor) void {
        self.emitCursorStateChangedForce(.NotSet);
        self.emitCurrentScrollState();
    }

    fn emitCurrentScrollState(self: *Editor) void {
        self.emitViewEvent(.{ .ViewScrollChanged = .{
            .scrollWidth = self.view_layout.getScrollWidth(),
            .scrollLeft = self.view_layout.getCurrentScrollLeft(),
            .scrollHeight = self.view_layout.getScrollHeight(),
            .scrollTop = self.view_layout.getCurrentScrollTop(),
            .scrollWidthChanged = false,
            .scrollLeftChanged = false,
            .scrollHeightChanged = true,
            .scrollTopChanged = true,
        } });
        for (self.scroll_listeners.items) |listener| listener.callback(listener.context);
    }

    pub fn addScrollListener(self: *Editor, listener: ChangeListener) void {
        self.scroll_listeners.append(self.allocator, listener) catch {};
    }

    pub fn removeScrollListener(self: *Editor, listener: ChangeListener) void {
        removeChangeListener(&self.scroll_listeners, listener);
    }

    pub fn ensureCursorVisible(self: *Editor) void {
        const top = self.scrollTop();
        const position = self.viewCursorPosition();
        const line_top: usize = @intFromFloat(self.view_layout.getVerticalOffsetForLineNumber(position.lineNumber, false));
        const height = self.textHeight();
        if (line_top < top) {
            _ = self.setScrollTop(line_top);
        } else if (line_top >= top + height) {
            _ = self.setScrollTop(line_top -| height + 1);
        }
        self.ensureCursorVisibleHorizontal(false);
    }

    /// First visible text cell (upstream `ViewLayout.getCurrentScrollLeft`).
    pub fn scrollLeft(self: *const Editor) usize {
        return @intFromFloat(self.view_layout.getCurrentScrollLeft());
    }

    /// Maximum horizontal offset for the current content width.
    pub fn maxScrollLeft(self: *const Editor) usize {
        const scroll_width: usize = @intFromFloat(self.view_layout.getScrollWidth());
        return scroll_width -| self.textAreaWidth();
    }

    /// Sets the horizontal offset without moving the cursor.
    pub fn setScrollLeft(self: *Editor, cell: usize) bool {
        const wanted = @min(cell, self.maxScrollLeft());
        if (wanted == self.scrollLeft()) return false;
        self.view_layout.setScrollPositionNow(.{ .scrollLeft = @floatFromInt(wanted) });
        return true;
    }

    /// Scrolls horizontally by `delta` cells without moving the cursor.
    pub fn scrollColumns(self: *Editor, delta: isize) bool {
        return self.setScrollLeft(offsetClamped(self.scrollLeft(), delta, self.maxScrollLeft()));
    }

    /// Brings the primary caret column into the text viewport. This is the
    /// terminal equivalent of the browser's horizontal reveal request.
    pub fn ensureCursorVisibleHorizontal(self: *Editor, minimal_reveal: bool) void {
        const position = self.viewCursorPosition();
        if (position.lineNumber == 0) return;
        const data = self.viewLineData(position.lineNumber) catch return;
        const column = @min(@max(position.column, data.minColumn), data.maxColumn);
        const visible = CursorColumns.visibleColumnFromColumn(
            data.content,
            column,
            self.cursor_config.tabSize,
        );
        const viewport = self.textAreaWidth();
        // ViewLines._computeScrollLeftToReveal adds extra padding only
        // for a non-minimal request. A terminal caret occupies one cell.
        const padding: usize = @intFromBool(!minimal_reveal);
        const left = self.scrollLeft();
        const next: usize = @intFromFloat(ViewLines.computeMinimumScrolling(
            @floatFromInt(left),
            @floatFromInt(left +| viewport),
            @floatFromInt(visible -| padding),
            @floatFromInt(visible +| 1 +| padding),
            false,
            false,
        ));
        if (next != left) _ = self.setScrollLeft(next);
    }

    /// Scroll the viewport by terminal cells (including whitespace zones).
    pub fn scrollViewLines(self: *Editor, delta: isize) bool {
        return self.setScrollTop(offsetClamped(self.scrollTop(), delta, self.scrollHeight() -| self.textHeight()));
    }

    /// Sets the first visible view line without moving the cursor.
    pub fn setTopViewLine(self: *Editor, line: usize) bool {
        return self.applyTopViewLine(line);
    }

    fn applyTopViewLine(self: *Editor, line: usize) bool {
        const next = std.math.clamp(line, 1, self.viewLineCount());
        if (next == 1) return self.setScrollTop(0);
        return self.setScrollTop(@intFromFloat(self.view_layout.getVerticalOffsetForLineNumber(next, false)));
    }

    pub const ScrollDirection = editorBrowser.ScrollDirection;

    pub const ScrollUnit = editorBrowser.ScrollUnit;

    /// Port of the vertical part of `EditorScrollImpl._computeDesiredScrollTop`
    /// in `src/vs/editor/browser/coreCommands.ts`.
    pub fn scrollEditor(
        self: *Editor,
        direction: ScrollDirection,
        unit: ScrollUnit,
        value: usize,
        reveal_cursor: bool,
        select: bool,
    ) bool {
        const steps = @max(value, 1);
        const height = self.textHeight();
        var changed = false;
        switch (unit) {
            .line => {
                const top_model_line = self.modelLineNumber(self.topViewLine());
                const target = if (direction == .up) top_model_line -| steps else top_model_line +| steps;
                const view_position = self.viewPositionOfModelPosition(Position.init(std.math.clamp(target, 1, self.model.getLineCount()), 1));
                changed = self.setTopViewLine(view_position.lineNumber);
            },
            .wrapped_line, .page, .half_page => {
                const base: usize = switch (unit) {
                    .wrapped_line => 1,
                    .page => height,
                    .half_page => @max(1, height / 2 + height % 2),
                    else => unreachable,
                };
                const lines = base *| steps;
                const top = self.scrollTop();
                const target = if (direction == .up) top -| lines else top +| lines;
                changed = self.setScrollTop(@min(target, self.scrollHeight() -| self.textHeight()));
            },
            .editor => {
                changed = switch (direction) {
                    .up => self.setTopViewLine(1),
                    .down => self.setScrollTop(self.scrollHeight() -| self.textHeight()),
                };
            },
        }
        if (reveal_cursor and changed) self.moveCursorsIntoViewport(select);
        return changed;
    }

    /// Port of ViewLines' `_computeScrollTopToRevealRange`, expressed in view
    /// lines. The terminal has no sub-line scrolling, so the desired top is
    /// clamped to a 1-based view line before it reaches `setTopViewLine`.
    pub fn revealViewLines(
        self: *Editor,
        start_view_line: usize,
        end_view_line: usize,
        vertical_type: view_events.VerticalRevealType,
    ) bool {
        const count = self.viewLineCount();
        if (count == 0) return false;
        const start = std.math.clamp(start_view_line, 1, count);
        const end = std.math.clamp(end_view_line, start, count);
        const height = self.textHeight();
        const top0 = self.scrollTop();
        const box_start: usize = @intFromFloat(self.view_layout.getVerticalOffsetForLineNumber(start, false));
        const box_end: usize = @intFromFloat(self.view_layout.getVerticalOffsetAfterLineNumber(end, false));
        const box_length = box_end - box_start;
        const viewport_end = top0 +| height;

        var desired: usize = top0;
        switch (vertical_type) {
            .Top => desired = box_start,
            .Bottom => {
                const padded_end = box_end +| 1;
                desired = padded_end -| height;
            },
            .Center, .CenterIfOutsideViewport => {
                const fully_visible = box_start >= top0 and box_end <= viewport_end;
                if (vertical_type == .CenterIfOutsideViewport and fully_visible) {
                    desired = top0;
                } else if (box_length > height) {
                    desired = box_start;
                } else {
                    const middle = (@as(f64, @floatFromInt(box_start)) + @as(f64, @floatFromInt(box_end))) / 2.0;
                    desired = @intFromFloat(@max(0.0, @floor(middle - @as(f64, @floatFromInt(height)) / 2.0)));
                }
            },
            .NearTop, .NearTopIfOutsideViewport => {
                const fully_visible = box_start >= top0 and box_end <= viewport_end;
                if (vertical_type == .NearTopIfOutsideViewport and fully_visible) {
                    desired = top0;
                } else {
                    const gap = @max(5, height / 5 + @intFromBool(height % 5 != 0));
                    const desired_gap = box_start -| gap;
                    const min_top = box_end -| height;
                    desired = @max(min_top, desired_gap);
                }
            },
            .Simple => {
                // Upstream's `_computeMinimumScrolling`; `Simple` includes one
                // extra line below so revealing a line does not leave it under
                // the scrollbar.
                const padded_end = box_end +| 1;
                if (padded_end - box_start >= height) {
                    desired = box_start;
                } else if (box_start < top0) {
                    desired = box_start;
                } else if (padded_end > viewport_end) {
                    desired = padded_end -| height;
                } else {
                    desired = top0;
                }
            },
        }
        return self.setScrollTop(desired);
    }

    /// Converts a model range to view lines, matching
    /// `ViewModelImpl.revealRange` -> ViewLines' reveal request.
    pub fn revealRange(self: *Editor, range: Range, vertical_type: view_events.VerticalRevealType) bool {
        const converter = self.converter.interface();
        const view_range = converter.convertModelRangeToViewRange(converter.context, range, .None);
        return self.revealViewLines(
            view_range.startLineNumber,
            view_range.endLineNumber,
            vertical_type,
        );
    }

    pub fn revealLine(self: *Editor, line_number: usize, vertical_type: view_events.VerticalRevealType) bool {
        const line = std.math.clamp(line_number, 1, self.model.getLineCount());
        const range = Range.init(line, 1, line, self.model.getLineMaxColumn(line));
        return self.revealRange(range, vertical_type);
    }

    /// The completely visible see view range, with an exclusive end line like
    /// upstream's `getCompletelyVisibleViewRange`.
    pub fn visibleViewRange(self: *Editor) Range {
        const start = self.topViewLine();
        const last = self.view_layout.getLineNumberAtVerticalOffset(@floatFromInt(self.scrollTop() + self.textHeight() -| 1));
        const end = @min(last + 1, self.viewLineCount() + 1);
        return Range.init(start, 1, end, 1);
    }

    pub fn visibleModelRange(self: *Editor) Range {
        const converter = self.converter.interface();
        return converter.convertViewRangeToModelRange(converter.context, self.visibleViewRange());
    }

    /// Caller owns the returned model ranges.
    pub fn getVisibleRangesPlusViewportAboveBelow(self: *Editor, allocator: Allocator) ![]Range {
        if (!self.hasModel()) return &.{};
        return view_model_impl.getVisibleRangesPlusViewportAboveBelow(allocator, &self.view_lines, self.converter.interface(), &self.view_layout);
    }

    /// Matches `CursorMoveImpl._runCursorMove` after a `cursorMove` command:
    /// keep every resulting cursor visible using the Simple reveal strategy.
    fn revealCursorStates(self: *Editor) void {
        const states = self.cursorsRef().getAll(self.allocator) catch return;
        defer self.allocator.free(states);
        if (states.len == 0) return;
        var start = states[0].viewState.selection.startLineNumber;
        var end = states[0].viewState.selection.endLineNumber;
        for (states[1..]) |state| {
            start = @min(start, state.viewState.selection.startLineNumber);
            end = @max(end, state.viewState.selection.endLineNumber);
        }
        _ = self.revealViewLines(start, end, .Simple);
    }

    /// Port of `CursorMoveCommands.viewportMove(.viewport_if_outside)` used by
    /// `editorScroll`'s `revealCursor` option.
    fn moveCursorsIntoViewport(self: *Editor, select: bool) void {
        const cursors = self.cursorsRef().getAll(self.allocator) catch return;
        defer self.allocator.free(cursors);
        if (cursors.len == 0) return;
        const visible_view = self.visibleViewRange();
        const visible_model = self.visibleModelRange();
        const states = CursorMoveCommands.viewportMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            visible_view,
            visible_model,
            .viewport_if_outside,
            select,
            1,
        ) catch return;
        defer self.allocator.free(states);
        self.cursorsRef().setStates(states) catch return;
        self.cursorsRef().normalize() catch {};
        self.emitCursorStateChanged(.Explicit);
    }

    /// Port of `CursorMoveImpl` and the portable `CursorMoveCommands`. The
    /// adapter parses the raw command arguments; this method owns the cursor,
    /// history and reveal behavior.
    pub fn cursorMove(self: *Editor, parsed: CursorMoveCommands.ParsedArguments) !bool {
        const cursors = try self.cursorsRef().getAll(self.allocator);
        defer self.allocator.free(cursors);
        if (cursors.len == 0) return false;

        const model = self.model_adapter.interface();
        const view = self.view_lines.interface();
        const states = switch (parsed.direction) {
            .viewport_top, .viewport_center, .viewport_bottom, .viewport_if_outside => try CursorMoveCommands.viewportMove(
                self.allocator,
                &self.cursor_config,
                model,
                view,
                cursors,
                self.visibleViewRange(),
                self.visibleModelRange(),
                parsed.direction,
                parsed.select,
                parsed.value,
            ),
            else => try CursorMoveCommands.simpleMove(
                self.allocator,
                &self.cursor_config,
                model,
                view,
                cursors,
                parsed.direction,
                parsed.select,
                parsed.value,
                parsed.unit,
                self.view_lines.getHiddenAreas(),
            ),
        };
        defer self.allocator.free(states);
        if (states.len == 0) return false;

        self.pushUndoStop();
        try self.cursorsRef().setStates(states);
        try self.cursorsRef().normalize();
        self.emitCursorStateChanged(.Explicit);
        self.revealCursorStates();
        return true;
    }

    /// The model column of a 1-based column in a view line's output content.
    pub fn modelColumnOfViewPosition(self: *Editor, view_line_number: usize, view_column: usize) usize {
        return self.view_lines.getModelColumnOfViewPosition(view_line_number, view_column);
    }

    /// The view position of a model position, following wrapped view lines.
    /// Content widgets anchor to model positions, so the view needs the same
    /// model-to-view conversion the cursor uses.
    pub fn viewPositionOfModelPosition(self: *Editor, model_position: Position) Position {
        return self.viewPositionOfModelPositionWithAffinity(model_position, .None);
    }

    /// Port of the affinity-aware view-model conversion used by content
    /// widget anchors and injected text.
    pub fn viewPositionOfModelPositionWithAffinity(
        self: *Editor,
        model_position: Position,
        affinity: @import("../../../common/model.zig").PositionAffinity,
    ) Position {
        const converter = self.converter.interface();
        return converter.convertModelPositionToViewPosition(converter.context, model_position, affinity, false, false);
    }

    /// Maps a visible cell offset within a view line to the model position.
    /// This is a terminal adaptation of the upstream view-model point mapping:
    /// `visible_column` counts cells after tab expansion, not model columns.
    pub fn positionAtViewPoint(self: *Editor, view_line_number: usize, visible_column: usize) !Position {
        const view = try self.viewPositionAtViewPoint(view_line_number, visible_column);
        return Position.init(self.modelLineNumber(view.lineNumber), self.view_lines.getModelColumnOfViewPosition(view.lineNumber, view.column));
    }

    /// Retain the exact hit-tested wrapped row and column. Model positions at
    /// a wrap boundary have two equivalent view positions, so reconstructing
    /// the view position from the model position can move the caret to the
    /// next row and trigger an unintended reveal.
    pub fn viewPositionAtViewPoint(self: *Editor, view_line_number: usize, visible_column: usize) !Position {
        const view_line = @min(@max(view_line_number, 1), self.viewLineCount());
        const data = try self.viewLineData(view_line);
        const target = data.startVisibleColumn + visible_column;
        const output_column = CursorColumns.columnFromVisibleColumnFrom(
            data.content,
            target,
            self.cursor_config.tabSize,
            data.startVisibleColumn,
        );
        return Position.init(view_line, std.math.clamp(output_column, data.minColumn, data.maxColumn));
    }

    pub fn injectedTextAtViewPoint(self: *Editor, view_line_number: usize, visible_column: usize) !?@import("../../../common/modelLineProjectionData.zig").InjectedText {
        if (view_line_number == 0 or view_line_number > self.viewLineCount()) return null;
        const data = try self.viewLineData(view_line_number);
        const output_column = CursorColumns.columnFromVisibleColumnFrom(data.content, data.startVisibleColumn + visible_column, self.cursor_config.tabSize, data.startVisibleColumn);
        return self.view_lines.getInjectedTextAt(view_line_number, output_column);
    }

    /// Closes the current undo element unless a Vim-style undo group is
    /// active. Internal typing/newline/command boundaries call this; the group
    /// boundary is the only stack push that matters inside the group.
    pub fn pushUndoStop(self: *Editor) void {
        if (self.undo_group_depth == 0) self.model.pushStackElement();
    }

    /// Starts one undo element. Nested calls are allowed; the outer group owns
    /// the boundary. Callers must pair this with `endUndoGroup` (use `defer`).
    pub fn beginUndoGroup(self: *Editor) void {
        if (self.undo_group_depth == 0) self.model.pushStackElement();
        self.undo_group_depth += 1;
    }

    /// Ends the innermost undo group and closes it when the outer group ends.
    pub fn endUndoGroup(self: *Editor) void {
        if (self.undo_group_depth == 0) return;
        self.undo_group_depth -= 1;
        if (self.undo_group_depth == 0) {
            if (self.getSelectionsCopy()) |selections| {
                defer self.allocator.free(selections);
                self.model.setLastUndoRedoSelection(selections);
            } else |_| {}
            self.model.pushStackElement();
        }
    }

    /// Closes every open undo group, making all edits made while it was open
    /// one undo element. A no-op when no group is open.
    pub fn commitUndoGroup(self: *Editor) void {
        while (self.undo_group_depth > 0) self.endUndoGroup();
    }

    pub fn closeTypingGroup(self: *Editor) void {
        self.pushUndoStop();
        self.prev_edit_operation_type = .Other;
    }

    /// Moves one logical line at a time (Vim `j`/`k`), preserving the desired
    /// visible column through the cursor's `leftoverVisibleColumns` state.
    /// Unlike `cursorMove`, a motion does not open an undo boundary.
    /// Puts a normal-mode caret back on the last character of its line while
    /// preserving the desired visible column. Vim `j`/`k` may land one cell
    /// after a short line; setting the position without carrying
    /// `leftoverVisibleColumns` would lose the remembered column.
    pub fn clampCursorToLastChar(self: *Editor) !void {
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try self.allocator.alloc(PartialCursorState, cursors.len);
        for (cursors, 0..) |cursor, index| {
            const selection = cursor.modelState.selection;
            if (!selection.isEmpty()) {
                states[index] = .{ .modelState = cursor.modelState, .viewState = cursor.viewState };
                continue;
            }
            const position = cursor.modelState.position;
            const line = self.model.getLineContent(position.lineNumber) catch {
                states[index] = .{ .modelState = cursor.modelState, .viewState = cursor.viewState };
                continue;
            };
            defer line.deinit();
            var last_column: usize = 1;
            var byte_index: usize = 0;
            while (byte_index < line.items.len) {
                last_column = byte_index + 1;
                byte_index += std.unicode.utf8ByteSequenceLength(line.items[byte_index]) catch 1;
            }
            if (position.column <= last_column) {
                states[index] = .{ .modelState = cursor.modelState, .viewState = cursor.viewState };
                continue;
            }
            const old_visible = CursorColumns.visibleColumnFromColumn(line.items, position.column, self.cursor_config.tabSize);
            const new_visible = CursorColumns.visibleColumnFromColumn(line.items, last_column, self.cursor_config.tabSize);
            const desired = @as(isize, @intCast(old_visible)) + cursor.modelState.leftoverVisibleColumns;
            const new_leftover = desired - @as(isize, @intCast(new_visible));
            states[index] = cursorCommon.CursorState.fromModelState(SingleCursorState.init(
                Range.init(position.lineNumber, last_column, position.lineNumber, last_column),
                .Simple,
                0,
                Position.init(position.lineNumber, last_column),
                new_leftover,
            ));
        }
        try self.applyCursorStates(states);
    }

    pub fn moveLogicalLine(self: *Editor, down: bool, select: bool, count: usize) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.simpleMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            if (down) .down else .up,
            select,
            @max(count, 1),
            .line,
            self.view_lines.getHiddenAreas(),
        );
        try self.applyCursorStates(states);
    }

    pub fn viewCursorStates(self: *Editor) ![]CursorState {
        return self.cursorsRef().getAll(self.allocator);
    }

    /// Cursor state contract consumed by CoreNavigationCommands.
    pub fn getCursorStates(self: *Editor, allocator: Allocator) ![]CursorState {
        return self.cursorsRef().getAll(allocator);
    }

    pub fn getCursorColumnSelectData(self: *Editor) cursorCommon.IColumnSelectData {
        if (self.cursor_column_select_data) |data| return data;
        const primary = self.cursorsRef().getPrimaryCursor().viewState;
        const view_model = self.view_lines.interface();
        const from = primary.selection.getSelectionStart();
        const to = primary.position;
        return .{
            .isReal = false,
            .fromViewLineNumber = from.lineNumber,
            .fromViewVisualColumn = self.cursor_config.visibleColumnFromColumn(view_model, from),
            .toViewLineNumber = to.lineNumber,
            .toViewVisualColumn = self.cursor_config.visibleColumnFromColumn(view_model, to),
        };
    }

    pub fn applyColumnSelection(self: *Editor, result: @import("../../../common/cursor/cursorColumnSelection.zig").IColumnSelectResult) !void {
        const states = try self.allocator.alloc(PartialCursorState, result.viewStates.len);
        defer self.allocator.free(states);
        for (result.viewStates, states) |state, *partial| partial.* = CursorState.fromViewState(state);
        self.closeTypingGroup();
        try self.cursorsRef().setStates(states);
        try self.cursorsRef().normalize();
        self.emitCursorStateChanged(.Explicit);
        self.cursor_column_select_data = .{
            .isReal = true,
            .fromViewLineNumber = result.fromLineNumber,
            .fromViewVisualColumn = result.fromVisualColumn,
            .toViewLineNumber = result.toLineNumber,
            .toViewVisualColumn = result.toVisualColumn,
        };
        _ = self.revealViewLines(result.toLineNumber, result.toLineNumber, .Simple);
    }

    pub fn getLastAddedCursorIndex(self: *Editor) usize {
        return self.cursorsRef().getLastAddedCursorIndex();
    }

    pub fn setMouseCursorStates(self: *Editor, states: []const PartialCursorState, reveal: bool, horizontal: bool) !void {
        const before = try self.getCursorStates(self.allocator);
        defer self.allocator.free(before);
        self.closeTypingGroup();
        self.cursor_event_source = "mouse";
        defer self.cursor_event_source = null;
        try self.cursorsRef().setStates(states);
        try self.cursorsRef().normalize();
        self.cursor_column_select_data = null;
        const after = try self.getCursorStates(self.allocator);
        defer self.allocator.free(after);
        var changed = before.len != after.len;
        if (!changed) for (before, after) |old, current| {
            if (!old.equals(&current)) {
                changed = true;
                break;
            }
        };
        self.emitCursorStateChanged(.Explicit);
        if (!changed or !reveal or after.len == 0) return;
        if (after.len == 1) {
            const position = after[0].viewState.position;
            self.emitViewEvent(.{ .ViewRevealRangeRequest = .{
                .source = "mouse",
                .minimalReveal = true,
                .range = Range.fromPositions(position, position),
                .selections = null,
                .verticalType = .Simple,
                .revealHorizontal = horizontal,
                .scrollType = .Smooth,
            } });
        } else {
            const selections = try self.getViewSelections();
            defer self.allocator.free(selections);
            self.emitViewEvent(.{ .ViewRevealRangeRequest = .{
                .source = "mouse",
                .minimalReveal = true,
                .range = null,
                .selections = selections,
                .verticalType = .Simple,
                .revealHorizontal = horizontal,
                .scrollType = .Smooth,
            } });
        }
    }

    pub fn cursorCount(self: *Editor) usize {
        return self.cursorsRef().cursors.items.len;
    }

    pub fn removeSecondaryCursors(self: *Editor) !void {
        try self.cursorsRef().killSecondaryCursors();
        self.emitCursorStateChanged(.Explicit);
        self.ensureCursorVisible();
    }

    fn cursorStatesCopy(self: *Editor) ![]CursorState {
        return self.cursorsRef().getAll(self.allocator);
    }

    pub fn applyCursorStates(self: *Editor, states: []PartialCursorState) !void {
        defer self.allocator.free(states);
        try self.cursorsRef().setStates(states);
        try self.cursorsRef().normalize();
        self.emitCursorStateChanged(.Explicit);
        self.ensureCursorVisible();
    }

    pub fn moveLeft(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.simpleMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            .left,
            select,
            1,
            .character,
            self.view_lines.getHiddenAreas(),
        );
        try self.applyCursorStates(states);
    }

    pub fn moveRight(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.simpleMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            .right,
            select,
            1,
            .character,
            self.view_lines.getHiddenAreas(),
        );
        try self.applyCursorStates(states);
    }

    pub fn moveUp(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.simpleMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            .up,
            select,
            1,
            .wrapped_line,
            self.view_lines.getHiddenAreas(),
        );
        try self.applyCursorStates(states);
    }

    pub fn moveDown(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.simpleMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            .down,
            select,
            1,
            .wrapped_line,
            self.view_lines.getHiddenAreas(),
        );
        try self.applyCursorStates(states);
    }

    /// Wrapped-line cursor movement for the native modal engines. Unlike the
    /// arrow-key `moveUp`/`moveDown`, a move past the first or last view line
    /// keeps the caret in place instead of landing on the line's first or last
    /// column: Helix `move_vertically` clamps at the document edge.
    pub fn moveWrappedLineClamped(self: *Editor, down: bool, select: bool, count: usize) !void {
        self.closeTypingGroup();
        var remaining = @max(count, 1);
        while (remaining > 0) : (remaining -= 1) {
            const cursors = try self.cursorStatesCopy();
            defer self.allocator.free(cursors);
            const states = try self.allocator.alloc(PartialCursorState, cursors.len);
            for (cursors, 0..) |cursor, index| {
                const moved = if (down)
                    MoveOperations.moveDownClamped(&self.cursor_config, self.view_lines.interface(), cursor.viewState, select, 1)
                else
                    MoveOperations.moveUpClamped(&self.cursor_config, self.view_lines.interface(), cursor.viewState, select, 1);
                states[index] = CursorState.fromViewState(moved);
            }
            try self.applyCursorStates(states);
        }
    }

    pub fn movePageUp(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.simpleMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            .up,
            select,
            self.cursor_config.pageSize,
            .wrapped_line,
            self.view_lines.getHiddenAreas(),
        );
        try self.applyCursorStates(states);
    }

    pub fn movePageDown(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.simpleMove(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            .down,
            select,
            self.cursor_config.pageSize,
            .wrapped_line,
            self.view_lines.getHiddenAreas(),
        );
        try self.applyCursorStates(states);
    }

    pub fn moveWordLeft(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.moveWord(
            self.allocator,
            self.model_adapter.interface(),
            cursors,
            .left,
            &self.word_separators,
            select,
            cursors.len > 1,
        );
        try self.applyCursorStates(states);
    }

    pub fn moveWordRight(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.moveWord(
            self.allocator,
            self.model_adapter.interface(),
            cursors,
            .right,
            &self.word_separators,
            select,
            cursors.len > 1,
        );
        try self.applyCursorStates(states);
    }

    pub fn moveLineStart(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.moveToBeginningOfLine(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            select,
        );
        try self.applyCursorStates(states);
    }

    pub fn moveLineEnd(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.moveToEndOfLine(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            self.view_lines.interface(),
            cursors,
            select,
            false,
        );
        try self.applyCursorStates(states);
    }

    pub fn moveDocStart(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.moveToBeginningOfBuffer(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            cursors,
            select,
        );
        try self.applyCursorStates(states);
    }

    pub fn moveDocEnd(self: *Editor, select: bool) !void {
        self.closeTypingGroup();
        const cursors = try self.cursorStatesCopy();
        defer self.allocator.free(cursors);
        const states = try CursorMoveCommands.moveToEndOfBuffer(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            cursors,
            select,
        );
        try self.applyCursorStates(states);
    }

    pub fn selectAll(self: *Editor) !void {
        self.closeTypingGroup();
        const range = self.model.getFullModelRange();
        const selection = Selection.init(range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn);
        try self.updateSelectionsWithReason(&[_]Selection{selection}, .Explicit);
        self.ensureCursorVisible();
    }

    pub fn cancelSelection(self: *Editor) !void {
        const cursor = self.cursorsRef().getPrimaryCursor();
        const partial = CursorMoveCommands.cancelSelection(cursor);
        try self.cursorsRef().setStates(&[_]PartialCursorState{partial});
        self.emitCursorStateChanged(.Explicit);
        self.ensureCursorVisible();
    }

    pub fn executeReplaceCommands(self: *Editor, commands: []const ?cursorCommon.ReplaceCommand) !void {
        const before_selections = try self.cursorsRef().getSelections(self.allocator);
        defer self.allocator.free(before_selections);
        return self.executeReplaceCommandsFor(before_selections, commands);
    }

    fn executeReplaceCommandsFor(self: *Editor, before_selections: []const Selection, commands: []const ?cursorCommon.ReplaceCommand) !void {
        if (commands.len == 0) return;
        _ = self.view_event_dispatcher.beginEmitViewEvents();
        defer self.view_event_dispatcher.endEmitViewEvents();

        var operations: ArrayList(IdentifiedSingleEditOperation) = .empty;
        defer operations.deinit(self.allocator);
        var targets: ArrayList(ReplaceCursorTarget) = .empty;
        defer targets.deinit(self.allocator);
        for (commands, 0..) |command, index| {
            const cmd = command orelse {
                try targets.append(self.allocator, .{});
                continue;
            };
            const text = if (cmd.text.len == 0) null else String.initBorrowed(cmd.text);
            var operation = IdentifiedSingleEditOperation.init(cmd.range, text);
            operation.identifier = .{ .major = @intCast(index), .minor = 0 };
            try operations.append(self.allocator, operation);
            try targets.append(self.allocator, .{
                .present = true,
                .line_offset = cmd.cursor_line_offset,
                .column_offset = cmd.cursor_column_offset,
            });
        }
        if (operations.items.len == 0) return;
        // Upstream ReplaceCommand uses addTrackedEditOperation (`cursor.ts`),
        // which marks the batch tracked so PieceTreeTextBuffer._reduceOperations
        // does not collapse >=1,000 per-cursor edits into one edit and break
        // per-cursor inverse-operation tracking.
        operations.items[0]._isTracked = true;

        const scratch = try self.allocator.alloc(Selection, before_selections.len);
        defer self.allocator.free(scratch);
        var computer = ReplaceCursorComputer{
            .before = before_selections,
            .targets = targets.items,
            .scratch = scratch,
        };

        const after_selections = blk: {
            const was_handling = self.cursor_is_handling;
            self.cursor_is_handling = true;
            defer self.cursor_is_handling = was_handling;
            const result = try self.model.pushEditOperations(
                @constCast(before_selections),
                operations.items,
                computer.state(),
                null,
            );
            try self.afterEdit();
            break :blk result;
        };

        if (after_selections) |selections| {
            try self.updateSelections(selections);
        } else {
            try self.updateSelections(before_selections);
        }
        self.ensureCursorVisible();
    }

    fn afterEdit(self: *Editor) !void {
        // Ordinary edits are applied incrementally to the wrapping model and
        // the token store invalidates the edited line via `acceptEdit`.
        // Forcing a refresh of the whole visible range here re-tokenizes every
        // visible line on every keystroke; `ensureTokensVisible` can continue
        // from the first invalid line instead.
        if (self.view_lines.isStale(self.model.getLineCount())) {
            try self.view_lines.rebuildAll();
            self.tokens_need_refresh = true;
        }
        self.resetCursorViewState() catch {};
        try self.refreshLayout();
    }

    fn executeTypeResult(self: *Editor, result: EditOperationResult) !void {
        const selections = try self.cursorsRef().getSelections(self.allocator);
        defer self.allocator.free(selections);
        return self.executeTypeResultFor(result, selections);
    }

    fn executeTypeResultFor(self: *Editor, result: EditOperationResult, before_selections: []const Selection) !void {
        _ = self.view_event_dispatcher.beginEmitViewEvents();
        defer self.view_event_dispatcher.endEmitViewEvents();
        const model = self.model;
        if (result.shouldPushStackElementBefore) self.pushUndoStop();
        try self.executeReplaceCommandsFor(before_selections, result.commands);
        if (result.shouldPushStackElementAfter) self.pushUndoStop();
        self.prev_edit_operation_type = result.type;
        if (result.followUp) |follow_up| {
            if (!self.hasModel() or self.model != model) return;
            const selections = try self.getSelectionsCopy();
            defer self.allocator.free(selections);
            var next = try follow_up.getEdits(self.allocator, model, selections) orelse return;
            defer next.deinit(self.allocator);
            try self.executeTypeResultFor(next, selections);
        }
    }

    pub fn insertText(self: *Editor, text: []const u8) !void {
        const previous_source = self.cursor_event_source;
        if (previous_source == null) self.cursor_event_source = "api";
        defer self.cursor_event_source = previous_source;
        if (self.read_only) return self.readOnlyEdit();
        if (text.len == 0) return;
        const selections = try self.cursorsRef().getSelections(self.allocator);
        defer self.allocator.free(selections);
        var result = try TypeWithoutInterceptorsOperation.getEdits(self.allocator, self.prev_edit_operation_type, selections, text);
        defer result.deinit(self.allocator);
        try self.executeTypeResult(result);
    }

    /// Entry point for bracketed paste. When a copy/paste host is attached the
    /// portable controller sees the payload first; if no provider handles it,
    /// the exact previous insertion path runs.
    pub fn pasteText(self: *Editor, text: []const u8) !void {
        self.onBeforeInteractionEvent();
        if (self.paste_drop_boundary) |boundary| {
            if (try boundary.paste(boundary.context, text)) return;
        }
        try self.insertPastePayload(text);
    }

    /// The default paste insertion used by `pasteText` and by the controller's
    /// `trigger_paste` host callback. Kept separate so a host-triggered default
    /// paste cannot re-enter the controller.
    pub fn insertPastePayload(self: *Editor, text: []const u8) !void {
        return self.insertPasteWithMode(text, null);
    }

    pub fn insertPasteWithMode(self: *Editor, text: []const u8, mode: ?[]const u8) !void {
        if (!self.hasModel()) return;
        self.onBeforeInteractionEvent();
        const start = self.getSelection().getStartPosition();
        const previous_source = self.cursor_event_source;
        const previous_reason = self.cursor_event_reason;
        self.cursor_event_source = "paste";
        self.cursor_event_reason = .Paste;
        defer {
            self.cursor_event_source = previous_source;
            self.cursor_event_reason = previous_reason;
        }
        try self.insertText(text);
        if (self.hasModel()) try self.on_did_paste.fire(.{
            .range = Range.fromPositions(start, self.getSelection().getStartPosition()),
            .language_id = mode,
        });
    }

    pub fn attachPasteDropBoundary(self: *Editor, boundary: PasteDropBoundary) !void {
        self.paste_drop_boundary = boundary;
        errdefer self.detachPasteDropBoundary(boundary.context);
        try self.on_did_change_paste_drop_boundary.fire({});
    }

    /// Detaches only when the same host still owns the boundary, so a stale
    /// disposal cannot remove a newer attachment.
    pub fn detachPasteDropBoundary(self: *Editor, context: *anyopaque) void {
        if (self.paste_drop_boundary) |boundary| {
            if (boundary.context != context) return;
            self.paste_drop_boundary = null;
            self.on_did_change_paste_drop_boundary.fire({}) catch {};
        }
    }

    /// Port of `ViewModel.getPlainTextToCopy` /
    /// `generateDataToCopy` for the terminal: empty selections under
    /// `editor.emptySelectionClipboard` copy their whole line including the
    /// model EOL, and multiple cursors are joined with the model EOL.
    pub fn getDataToCopy(self: *Editor, allocator: Allocator, empty_selection_clipboard: bool) !DataToCopy {
        const selections = try self.getSelectionsWithAllocator(allocator);
        defer allocator.free(selections);

        const ordered = try allocator.alloc(Selection, selections.len);
        defer allocator.free(ordered);
        @memcpy(ordered, selections);
        support_sort.unstable(Selection, ordered, {}, struct {
            fn less(_: void, left: Selection, right: Selection) bool {
                if (left.startLineNumber != right.startLineNumber) return left.startLineNumber < right.startLineNumber;
                if (left.startColumn != right.startColumn) return left.startColumn < right.startColumn;
                if (left.endLineNumber != right.endLineNumber) return left.endLineNumber < right.endLineNumber;
                return left.endColumn < right.endColumn;
            }
        }.less);

        var has_empty = false;
        var has_non_empty = false;
        for (ordered) |selection| {
            if (selection.isEmpty()) has_empty = true else has_non_empty = true;
        }

        const is_from_empty_selection = empty_selection_clipboard and ordered.len == 1 and ordered[0].isEmpty();
        if (!has_non_empty and !empty_selection_clipboard) {
            return .{
                .allocator = allocator,
                .source_ranges = try allocator.alloc(Range, 0),
                .text = try allocator.alloc(u8, 0),
                .is_from_empty_selection = is_from_empty_selection,
            };
        }

        const new_line: []const u8 = if (self.model.getEOL() == .CRLF) "\r\n" else "\n";
        var ranges: std.ArrayList(Range) = .empty;
        errdefer ranges.deinit(allocator);
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(allocator);

        var previous_line_number: usize = 0;
        if (has_empty and empty_selection_clipboard) {
            // Some (maybe all) selections are empty: copy the line and its EOL.
            for (ordered) |selection| {
                if (selection.isEmpty()) {
                    if (selection.startLineNumber != previous_line_number) {
                        const range = Range.init(
                            selection.startLineNumber,
                            self.model.getLineMinColumn(selection.startLineNumber),
                            selection.startLineNumber,
                            self.model.getLineMaxColumn(selection.startLineNumber),
                        );
                        try ranges.append(allocator, range);
                        try appendRangeText(allocator, &text, self.model, range);
                        try text.appendSlice(allocator, new_line);
                    }
                } else {
                    const range = Range.init(
                        selection.startLineNumber,
                        selection.startColumn,
                        selection.endLineNumber,
                        selection.endColumn,
                    );
                    try ranges.append(allocator, range);
                    try appendRangeText(allocator, &text, self.model, range);
                }
                previous_line_number = selection.startLineNumber;
            }
        } else {
            for (ordered) |selection| {
                if (selection.isEmpty()) continue;
                const range = Range.init(
                    selection.startLineNumber,
                    selection.startColumn,
                    selection.endLineNumber,
                    selection.endColumn,
                );
                try ranges.append(allocator, range);
                try appendRangeText(allocator, &text, self.model, range);
            }
        }

        return .{
            .allocator = allocator,
            .source_ranges = try ranges.toOwnedSlice(allocator),
            .text = try text.toOwnedSlice(allocator),
            .is_from_empty_selection = is_from_empty_selection,
        };
    }

    fn appendRangeText(list_allocator: std.mem.Allocator, text: *std.ArrayList(u8), model: *TextModel, range: Range) !void {
        var value = try model.getValueInRange(range, null);
        defer value.deinit();
        try text.appendSlice(list_allocator, value.items);
    }

    /// Port of `Handler.Cut`'s model mutation. The caller has already copied
    /// the same selections to the clipboard and controller.
    pub fn cutSelection(self: *Editor, empty_selection_clipboard: bool) !void {
        if (self.read_only) return self.readOnlyEdit();
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        // `DeleteOperations.cut` sorts the selections; the cursor-state
        // computer needs the same order to map each command back to its
        // originating cursor.
        support_sort.stable(Selection, selections, {}, struct {
            fn less(_: void, left: Selection, right: Selection) bool {
                return Position.compare(left.getStartPosition(), right.getEndPosition()) < 0;
            }
        }.less);
        var result = try DeleteOperations.cut(
            self.allocator,
            &self.cursor_config,
            self.model_adapter.interface(),
            selections,
            empty_selection_clipboard,
        );
        defer result.deinit(self.allocator);
        if (result.shouldPushStackElementBefore) self.pushUndoStop();
        try self.executeReplaceCommandsFor(selections, result.commands);
        if (result.shouldPushStackElementAfter) self.pushUndoStop();
        self.prev_edit_operation_type = .Other;
    }

    pub fn typeCharacter(self: *Editor, text: []const u8) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (text.len == 0) return;
        self.onBeforeInteractionEvent();
        const previous_source = self.cursor_event_source;
        self.cursor_event_source = "keyboard";
        defer self.cursor_event_source = previous_source;
        self.on_will_type.fire(text) catch {};
        try self.typeCharacterImpl(text);
        self.on_did_type.fire(text) catch {};
    }

    fn typeCharacterImpl(self: *Editor, text: []const u8) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (text.len == 0) return;
        // `default:type` from the extension host sends a newline as text rather
        // than going through the key handler; keep Enter's auto-indent for it.
        if (std.mem.eql(u8, text, "\n")) {
            try self.newline();
            return;
        }
        self.refreshAutoIndent();

        const selections = try self.getSelectionsCopy();
        defer self.allocator.free(selections);
        self.ensureLinesTokenized(selections);

        var auto_indent_result = try AutoIndentOperation.getEdits(
            self.allocator,
            &self.cursor_config,
            self.model,
            selections,
            text,
            false,
        );
        if (auto_indent_result) |*result| {
            defer result.deinit(self.allocator);
            try self.executeTypeResult(result.*);
            return;
        }

        if (try auto_closing.shouldOvertypeClose(&self.cursor_config, self.model, selections, text)) {
            try self.moveRight(false);
            return;
        }

        if (try AutoClosingOpenCharTypeOperation.getEdits(self.allocator, &self.cursor_config, self.model, selections, text, false, false)) |edits| {
            var result = edits;
            defer result.deinit(self.allocator);
            try self.executeTypeResultFor(result, selections);
            return;
        }

        try self.insertText(text);
    }

    pub fn newline(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        self.closeTypingGroup();
        self.refreshAutoIndent();

        const selections = try self.getSelectionsCopy();
        defer self.allocator.free(selections);

        var result = (try EnterOperation.getEdits(
            self.allocator,
            &self.cursor_config,
            self.model,
            selections,
            "\n",
            false,
        )) orelse return;
        defer result.deinit(self.allocator);
        try self.executeTypeResultFor(result, selections);
        self.pushUndoStop();
    }

    /// `editor.action.insertLineAfter`: run Enter at each cursor's line end.
    pub fn insertLineAfter(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        return self.insertLineAtEdge(false);
    }

    /// `editor.action.insertLineBefore`: run Enter at the preceding line end.
    pub fn insertLineBefore(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        return self.insertLineAtEdge(true);
    }

    fn insertLineAtEdge(self: *Editor, before: bool) !void {
        self.closeTypingGroup();
        self.refreshAutoIndent();

        const selections = try self.getSelectionsCopy();
        defer self.allocator.free(selections);
        self.ensureLinesTokenized(selections);
        var result = try EnterOperation.lineInsert(self.allocator, &self.cursor_config, self.model, selections, before);
        defer result.deinit(self.allocator);
        try self.executeTypeResultFor(result, selections);
        self.pushUndoStop();
    }

    pub fn insertTab(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (!self.modelSelection().isEmpty()) {
            try self.indentLines();
            return;
        }
        const position = self.modelCursorPosition();
        const line = try self.model.getLineContent(position.lineNumber);
        defer line.deinit();
        const visible = CursorColumns.visibleColumnFromColumn(line.items, position.column, self.cursor_config.tabSize);
        const next = CursorColumns.nextRenderTabStop(visible, self.cursor_config.tabSize);
        const count = next - visible;
        if (self.cursor_config.insertSpaces) {
            var spaces: [64]u8 = undefined;
            const n = @min(count, spaces.len);
            @memset(spaces[0..n], ' ');
            try self.insertText(spaces[0..n]);
        } else {
            try self.insertText("\t");
        }
    }

    pub fn outdent(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (!self.modelSelection().isEmpty()) {
            try self.outdentLines();
            return;
        }
        self.closeTypingGroup();
        const position = self.modelCursorPosition();
        const line = try self.model.getLineContent(position.lineNumber);
        defer line.deinit();
        const first_non_ws = strings.firstNonWhitespaceIndex(line.items) orelse 0;
        if (first_non_ws == 0) return;

        var new_len = first_non_ws;
        if (line.items[new_len - 1] == '\t') {
            new_len -= 1;
        } else {
            var removed: usize = 0;
            while (new_len > 0 and removed < self.cursor_config.indentSize and line.items[new_len - 1] == ' ') {
                new_len -= 1;
                removed += 1;
            }
        }
        if (new_len == first_non_ws) return;

        const command = cursorCommon.ReplaceCommand.init(
            Range.init(position.lineNumber, 1, position.lineNumber, first_non_ws + 1),
            line.items[0..new_len],
        );
        try self.executeReplaceCommands(&[_]?cursorCommon.ReplaceCommand{command});
    }

    pub fn refreshCursorOptions(self: *Editor) void {
        const options = self.model.getOptions();
        self.cursor_config.tabSize = options.tabSize;
        self.cursor_config.indentSize = options.indentSize;
        self.cursor_config.insertSpaces = options.insertSpaces;
        self.refreshAutoIndent();
    }

    /// Full auto-indent needs language indentation rules. The build embeds the
    /// upstream language configurations for the bundled VS Code languages, so
    /// languages with `indentationRules` use the full strategy; languages
    /// without a ported configuration (for example Zig) keep their previous
    /// keep-indentation behavior instead of guessing at rules.
    fn refreshAutoIndent(self: *Editor) void {
        const has_rules = if (self.language_service.getLanguageConfiguration(self.languageId())) |config|
            config.indentationRules != null
        else
            false;
        const configured = self.contribution_options.auto_indent;
        self.cursor_config.autoIndent = if (!has_rules and configured == .Full) .Keep else configured;
    }

    pub fn applyEditOperations(self: *Editor, operations: []const ISingleEditOperation) !void {
        _ = self.view_event_dispatcher.beginEmitViewEvents();
        defer self.view_event_dispatcher.endEmitViewEvents();
        const before = try self.getSelectionsCopy();
        defer self.allocator.free(before);

        var identified: ArrayList(IdentifiedSingleEditOperation) = .empty;
        defer identified.deinit(self.allocator);
        for (operations) |operation| {
            try identified.append(self.allocator, IdentifiedSingleEditOperation.init(
                operation.range,
                if (operation.text) |text| String.initBorrowed(text) else null,
            ));
        }

        _ = try self.model.pushEditOperations(before, identified.items, null, null);
        try self.afterEdit();
        try self.updateSelections(before);
        self.ensureCursorVisible();
    }

    fn indentLinesImpl(self: *Editor, is_unshift: bool) !void {
        self.closeTypingGroup();
        const selections = try self.getSelectionsCopy();
        defer self.allocator.free(selections);

        const opts = IShiftCommandOpts{
            .isUnshift = is_unshift,
            .tabSize = self.cursor_config.tabSize,
            .indentSize = self.cursor_config.indentSize,
            .insertSpaces = self.cursor_config.insertSpaces,
            .useTabStops = false,
            .autoIndent = .None,
        };

        const commands = try self.allocator.alloc(ShiftCommand, selections.len);
        defer self.allocator.free(commands);
        const interfaces = try self.allocator.alloc(?ICommand, selections.len);
        defer self.allocator.free(interfaces);

        for (selections, 0..) |selection, i| {
            commands[i] = ShiftCommand.init(self.allocator, selection, opts, self.language_config_service.interface());
            interfaces[i] = commands[i].interface();
        }

        try self.executeCommands(interfaces);
    }

    pub fn indentLines(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        try self.indentLinesImpl(false);
    }

    pub fn outdentLines(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        try self.indentLinesImpl(true);
    }

    /// Applies the configured indentation and bracket-colorization settings to
    /// the model and keeps the cursor/wrapping configuration in sync. Returns
    /// true when a model option changed.
    pub fn applyEditorSettings(
        self: *Editor,
        reader: terminal_editor_config.Reader,
        language_id: ?[]const u8,
        resource: ?[]const u8,
    ) !bool {
        var changed: terminal_editor_config.ChangeSet = @splat(false);
        var options_changed = terminal_editor_config.applyContributionSettings(&self.contribution_options, reader, language_id, resource, &changed);
        var next_unicode = std.heap.ArenaAllocator.init(self.allocator);
        var adopted = false;
        defer if (!adopted) next_unicode.deinit();
        const unicode = try terminal_editor_config.readUnicode(next_unicode.allocator(), reader, language_id, resource);
        const previous_unicode = self.unicode_storage;
        if (!terminal_editor_config.sameUnicode(self.unicode_options, unicode)) {
            self.unicode_options = unicode;
            self.unicode_storage = next_unicode;
            adopted = true;
            changed[@backingInt(EditorOption.unicodeHighlighting)] = true;
            options_changed = true;
        }
        defer if (adopted) {
            if (previous_unicode) |arena| arena.deinit();
        };
        const mini = &self.contribution_options.minimap;
        const mark = terminal_editor_config.readBool(reader, "editor.minimap.showMarkSectionHeaders", language_id, resource) orelse true;
        const region = terminal_editor_config.readBool(reader, "editor.minimap.showRegionSectionHeaders", language_id, resource) orelse true;
        const default_pattern = @as(@import("../../../common/config/editorOptions.zig").EditorMinimapOptions, .{}).mark_section_header_regex;
        const pattern = validated: {
            const configured = terminal_editor_config.readString(reader, "editor.minimap.markSectionHeaderRegex", language_id, resource) orelse break :validated default_pattern;
            if (std.mem.eql(u8, configured, mini.mark_section_header_regex)) break :validated configured;
            var compiled = @import("regexp").RegExp.init(configured, .{}) catch break :validated default_pattern;
            compiled.deinit();
            break :validated configured;
        };
        if (mark != mini.show_mark_section_headers or region != mini.show_region_section_headers or !std.mem.eql(u8, pattern, mini.mark_section_header_regex)) {
            const owned = try self.allocator.dupe(u8, pattern);
            if (self.mark_header_regex) |old| self.allocator.free(old);
            self.mark_header_regex = owned;
            mini.mark_section_header_regex = owned;
            mini.show_region_section_headers = region;
            mini.show_mark_section_headers = mark;
            changed[@backingInt(EditorOption.minimap)] = true;
            options_changed = true;
        }
        const model_changed = terminal_editor_config.applyModelSettings(self.model, reader, language_id, resource);
        if (model_changed or changed[@backingInt(EditorOption.autoIndent)]) self.refreshCursorOptions();
        if (options_changed) try self.on_did_change_configuration.fire(ConfigurationChangedEvent.init(&changed));
        if (!model_changed) return options_changed;
        _ = try self.view_lines.setTabSize(self.model.getOptions().tabSize);
        try self.refreshLayout();
        self.ensureCursorVisible();
        return true;
    }

    pub fn deleteLeft(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        self.cursor_event_source = "deleteLeft";
        defer self.cursor_event_source = null;
        if (try auto_closing.autoClosingDeleteRange(&self.cursor_config, self.model, self.modelSelection())) |range| {
            self.closeTypingGroup();
            const command = cursorCommon.ReplaceCommand.init(range, "");
            try self.executeReplaceCommands(&[_]?cursorCommon.ReplaceCommand{command});
            self.prev_edit_operation_type = .DeletingLeft;
            return;
        }

        const selections = try self.cursorsRef().getSelections(self.allocator);
        defer self.allocator.free(selections);
        var result = try DeleteOperations.deleteLeft(
            self.allocator,
            self.prev_edit_operation_type,
            &self.cursor_config,
            self.model_adapter.interface(),
            selections,
        );
        defer result.deinit(self.allocator);
        if (result.shouldPushStackElementBefore) self.pushUndoStop();
        try self.executeReplaceCommands(result.commands);
        self.prev_edit_operation_type = .DeletingLeft;
    }

    pub fn deleteRight(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        const selections = try self.cursorsRef().getSelections(self.allocator);
        defer self.allocator.free(selections);
        var result = try DeleteOperations.deleteRight(
            self.allocator,
            self.prev_edit_operation_type,
            &self.cursor_config,
            self.model_adapter.interface(),
            selections,
        );
        defer result.deinit(self.allocator);
        if (result.shouldPushStackElementBefore) self.pushUndoStop();
        try self.executeReplaceCommands(result.commands);
        self.prev_edit_operation_type = .DeletingRight;
    }

    pub fn undo(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        self.model.pushStackElement();
        self.pending_selection_count = 0;
        self.model.undo() catch |err| {
            self.recoverWrapping();
            return err;
        };
        try self.afterUndoRedo(.Undo);
    }

    pub fn redo(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        self.model.pushStackElement();
        self.pending_selection_count = 0;
        self.model.redo() catch |err| {
            self.recoverWrapping();
            return err;
        };
        try self.afterUndoRedo(.Redo);
    }

    fn afterUndoRedo(self: *Editor, reason: CursorChangeReason) !void {
        self.tokens_need_refresh = true;
        // Undo/redo can restore text that the incremental token store only
        // knows heuristically. Refresh the visible range before the next paint
        // so token colors cannot lag behind the restored buffer.
        self.ensureTokensVisible();
        if (self.view_lines.isStale(self.model.getLineCount())) {
            try self.view_lines.rebuildAll();
        }
        if (self.pending_selection_count > 0) {
            try self.updateSelectionsWithReason(self.pending_selection[0..self.pending_selection_count], reason);
            self.pending_selection_count = 0;
        } else {
            try self.resetCursorViewState();
        }
        try self.refreshLayout();
        self.ensureCursorVisible();
    }

    /// Applies a cursor selection and emits upstream's view event when the
    /// state actually changed. `CursorCollection` has no event surface of its
    /// own; the editor is the terminal replacement for `CursorsController`,
    /// which emits `ViewCursorStateChangedEvent` after `setStates`.
    pub fn updateSelections(self: *Editor, selections: []const Selection) !void {
        try self.updateSelectionsWithReason(selections, self.cursor_event_reason orelse .NotSet);
    }

    fn updateSelectionsFromApi(self: *Editor, selections: []const Selection) !void {
        // CodeEditorWidget.setSelections defaults to source "api" and
        // CursorChangeReason.NotSet; explicit cursor commands use their own
        // source and reason. Preserve a caller-specified navigation source.
        if (self.cursor_selection_source == .USER) self.cursor_selection_source = .PROGRAMMATIC;
        defer self.cursor_selection_source = .USER;
        try self.updateSelectionsWithReason(selections, .NotSet);
    }

    pub fn updateSelectionsWithReason(self: *Editor, selections: []const Selection, reason: CursorChangeReason) !void {
        try self.cursorsRef().setSelections(self.allocator, selections);
        self.emitCursorStateChanged(reason);
    }

    fn selectionsEqual(a: []const Selection, b: []const Selection) bool {
        if (a.len != b.len) return false;
        for (a, b) |*left, *right| {
            if (!Selection.equalsSelection(left, right)) return false;
        }
        return true;
    }

    pub fn emitCursorStateChanged(self: *Editor, reason: CursorChangeReason) void {
        self.emitCursorStateChangedIfNeeded(reason, false);
    }

    fn emitCursorStateChangedForce(self: *Editor, reason: CursorChangeReason) void {
        self.emitCursorStateChangedIfNeeded(reason, true);
    }

    fn emitCursorStateChangedIfNeeded(self: *Editor, reason: CursorChangeReason, force: bool) void {
        // Line mappings can change while a command's model event is being
        // delivered. Publish only the final state after its cursor computation.
        if (self.cursor_is_handling) return;
        const view = self.getViewSelections() catch return;
        const model = self.getModelSelections() catch {
            self.allocator.free(view);
            return;
        };
        const model_changed = !selectionsEqual(self.cursor_event_model_selections, model);
        const view_changed = !selectionsEqual(self.cursor_event_view_selections, view);
        if (model_changed or view_changed) self.cursor_column_select_data = null;
        const model_version = self.model.getVersionId();
        if (!force and !model_changed and !view_changed) {
            self.allocator.free(view);
            self.allocator.free(model);
            return;
        }
        const event_source = self.cursor_event_source orelse switch (self.cursor_selection_source) {
            .PROGRAMMATIC => "api",
            .NAVIGATION => "navigation",
            .JUMP => "jump",
            .USER => "keyboard",
        };
        const selection_source = self.cursor_selection_source;
        self.cursor_selection_source = .USER;

        // CodeEditorWidget fires the public position and selection events
        // from a model CursorStateChanged event. View remapping/attachment is
        // not a model move. Content-only changes arrive on the separate
        // model-content event.
        const public_changed = !force and model_changed and model.len > 0;
        const old_model = self.cursor_event_model_selections;
        const old_version = self.cursor_event_model_version;
        if (self.cursor_event_view_selections.len > 0) self.allocator.free(self.cursor_event_view_selections);
        self.cursor_event_view_selections = view;
        self.cursor_event_model_selections = model;
        if (public_changed or self.cursor_event_model_version == 0) self.cursor_event_model_version = model_version;
        if (force or view_changed or model_changed) self.emitViewEvent(.{ .ViewCursorStateChanged = .{
            .selections = view,
            .modelSelections = model,
            .reason = reason,
            .source = selection_source,
        } });
        const has_public_listeners = self.on_did_change_cursor_position.hasListeners() or
            self.on_did_change_cursor_selection.hasListeners();
        if (public_changed and has_public_listeners) {
            const selections = self.allocator.dupe(Selection, model) catch {
                if (old_model.len > 0) self.allocator.free(old_model);
                return;
            };
            self.view_event_dispatcher.emitOutgoingEvent(.{ .CursorStateChanged = .{
                .old_selections = if (old_model.len == 0) null else old_model,
                .selections = selections,
                .old_model_version_id = @intCast(old_version),
                .model_version_id = @intCast(model_version),
                .source = event_source,
                .reason = reason,
                .reached_max_cursor_count = false,
            } });
        } else if (old_model.len > 0) {
            self.allocator.free(old_model);
        }
    }

    fn fireCursorStateChangedFromOutgoing(self: *Editor, event: CursorStateChangedEvent) anyerror!void {
        if (event.selections.len == 0) return;
        if (self.on_did_change_cursor_position.hasListeners()) {
            const secondary = if (event.selections.len > 1)
                try self.allocator.alloc(Position, event.selections.len - 1)
            else
                null;
            defer if (secondary) |values| self.allocator.free(values);
            if (secondary) |values| {
                for (event.selections[1..], values) |selection, *value| value.* = selection.getPosition();
            }
            try self.on_did_change_cursor_position.fire(.{
                .position = event.selections[0].getPosition(),
                .secondaryPositions = secondary orelse &.{},
                .reason = event.reason,
                .source = event.source,
            });
        }
        if (self.on_did_change_cursor_selection.hasListeners()) {
            try self.on_did_change_cursor_selection.fire(.{
                .selection = event.selections[0],
                .secondarySelections = event.selections[1..],
                .modelVersionId = @intCast(event.model_version_id),
                .oldSelections = event.old_selections,
                .oldModelVersionId = @intCast(event.old_model_version_id),
                .reason = event.reason,
                .source = event.source,
            });
        }
    }

    pub fn getModelSelections(self: *Editor) ![]Selection {
        return self.cursorsRef().getSelections(self.allocator);
    }

    /// Same ownership as getModelSelections. Resolve from the current cursor
    /// state so undo and externally restored selections use the same ranges.
    pub fn getSelectionsForTextMatch(self: *Editor) ![]Selection {
        const selections = try self.getModelSelections();
        const override = self.cursor_style_override orelse return selections;
        const to_text = override.cursor.text_selection orelse return selections;
        for (selections) |*selection| selection.* = to_text(self.model, selection.*);
        return selections;
    }

    fn getSelectionsCopy(self: *Editor) ![]Selection {
        return self.getModelSelections();
    }

    pub fn saveViewState(self: *Editor, allocator: Allocator) !ICodeEditorViewState {
        const selections = try self.getSelections();
        defer self.allocator.free(selections);
        const cursor_state = try allocator.alloc(editor_common.ICursorState, selections.len);
        errdefer allocator.free(cursor_state);
        for (cursor_state, selections) |*state, selection| state.* = .{
            .inSelectionMode = !selection.isEmpty(),
            .selectionStart = selection.getSelectionStart(),
            .position = selection.getPosition(),
        };
        const state = @import("../../../common/viewModel/viewModelImpl.zig").saveState(&self.view_lines, self.converter.interface(), &self.view_layout);
        const contributions_state = try self.contributions.saveViewState(allocator);
        return .{
            .cursorState = cursor_state,
            .viewState = state,
            .contributionsState = contributions_state,
        };
    }

    pub fn restoreViewState(self: *Editor, state: ICodeEditorViewState) !void {
        if (state.cursorState.len > 0) {
            const selections = try self.allocator.alloc(Selection, state.cursorState.len);
            defer self.allocator.free(selections);
            for (selections, state.cursorState) |*selection, cursor_state| {
                const position = self.model.validatePosition(cursor_state.position);
                const start = self.model.validatePosition(cursor_state.selectionStart);
                selection.* = Selection.fromPositions(start, position);
            }
            try self.setSelections(selections);
        }
        try self.contributions.restoreViewState(state.contributionsState, self.allocator);
        self.restoreScrollState(state.viewState);
    }

    pub fn restoreScrollState(self: *Editor, state: editor_common.IViewState) void {
        const reduced = @import("../../../common/viewModel/viewModelImpl.zig").reduceRestoreState(self.model, self.converter.interface(), &self.view_layout, state);
        self.view_layout.setScrollPositionNow(.{ .scrollTop = reduced.scrollTop, .scrollLeft = reduced.scrollLeft });
    }

    /// Model selections, allocated with the editor allocator. The caller owns
    /// the returned slice.
    pub fn getSelections(self: *Editor) ![]Selection {
        return self.getSelectionsWithAllocator(self.allocator);
    }

    /// Allocate the selection snapshot directly in the caller's allocator.
    pub fn getSelectionsWithAllocator(self: *Editor, allocator: Allocator) ![]Selection {
        return self.cursorsRef().getSelections(allocator);
    }

    /// Model selection of the primary cursor, as in CodeEditorWidget.getSelection.
    pub fn getSelection(self: *Editor) Selection {
        return self.cursorsRef().getPrimaryCursor().modelState.selection;
    }

    /// The selections in view coordinates, matching the selections upstream
    /// dispatches to view parts.
    pub fn getViewSelections(self: *Editor) ![]Selection {
        return self.cursorsRef().getViewSelections(self.allocator);
    }

    pub fn applyCommandResult(self: *Editor, after: ?[]Selection) !void {
        _ = self.view_event_dispatcher.beginEmitViewEvents();
        defer self.view_event_dispatcher.endEmitViewEvents();
        const selections = after orelse return;
        defer self.allocator.free(selections);

        {
            const was_handling = self.cursor_is_handling;
            self.cursor_is_handling = true;
            defer self.cursor_is_handling = was_handling;
            try self.afterEdit();
        }
        try self.updateSelections(selections);
        self.ensureCursorVisible();
        self.pushUndoStop();
    }

    /// EditorCommand execution boundary: a contribution supplies the upstream
    /// ICommand objects, and the editor owns cursor updates and undo stops.
    pub fn executeEditorCommands(self: *Editor, commands: []const ?ICommand) !void {
        if (self.read_only) return self.readOnlyEdit();
        self.closeTypingGroup();
        self.pushUndoStop();
        try self.executeCommands(commands);
    }

    pub fn executeCommands(self: *Editor, commands: []const ?ICommand) !void {
        _ = self.view_event_dispatcher.beginEmitViewEvents();
        defer self.view_event_dispatcher.endEmitViewEvents();
        const before = try self.getSelectionsCopy();
        defer self.allocator.free(before);

        const after = blk: {
            const was_handling = self.cursor_is_handling;
            self.cursor_is_handling = true;
            defer self.cursor_is_handling = was_handling;
            break :blk try command_runner.executeCommands(self.allocator, self.model, commands, before);
        };
        try self.applyCommandResult(after);
    }

    /// Upstream ICodeEditor.setPosition changes the cursor without revealing
    /// it. Commands such as word-highlight navigation own their reveal policy.
    pub fn setPosition(self: *Editor, position: Position) !void {
        self.closeTypingGroup();
        try self.updateSelectionsFromApi(&[_]Selection{Selection.init(position.lineNumber, position.column, position.lineNumber, position.column)});
    }

    pub fn setCursorPosition(self: *Editor, position: Position) !void {
        try self.setPosition(position);
        self.ensureCursorVisible();
    }

    /// Replaces the editor selection with one range. Used by find to put the
    /// selection on a match.
    pub fn setSelection(self: *Editor, range: Range) !void {
        self.closeTypingGroup();
        try self.updateSelectionsFromApi(&[_]Selection{
            Selection.init(range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn),
        });
        self.ensureCursorVisible();
    }

    /// CodeEditorWidget.setSelections only changes the view-model cursor
    /// state. Revealing the selection is a separate editor operation; an
    /// extension can synchronize a caret while the user is scrolled away.
    pub fn setSelections(self: *Editor, selections: []const Selection) !void {
        self.closeTypingGroup();
        try self.updateSelectionsFromApi(selections);
    }

    /// SnippetController2 owns undo boundaries while moving between tabstops.
    pub fn setSelectionsFromSnippet(self: *Editor, selections: []const Selection) !void {
        try self.updateSelectionsFromApi(selections);
        self.ensureCursorVisible();
    }

    /// Mouse moveTo/moveToSelect begins an explicit cursor operation. Motion
    /// after the press reuses updateDragSelection without another undo stop.
    pub fn setMouseSelection(self: *Editor, anchor: Position, position: Position) !void {
        self.closeTypingGroup();
        try self.updateDragSelection(anchor, position);
    }

    /// Updates the selection during a mouse drag. The press already closed the
    /// typing group, so motion must not start a new undo stop per report.
    pub fn updateDragSelection(self: *Editor, anchor: Position, position: Position) !void {
        self.cursor_event_source = "mouse";
        defer self.cursor_event_source = null;
        try self.updateSelectionsWithReason(&[_]Selection{
            Selection.init(anchor.lineNumber, anchor.column, position.lineNumber, position.column),
        }, .Explicit);
        self.ensureCursorVisible();
    }

    /// Port of BaseMoveToCommand/CursorMoveCommands.moveTo for terminal
    /// pointer input: construct the cursor from its hit-tested view state,
    /// not only a model selection. The cursor validates both coordinates.
    pub fn setMouseViewSelection(self: *Editor, position: Position, in_selection_mode: bool) !void {
        self.closeTypingGroup();
        try self.updateDragViewSelection(position, in_selection_mode);
    }

    pub fn updateDragViewSelection(self: *Editor, position: Position, in_selection_mode: bool) !void {
        self.cursor_event_source = "mouse";
        defer self.cursor_event_source = null;
        const previous = self.cursorsRef().getPrimaryCursor();
        const previous_count = self.cursorCount();
        const converter = self.converter.interface();
        const model_position = converter.convertViewPositionToModelPosition(converter.context, position);
        const state = CursorMoveCommands.moveTo(self.model, self.model_adapter.interface(), self.view_lines.interface(), &self.word_separators, converter, previous, in_selection_mode, model_position, position);
        try self.cursorsRef().setStates(&.{state});
        const current = self.cursorsRef().getPrimaryCursor();
        self.emitCursorStateChanged(.Explicit);
        // BaseMoveToCommand calls revealAllCursors(source, true, true) only
        // when the cursor state changed. A single cursor reveals its active
        // view position, not the span of a potentially off-screen selection.
        if (previous_count != 1 or !previous.equals(&current)) {
            const cursor = current.viewState.position;
            self.emitViewEvent(.{ .ViewRevealRangeRequest = .{
                .source = "mouse",
                .minimalReveal = true,
                .range = Range.fromPositions(cursor, cursor),
                .selections = null,
                .verticalType = .Simple,
                .revealHorizontal = true,
                .scrollType = .Smooth,
            } });
        }
    }

    /// Replaces one range through the command runner (no auto-closing or
    /// typing interceptors). The cursor lands at the end of the replaced text.
    pub fn replaceRange(self: *Editor, range: Range, text: []const u8) !void {
        if (self.read_only) return self.readOnlyEdit();
        self.closeTypingGroup();
        var command = ReplaceCommandCommand.init(range, text, false);
        try self.executeCommands(&[_]?ICommand{command.interface()});
    }

    /// CodeEditorWidget.executeEdits without a cursor state computer. The
    /// model event recovers the selection from markers, including shifts from
    /// edits before the cursor. A single terminal view normally has no markers.
    pub fn executeEdits(self: *Editor, edits: []const TextEdit) !void {
        if (self.read_only) return self.readOnlyEdit();
        if (!self.hasModel() or edits.len == 0) return;
        const was_tracking = self.cursor_tracking;
        self.startTrackingCursorSelections();
        defer if (!was_tracking) self.stopTrackingCursorSelections();
        try self.pushTextEdits(edits, .{ .undo_stop_before = false });
    }

    fn pushTextEdits(self: *Editor, edits: []const TextEdit, options: TextEditApplyOptions) !void {
        if (options.undo_stop_before) self.closeTypingGroup() else self.prev_edit_operation_type = .Other;
        const before = try self.getSelectionsCopy();
        defer self.allocator.free(before);

        var operations: ArrayList(IdentifiedSingleEditOperation) = .empty;
        defer operations.deinit(self.allocator);
        try operations.ensureTotalCapacity(self.allocator, edits.len);
        for (edits) |edit| {
            operations.appendAssumeCapacity(IdentifiedSingleEditOperation.init(
                edit.range,
                if (edit.text.len == 0) null else String.initBorrowed(edit.text),
            ));
        }

        _ = try self.model.pushEditOperations(before, operations.items, null, options.undo_group);
        try self.afterEdit();
    }

    /// Applies several edits atomically and places one cursor at each supplied
    /// position. Used by completion acceptance for additional text edits and
    /// multi-cursor inserts.
    pub fn applyTextEdits(self: *Editor, edits: []const TextEdit, cursors: []const Position) !void {
        if (self.read_only) return self.readOnlyEdit();
        _ = self.view_event_dispatcher.beginEmitViewEvents();
        defer self.view_event_dispatcher.endEmitViewEvents();
        if (edits.len > 0) {
            try self.pushTextEdits(edits, .{});
        }
        if (cursors.len > 0) {
            const selections = try self.allocator.alloc(Selection, cursors.len);
            defer self.allocator.free(selections);
            for (cursors, 0..) |position, index| {
                selections[index] = Selection.init(position.lineNumber, position.column, position.lineNumber, position.column);
            }
            try self.updateSelections(selections);
        }
        if (edits.len > 0 or cursors.len > 0) self.ensureCursorVisible();
    }

    /// TextEditor.edit's edit batch options: unlike `applyTextEdits`, the
    /// undo-stop boundaries are controlled by the extension host request and
    /// an empty edit batch still honors them.
    pub fn applyTextEditsWithUndoOptions(self: *Editor, edits: []const TextEdit, undo_stop_before: bool, undo_stop_after: bool) !void {
        if (self.read_only) return self.readOnlyEdit();
        _ = self.view_event_dispatcher.beginEmitViewEvents();
        defer self.view_event_dispatcher.endEmitViewEvents();
        if (undo_stop_before) self.closeTypingGroup();
        if (edits.len > 0) try self.pushTextEdits(edits, .{ .undo_stop_before = false });
        if (undo_stop_after) self.closeTypingGroup();
        if (edits.len > 0) self.ensureCursorVisible();
    }

    /// Applies a batch of edits and returns where each edit landed. The
    /// returned positions are computed against the fully applied document,
    /// mirroring the `textChange.newPosition` values the upstream snippet
    /// session receives from `executeEdits`.
    pub fn applyTextEditsWithPositions(self: *Editor, edits: []const TextEdit) ![]AppliedTextEdit {
        return self.applyTextEditsWithPositionsWithOptions(edits, .{});
    }

    pub fn applyTextEditsWithPositionsWithOptions(self: *Editor, edits: []const TextEdit, options: TextEditApplyOptions) ![]AppliedTextEdit {
        if (self.read_only) return self.readOnlyEdit();
        const result = try self.allocator.alloc(AppliedTextEdit, edits.len);
        errdefer self.allocator.free(result);
        if (edits.len == 0) return result;

        const order = try self.allocator.alloc(usize, edits.len);
        defer self.allocator.free(order);
        for (order, 0..) |*slot, index| slot.* = index;
        const SortContext = struct {
            edits: []const TextEdit,

            pub fn lessThan(context: @This(), a: usize, b: usize) bool {
                return Position.compare(context.edits[a].range.startPosition(), context.edits[b].range.startPosition()) < 0;
            }
        };
        support_sort.stable(usize, order, SortContext{ .edits = edits }, SortContext.lessThan);

        const offsets = try self.allocator.alloc(struct { start: usize, end: usize }, edits.len);
        defer self.allocator.free(offsets);
        var delta: isize = 0;
        for (order) |index| {
            const edit = edits[index];
            const start = self.model.getOffsetAt(edit.range.startPosition());
            const end = self.model.getOffsetAt(edit.range.endPosition());
            const adjusted: isize = @as(isize, @intCast(start)) + delta;
            const adjusted_start: usize = if (adjusted < 0) 0 else @intCast(adjusted);
            offsets[index] = .{ .start = adjusted_start, .end = adjusted_start + edit.text.len };
            delta += @as(isize, @intCast(edit.text.len)) - @as(isize, @intCast(end - start));
        }

        try self.pushTextEdits(edits, options);
        for (offsets, 0..) |offset, index| {
            result[index] = .{
                .start = self.model.getPositionAt(offset.start),
                .end = self.model.getPositionAt(offset.end),
            };
        }
        self.ensureCursorVisible();
        return result;
    }

    /// Runs a command against the model and applies its cursor state.
    pub fn executeCommand(self: *Editor, command: ICommand) !void {
        if (self.read_only) return self.readOnlyEdit();
        self.closeTypingGroup();
        // Upstream CursorsController.executeCommand is a single-cursor path.
        try self.cursorsRef().killSecondaryCursors();
        try self.executeCommands(&[_]?ICommand{command});
    }

    pub fn expandLineSelection(self: *Editor) !void {
        const cursors = try self.cursorsRef().getAll(self.allocator);
        defer self.allocator.free(cursors);

        const states = try CursorMoveCommands.expandLineSelection(self.allocator, self.view_lines.interface(), cursors);
        defer self.allocator.free(states);

        try self.cursorsRef().setStates(states);
        self.emitCursorStateChanged(.Explicit);
        self.ensureCursorVisible();
    }

    pub fn killSecondaryCursors(self: *Editor) !void {
        try self.cursorsRef().killSecondaryCursors();
    }

    pub fn decorationGeneration(self: *const Editor) usize {
        return self.decoration_generation;
    }

    /// Comment tokens come from the workbench-loaded language configuration,
    /// matching the registry lookup upstream uses.
    pub fn commentRule(self: *Editor) ?language_configuration.CommentRule {
        const config = self.language_service.getLanguageConfiguration(self.model.getLanguageId()) orelse return null;
        return config.comments;
    }

    /// Replaces the text of a generated editor, such as the Search Editor.
    /// The producer owns the text and updates the model independently of
    /// the text editor's read-only user input mode.
    pub fn replaceGeneratedContents(self: *Editor, text: []const u8, reset_cursor: bool) !void {
        const position = if (reset_cursor) Position.init(1, 1) else self.modelCursorPosition();
        if (!try self.document.replaceGeneratedContents(text)) return;
        try self.setCursorPosition(self.model.validatePosition(position));
    }

    /// Marks an external-change conflict (the file changed while dirty).
    pub fn addWorkingCopyDirtyListener(self: *Editor, listener: ChangeListener) void {
        self.working_copy_dirty_listeners.append(self.allocator, listener) catch {};
    }

    pub fn removeWorkingCopyDirtyListener(self: *Editor, listener: ChangeListener) void {
        removeChangeListener(&self.working_copy_dirty_listeners, listener);
    }

    pub fn addWorkingCopyContentListener(self: *Editor, listener: ChangeListener) void {
        self.working_copy_content_listeners.append(self.allocator, listener) catch {};
    }

    pub fn removeWorkingCopyContentListener(self: *Editor, listener: ChangeListener) void {
        removeChangeListener(&self.working_copy_content_listeners, listener);
    }

    pub fn addWorkingCopySaveListener(self: *Editor, listener: ChangeListener) void {
        self.working_copy_save_listeners.append(self.allocator, listener) catch {};
    }

    pub fn removeWorkingCopySaveListener(self: *Editor, listener: ChangeListener) void {
        removeChangeListener(&self.working_copy_save_listeners, listener);
    }

    fn removeChangeListener(list: *std.ArrayList(ChangeListener), listener: ChangeListener) void {
        var index: usize = 0;
        while (index < list.items.len) : (index += 1) {
            const current = list.items[index];
            if (current.context == listener.context and current.callback == listener.callback) {
                _ = list.orderedRemove(index);
                return;
            }
        }
    }

    fn onDocumentEvent(context: *anyopaque, event: document_mod.DocumentViewObserver.Event) void {
        const self = editorOf(context);
        switch (event) {
            .language_changed => self.updateLanguageProviderContext(),
            .saved => {
                for (self.working_copy_save_listeners.items) |listener| listener.callback(listener.context);
                self.setMessage("Saved {s}", .{self.path});
            },
            .message => |text| self.setMessage("{s}", .{text}),
            .clear_message_prefix => |prefix| if (std.mem.startsWith(u8, self.message(), prefix)) self.clearMessage(),
            .save_failed => |err| self.setMessage("Unable to save: {s}", .{@errorName(err)}),
            .dirty => self.refreshDirtyState(),
            .conflict => self.setMessage("Conflict: file changed on disk", .{}),
            .conflict_cleared => if (std.mem.startsWith(u8, self.message(), "Conflict:")) self.clearMessage(),
            .start_tracking => self.startTrackingCursorSelections(),
            .stop_tracking => self.stopTrackingCursorSelections(),
        }
    }

    fn applyDocumentLanguage(context: *anyopaque, language_id: []const u8) anyerror!void {
        try editorOf(context).applyLanguageState(language_id);
    }

    fn isDocumentViewWritable(context: *anyopaque) bool {
        return !editorOf(context).isReadOnly();
    }

    pub fn markConflict(self: *Editor) void {
        self.document.markConflict();
    }

    pub fn hasConflict(self: *const Editor) bool {
        return self.document.conflict;
    }

    pub fn clearConflict(self: *Editor) void {
        self.document.clearConflict();
    }

    pub fn requestSave(self: *Editor, listener: ?SaveCompletion) !void {
        if (self.read_only) return self.readOnlyEdit();
        return self.document.requestSave(listener);
    }

    pub fn save(self: *Editor) !void {
        if (self.read_only) return self.readOnlyEdit();
        try self.document.save();
    }

    /// Escape behavior: drop secondary cursors first, otherwise cancel the
    /// current selection.
    pub fn cancelSelectionOrCursors(self: *Editor) !void {
        if (self.cursorCount() > 1) {
            return self.removeSecondaryCursors();
        }
        return self.cancelSelection();
    }
};

fn digitsFor(line_count: usize) usize {
    var digits: usize = 1;
    var n = line_count;
    while (n >= 10) : (n /= 10) digits += 1;
    return digits;
}

const text_input_focus = contextkey.Expr{ .Defined = "textInputFocus" };
const editor_text_focus = contextkey.Expr{ .Defined = "editorTextFocus" };
const not_terminal_focus = contextkey.Expr{ .Not = "terminalFocus" };
const not_tab_moves_focus = contextkey.Expr{ .Not = "editorTabMovesFocus" };
const not_suggest_visible = contextkey.Expr{ .Not = "suggestWidgetVisible" };
const not_accessible_diff = contextkey.Expr{ .Not = "accessibleDiffViewerVisible" };
const undo_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &text_input_focus, &not_terminal_focus }) };
const tab_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &text_input_focus, &not_tab_moves_focus, &not_suggest_visible }) };
const nav_overlay_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &text_input_focus, &not_suggest_visible, &not_accessible_diff }) };
const core_weight = @backingInt(keybinding_registry.KeybindingWeight.EditorCore);
const contrib_weight = @backingInt(keybinding_registry.KeybindingWeight.EditorContrib);

/// Upstream `coreCommands.ts` defaults that belong to commands executed by the
/// focused editor's own command table. The declarations live next to the
/// command so the window can register them without a central shortcut table.
const KeyMod = key_codes.KeyMod;

/// Minimal editor-side contract implementation for tests. The workbench owns
/// the real bundled/contributed catalog; editor tests exercise the contract
/// with just the languages and configurations they need.
pub const shortcut_actions = [_]Editor.ShortcutAction{
    // Workbench-owned commands: the Action2 registration supplies the default
    // key (fileCommands save, formatActions formatDocument, findController
    // find/replace); these entries only execute them on the editor.
    .{ .id = "workbench.action.files.save", .run = cmdSave },
    .{ .id = "editor.action.formatDocument", .run = cmdFormatDocument },
    Editor.ShortcutAction.initWithKeybindings("actions.find", cmdFind, &.{
        .{ .weight = contrib_weight, .when = &editor_text_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyF) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("editor.action.startFindReplaceAction", cmdStartFindReplace, &.{
        .{ .weight = contrib_weight, .when = &editor_text_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyR) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("undo", cmdUndo, &.{
        .{ .id = "undo", .weight = core_weight, .when = &undo_when, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyZ) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("redo", cmdRedo, &.{
        .{ .id = "redo", .weight = core_weight, .when = &text_input_focus, .bindings = .{
            .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyY),
            .secondary = &.{KeyMod.CtrlCmd | KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyZ)},
        } },
    }),
    Editor.ShortcutAction.initWithKeybindings("editor.action.selectAll", cmdSelectAll, &.{
        .{ .id = "editor.action.selectAll", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyA) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("expandLineSelection", cmdExpandLineSelection, &.{
        .{ .id = "expandLineSelection", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyL) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("editor.action.indentLines", cmdIndentLines, &.{
        .{ .weight = contrib_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.BracketRight) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorLeft", cmd_cursorLeft, &.{
        .{ .id = "cursorLeft", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.LeftArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorLeftSelect", cmd_cursorLeftSelect, &.{
        .{ .id = "cursorLeftSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.LeftArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorRight", cmd_cursorRight, &.{
        .{ .id = "cursorRight", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.RightArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorRightSelect", cmd_cursorRightSelect, &.{
        .{ .id = "cursorRightSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.RightArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorWordLeft", cmd_cursorWordLeft, &.{
        .{ .id = "cursorWordLeft", .weight = contrib_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.LeftArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorWordLeftSelect", cmd_cursorWordLeftSelect, &.{
        .{ .id = "cursorWordLeftSelect", .weight = contrib_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | KeyMod.Shift | @backingInt(key_codes.KeyCode.LeftArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorWordRight", cmd_cursorWordRight, &.{
        .{ .id = "cursorWordRight", .weight = contrib_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.RightArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorWordRightSelect", cmd_cursorWordRightSelect, &.{
        .{ .id = "cursorWordRightSelect", .weight = contrib_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | KeyMod.Shift | @backingInt(key_codes.KeyCode.RightArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorUp", cmd_cursorUp, &.{
        .{ .id = "cursorUp", .weight = core_weight, .when = &nav_overlay_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.UpArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorUpSelect", cmd_cursorUpSelect, &.{
        .{ .id = "cursorUpSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.UpArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorDown", cmd_cursorDown, &.{
        .{ .id = "cursorDown", .weight = core_weight, .when = &nav_overlay_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.DownArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorDownSelect", cmd_cursorDownSelect, &.{
        .{ .id = "cursorDownSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.DownArrow) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorPageUp", cmd_cursorPageUp, &.{
        .{ .id = "cursorPageUp", .weight = core_weight, .when = &nav_overlay_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.PageUp) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorPageUpSelect", cmd_cursorPageUpSelect, &.{
        .{ .id = "cursorPageUpSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.PageUp) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorPageDown", cmd_cursorPageDown, &.{
        .{ .id = "cursorPageDown", .weight = core_weight, .when = &nav_overlay_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.PageDown) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorPageDownSelect", cmd_cursorPageDownSelect, &.{
        .{ .id = "cursorPageDownSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.PageDown) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorHome", cmd_cursorLineStart, &.{
        .{ .id = "cursorHome", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Home) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorHomeSelect", cmd_cursorLineStartSelect, &.{
        .{ .id = "cursorHomeSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.Home) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorEnd", cmd_cursorLineEnd, &.{
        .{ .id = "cursorEnd", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.End) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorEndSelect", cmd_cursorLineEndSelect, &.{
        .{ .id = "cursorEndSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.End) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorTop", cmd_cursorTop, &.{
        .{ .id = "cursorTop", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Home) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorTopSelect", cmd_cursorTopSelect, &.{
        .{ .id = "cursorTopSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | KeyMod.Shift | @backingInt(key_codes.KeyCode.Home) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorBottom", cmd_cursorBottom, &.{
        .{ .id = "cursorBottom", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.End) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("cursorBottomSelect", cmd_cursorBottomSelect, &.{
        .{ .id = "cursorBottomSelect", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = KeyMod.CtrlCmd | KeyMod.Shift | @backingInt(key_codes.KeyCode.End) } },
    }),
    .{ .id = "scrollLeft", .run = cmd_scrollLeft },
    .{ .id = "scrollRight", .run = cmd_scrollRight },
    Editor.ShortcutAction.initWithKeybindings("lineBreakInsert", cmd_lineBreakInsert, &.{
        .{ .id = "lineBreakInsert", .weight = core_weight, .when = &nav_overlay_when, .bindings = .{
            .primary = @backingInt(key_codes.KeyCode.Enter),
            .secondary = &.{KeyMod.Shift | @backingInt(key_codes.KeyCode.Enter)},
        } },
    }),
    Editor.ShortcutAction.initWithKeybindings("tab", cmd_tab, &.{
        .{ .id = "tab", .weight = core_weight, .when = &tab_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Tab) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("outdent", cmd_outdent, &.{
        .{ .id = "outdent", .weight = core_weight, .when = &tab_when, .bindings = .{ .primary = KeyMod.Shift | @backingInt(key_codes.KeyCode.Tab) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("deleteLeft", cmd_deleteLeft, &.{
        .{ .id = "deleteLeft", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Backspace) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("deleteRight", cmd_deleteRight, &.{
        .{ .id = "deleteRight", .weight = core_weight, .when = &text_input_focus, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Delete) } },
    }),
    Editor.ShortcutAction.initWithKeybindings("editor.action.cancelSelection", cmd_editor_action_cancelSelection, &.{
        .{ .id = "editor.action.cancelSelection", .weight = core_weight, .when = &nav_overlay_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) } },
    }),
};

fn editorOf(context: *anyopaque) *Editor {
    return @ptrCast(@alignCast(context));
}

fn cmdFormatDocument(context: *anyopaque) anyerror!void {
    return editorOf(context).formatDocument();
}
fn cmdSave(context: *anyopaque) anyerror!void {
    return editorOf(context).requestSave(null);
}
fn cmdUndo(context: *anyopaque) anyerror!void {
    return editorOf(context).undo();
}
fn cmdRedo(context: *anyopaque) anyerror!void {
    return editorOf(context).redo();
}
fn cmdSelectAll(context: *anyopaque) anyerror!void {
    return editorOf(context).selectAll();
}
fn cmdExpandLineSelection(context: *anyopaque) anyerror!void {
    return editorOf(context).expandLineSelection();
}
fn cmdIndentLines(context: *anyopaque) anyerror!void {
    return editorOf(context).indentLines();
}

fn cmd_cursorLeft(context: *anyopaque) anyerror!void {
    return editorOf(context).moveLeft(false);
}
fn cmd_cursorLeftSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveLeft(true);
}
fn cmd_cursorRight(context: *anyopaque) anyerror!void {
    return editorOf(context).moveRight(false);
}
fn cmd_cursorRightSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveRight(true);
}
fn cmd_cursorWordLeft(context: *anyopaque) anyerror!void {
    return editorOf(context).moveWordLeft(false);
}
fn cmd_cursorWordLeftSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveWordLeft(true);
}
fn cmd_cursorWordRight(context: *anyopaque) anyerror!void {
    return editorOf(context).moveWordRight(false);
}
fn cmd_cursorWordRightSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveWordRight(true);
}
fn cmd_cursorUp(context: *anyopaque) anyerror!void {
    return editorOf(context).moveUp(false);
}
fn cmd_cursorUpSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveUp(true);
}
fn cmd_cursorDown(context: *anyopaque) anyerror!void {
    return editorOf(context).moveDown(false);
}
fn cmd_cursorDownSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveDown(true);
}
fn cmd_cursorPageUp(context: *anyopaque) anyerror!void {
    return editorOf(context).movePageUp(false);
}
fn cmd_cursorPageUpSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).movePageUp(true);
}
fn cmd_cursorPageDown(context: *anyopaque) anyerror!void {
    return editorOf(context).movePageDown(false);
}
fn cmd_cursorPageDownSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).movePageDown(true);
}
fn cmd_cursorLineStart(context: *anyopaque) anyerror!void {
    return editorOf(context).moveLineStart(false);
}
fn cmd_cursorLineStartSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveLineStart(true);
}
fn cmd_cursorLineEnd(context: *anyopaque) anyerror!void {
    return editorOf(context).moveLineEnd(false);
}
fn cmd_cursorLineEndSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveLineEnd(true);
}
fn cmd_cursorTop(context: *anyopaque) anyerror!void {
    return editorOf(context).moveDocStart(false);
}
fn cmd_cursorTopSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveDocStart(true);
}
fn cmd_cursorBottom(context: *anyopaque) anyerror!void {
    return editorOf(context).moveDocEnd(false);
}
fn cmd_cursorBottomSelect(context: *anyopaque) anyerror!void {
    return editorOf(context).moveDocEnd(true);
}
fn cmd_scrollLeft(context: *anyopaque) anyerror!void {
    _ = editorOf(context).scrollColumns(-2);
}
fn cmd_scrollRight(context: *anyopaque) anyerror!void {
    _ = editorOf(context).scrollColumns(2);
}

fn cmd_lineBreakInsert(context: *anyopaque) anyerror!void {
    return editorOf(context).newline();
}
fn cmd_tab(context: *anyopaque) anyerror!void {
    return editorOf(context).insertTab();
}
fn cmd_outdent(context: *anyopaque) anyerror!void {
    return editorOf(context).outdent();
}
fn cmd_deleteLeft(context: *anyopaque) anyerror!void {
    return editorOf(context).deleteLeft();
}
fn cmd_deleteRight(context: *anyopaque) anyerror!void {
    return editorOf(context).deleteRight();
}
fn cmd_editor_action_cancelSelection(context: *anyopaque) anyerror!void {
    return editorOf(context).cancelSelectionOrCursors();
}

fn cmdFind(context: *anyopaque) anyerror!void {
    const editor = editorOf(context);
    const start = editor.find_start_fn orelse return;
    return start(editor.find_context.?, false);
}

fn cmdStartFindReplace(context: *anyopaque) anyerror!void {
    const editor = editorOf(context);
    const start = editor.find_start_fn orelse return;
    return start(editor.find_context.?, true);
}

/// Port of EditorDecorationsCollection in codeEditorWidget.ts. The editor
/// address identifies the owning widget. Each collection replaces just its
/// own decoration IDs, even when two panes share the same model.
pub const EditorDecorationsCollection = struct {
    editor: *Editor,
    ids: []const u64 = &.{},

    pub fn getRange(self: *const @This(), index: usize) ?Range {
        const model = self.editor.getModel() orelse return null;
        if (index >= self.ids.len) return null;
        return model.getDecorationRange(self.ids[index]);
    }

    pub fn clear(self: *@This()) !void {
        if (self.ids.len != 0) try self.set(&.{});
    }

    pub fn set(self: *@This(), items: []const editorBrowser.Decoration) !void {
        const model = self.editor.getModel() orelse return;
        const a = model.getAllocator();
        const deltas = try a.alloc(@import("../../../common/model.zig").ModelDeltaDecoration, items.len);
        defer a.free(deltas);
        for (items, deltas) |item, *delta| delta.* = .{
            .range = item.range,
            .options = @constCast(@import("terminalModelDecorations.zig").decorationOptions(item.kind, item.show_in_overview_ruler)),
        };
        const next = try model.deltaDecorations(self.ids, deltas, @intFromPtr(self.editor));
        a.free(self.ids);
        self.ids = next;
    }
};
