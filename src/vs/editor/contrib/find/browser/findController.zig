// Terminal controller for the find contribution.
//
// Upstream `findController.ts` registers editor contributions and a large set
// of actions and keybindings. The TUI has no keybinding registry or editor
// contribution host yet, so this controller owns the state, the find model and
// the widget, exposes the commands the app calls (start, replace, close) and
// forwards decoration changes to the view.

const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const std = @import("std");
const Allocator = std.mem.Allocator;

const editorBrowser = @import("../../../browser/editorBrowser.zig");
const FindReplaceState = @import("./findState.zig").FindReplaceState;
const FindModel = @import("./findModel.zig").FindModel;
const FindWidget = @import("./findWidget.zig").FindWidget;
const FindWidgetTheme = @import("./findWidget.zig").Theme;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Range = @import("../../../common/core/range.zig").Range;
const ModelChange = @import("../../../common/editorCommon.zig").IModelChangedEvent;
const WindowQueue = @import("../../../../base/common/windowDispatch.zig").Queue;

/// The decoration sink. The controller does not depend on the TUI view type;
/// the app can point it at a model-decoration sink.
pub const DecorationSink = struct {
    context: ?*anyopaque = null,
    set: ?*const fn (context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void = null,
};

const EditorFindOptions = @import("../../../common/config/editorOptions.zig").EditorFindOptions;
const strings = @import("../../../../base/common/strings.zig");
pub const SeedSearchString = EditorFindOptions.SeedSearchString;
pub const AutoFindInSelection = EditorFindOptions.AutoFindInSelection;

const ContributionView = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const IColorTheme = @import("../../../../platform/theme/common/themeService.zig").IColorTheme;

pub const FindController = struct {
    pub const ID = "editor.contrib.findController";
    allocator: Allocator,
    editor: *Editor,
    state: *FindReplaceState,
    seed_search_string_from_selection: SeedSearchString = .always,
    auto_find_in_selection: AutoFindInSelection = .never,
    model: *FindModel,
    model_attached: bool = true,
    will_change_listener: usize = undefined,
    did_change_listener: usize = undefined,
    window: ?*WindowQueue = null,
    cursor_move_on_type: bool = true,
    find_widget: *FindWidget,
    sink: DecorationSink,
    state_listener: usize = undefined,
    match_picker: ?*MatchPicker = null,
    mounted_view: ?*ContributionView = null,
    view_listener: ?usize = null,
    theme_listener: ?usize = null,
    window_listener: ?usize = null,

    pub fn init(allocator: Allocator, editor: *Editor, sink: DecorationSink) !*FindController {
        const self = try allocator.create(FindController);
        errdefer allocator.destroy(self);

        const state = try allocator.create(FindReplaceState);
        errdefer allocator.destroy(state);
        state.* = FindReplaceState.init(allocator);
        errdefer state.deinit();

        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .state = state,
            .model = undefined,
            .find_widget = undefined,
            .sink = sink,
        };

        self.model_attached = editor.hasModel();
        const notify_fn: ?*const fn (context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void =
            if (sink.set != null) onDecorationsChanged else null;
        if (self.model_attached) self.model = try FindModel.init(allocator, editor, state, notify_fn, self);
        errdefer if (self.model_attached) self.model.deinit();
        self.find_widget = try FindWidget.init(allocator, state, if (self.model_attached) self.model else null);
        errdefer self.find_widget.deinit();

        self.find_widget.close_context = self;
        self.find_widget.on_close = onClose;
        self.will_change_listener = try editor.on_will_change_model.listen(self, onWillChangeModel);
        errdefer editor.on_will_change_model.unlisten(self.will_change_listener);
        self.did_change_listener = try editor.on_did_change_model.listen(self, onDidChangeModel);
        errdefer editor.on_did_change_model.unlisten(self.did_change_listener);
        self.state_listener = try state.on_find_replace_state_change.listen(self, onStateChanged);

        return self;
    }

    pub fn create(editor: *Editor) !*FindController {
        // Default controller lets `FindDecorations` own its `TextModel`
        // decorations directly via `deltaDecorations` and O(1) option updates.
        const self = try init(editor.allocator, editor, .{});
        errdefer self.deinit();
        self.view_listener = try (try ViewBinding.ensure(editor)).changed.listen(self, onView);
        self.window_listener = try editor.on_did_change_window.listen(self, onWindow);
        self.theme_listener = try editor.on_did_change_color_theme.listen(self, onTheme);
        if (editor.window_queue) |window| self.attachWindow(window);
        try onView(ViewBinding.currentView(editor), self);
        return self;
    }

    pub const dispose = deinit;

    fn onView(target: ?*ContributionView, self: *FindController) !void {
        self.unmount();
        const view = target orelse return;
        const overlay = self.find_widget.interface();
        try view.addOverlayWidget(overlay);
        errdefer view.removeOverlayWidget(overlay.get_id(overlay.context)) catch {};
        try view.addConfigurationListener(.{ .context = self, .notify = onConfiguration });
        self.mounted_view = view;
        self.find_widget.layout_context = self;
        self.find_widget.on_layout = requestRender;
        self.editor.setFindController(self, startFromContext);
        self.applyConfiguration(view.terminal_view_host.options.get(.find));
        self.setTheme(@import("findWidget.zig").resolveTheme(view.themeColors()));
        if (self.editor.hasModel()) self.find_widget.attachViewZones(self.editor, view.terminal_view_host, view.viewZones());
    }

    fn unmount(self: *FindController) void {
        const view = self.mounted_view orelse return;
        self.mounted_view = null;
        self.find_widget.detachViewZones();
        const overlay = self.find_widget.interface();
        view.removeOverlayWidget(overlay.get_id(overlay.context)) catch {};
        view.removeConfigurationListener(.{ .context = self, .notify = onConfiguration });
        self.find_widget.layout_context = null;
        self.find_widget.on_layout = null;
        self.editor.setFindController(null, null);
    }

    fn onConfiguration(context: *anyopaque, event: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent) void {
        const self: *FindController = @ptrCast(@alignCast(context));
        if (event.hasChanged(.find)) self.applyConfiguration(self.mounted_view.?.terminal_view_host.options.get(.find));
    }

    fn requestRender(context: ?*anyopaque) void {
        const self: *FindController = @ptrCast(@alignCast(context orelse return));
        if (self.mounted_view) |view| view.layoutOverlayWidget(self.find_widget.interface());
    }

    fn onWindow(window: *WindowQueue, self: *FindController) !void {
        self.attachWindow(window);
    }

    fn onTheme(theme: ?IColorTheme, self: *FindController) !void {
        if (self.mounted_view != null) self.setTheme(@import("findWidget.zig").resolveTheme(theme));
    }

    fn disposeModel(self: *FindController) void {
        self.hideMatchPicker();
        if (!self.model_attached) return;
        self.model_attached = false;
        self.find_widget.model = null;
        self.model.deinit();
        self.model = undefined;
        if (self.sink.set) |set| set(self.sink.context, &.{});
    }

    fn onWillChangeModel(change: ModelChange, self: *FindController) !void {
        if (change.newModelUrl == null) self.find_widget.focused = false;
        self.find_widget.onModelDetached();
        if (self.mounted_view != null) self.find_widget.detachViewZones();
        self.disposeModel();
    }

    fn onDidChangeModel(_: ModelChange, self: *FindController) !void {
        self.state.change(.{ .search_scope = .none }, false, false);
        self.state.changeMatchInfo(0, 0, null, true);
        if (!self.editor.hasModel()) return;
        const notify_fn: ?*const fn (context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void =
            if (self.sink.set != null) onDecorationsChanged else null;
        self.model = try FindModel.init(self.allocator, self.editor, self.state, notify_fn, self);
        self.model_attached = true;
        self.model.cursor_move_on_type = self.cursor_move_on_type;
        self.find_widget.model = self.model;
        if (self.window) |window| self.model.attachWindow(window);
        if (self.mounted_view) |view| self.find_widget.attachViewZones(self.editor, view.terminal_view_host, view.viewZones());
        self.find_widget.onModelAttached();
    }

    pub fn deinit(self: *FindController) void {
        self.unmount();
        if (self.view_listener) |id| if (ViewBinding.get(self.editor)) |binding| binding.changed.unlisten(id);
        if (self.window_listener) |id| self.editor.on_did_change_window.unlisten(id);
        if (self.theme_listener) |id| self.editor.on_did_change_color_theme.unlisten(id);
        self.state.on_find_replace_state_change.unlisten(self.state_listener);
        self.editor.setFindWidgetVisible(false);
        self.editor.on_will_change_model.unlisten(self.will_change_listener);
        self.editor.on_did_change_model.unlisten(self.did_change_listener);
        self.disposeModel();
        self.find_widget.deinit();
        self.state.deinit();
        self.allocator.destroy(self.state);
        self.allocator.destroy(self);
    }

    fn onStateChanged(event: @import("findState.zig").FindReplaceStateChangedEvent, self: *FindController) !void {
        if (event.is_revealed) {
            self.editor.setFindWidgetVisible(self.state.is_revealed);
            if (!self.state.is_revealed) self.hideMatchPicker();
        }
    }

    fn hideMatchPicker(self: *FindController) void {
        if (self.match_picker) |picker| picker.service.hideSession(picker);
    }

    fn showMatchPicker(self: *FindController, service: QuickInput.IQuickInputService) !void {
        self.hideMatchPicker();
        const picker = try self.allocator.create(MatchPicker);
        picker.* = .{ .controller = self, .service = service };
        const prompt = try std.fmt.bufPrint(&picker.prompt, "Type a number to go to a specific match (between 1 and {d})", .{self.state.matches_count});
        self.match_picker = picker;
        errdefer if (self.match_picker == picker) {
            self.match_picker = null;
            self.allocator.destroy(picker);
        };
        try service.showSession(.{ .placeholder = prompt, .free_input = true }, .{
            .context = picker,
            .on_accept = MatchPicker.accept,
            .on_hide = MatchPicker.hide,
            .on_value = MatchPicker.changed,
        });
    }

    pub fn widget(self: *FindController) *FindWidget {
        return self.find_widget;
    }

    pub fn applyConfiguration(self: *FindController, options: EditorFindOptions) void {
        self.cursor_move_on_type = options.cursor_move_on_type;
        if (self.model_attached) self.model.cursor_move_on_type = options.cursor_move_on_type;
        self.setSeedSearchStringFromSelection(options.seed_search_string_from_selection);
        self.setAutoFindInSelection(options.auto_find_in_selection);
        self.state.loop = options.loop;
        self.find_widget.setAddExtraSpaceOnTop(options.add_extra_space_on_top);
        self.find_widget.setFindOnType(options.find_on_type);
        self.find_widget.setCloseOnResult(options.close_on_result);
        self.find_widget.setHistorySettings(options.history == .workspace, options.replace_history == .workspace);
    }

    /// Applies the host-resolved terminal colors to the find bar.
    pub fn setTheme(self: *FindController, theme: FindWidgetTheme) void {
        self.find_widget.setTheme(theme);
    }

    pub fn isOpen(self: *const FindController) bool {
        return self.state.is_revealed;
    }

    /// Ctrl-F: opens the bar, or refocuses its input when it is already open
    /// (upstream `StartFindAction` focuses rather than closing).
    /// Callback form used by the editor keybinding host.
    pub fn startFromContext(context: *anyopaque, replace: bool) anyerror!void {
        const self: *FindController = @ptrCast(@alignCast(context));
        if (replace) return self.startReplace();
        return self.startFind();
    }

    pub fn startFind(self: *FindController) !void {
        if (!self.model_attached) return;
        try self.open(false);
        try self.focusInput(false);
    }

    pub fn startReplace(self: *FindController) !void {
        if (!self.model_attached) return;
        if (self.editor.isReadOnly()) return self.startFind();
        try self.open(true);
        try self.focusInput(self.state.is_replace_revealed);
    }

    // FindController._start transfers focus after seeding the query. The
    // next key can arrive in the same terminal read, before presentation.
    fn focusInput(self: *FindController, replace: bool) !void {
        const focused = if (replace) self.find_widget.focusReplaceInput() else self.find_widget.focusFindInput();
        if (focused) return;
        const view = self.mounted_view orelse return;
        if (view.isMounted()) try view.refresh();
    }

    pub fn setSeedSearchStringFromSelection(self: *FindController, mode: SeedSearchString) void {
        self.seed_search_string_from_selection = mode;
    }

    pub fn setAutoFindInSelection(self: *FindController, mode: AutoFindInSelection) void {
        self.auto_find_in_selection = mode;
    }

    pub fn saveViewState(self: *FindController) @import("findWidget.zig").FindWidgetViewState {
        return self.find_widget.getViewState();
    }

    pub fn restoreViewState(self: *FindController, state: ?@import("findWidget.zig").FindWidgetViewState) void {
        self.find_widget.setViewState(state);
    }

    pub fn open(self: *FindController, requested_replace: bool) !void {
        if (!self.model_attached) return;
        const replace = requested_replace and !self.editor.isReadOnly();
        if (self.state.is_revealed) {
            if (replace) {
                self.find_widget.toggleReplace();
            } else {
                self.find_widget.open();
            }
            return;
        }

        // Anchor the search before seeding the query: seeding runs an
        // incremental search, and re-anchoring afterwards would skip past the
        // first match. A selection is itself a match, so anchor at its start.
        const selection = self.editor.modelSelection();
        if (selection.isEmpty()) {
            self.model.getDecorations().setStartPosition(self.editor.modelCursorPosition());
        } else {
            self.model.getDecorations().setStartPosition(selection.getStartPosition());
        }

        if (!replace and !self.state.is_revealed) {
            // Upstream `_start` hides the replace row unless the caller forces
            // it; reopening find after a replace session starts find-only.
            self.state.change(.{ .is_replace_revealed = false }, false, false);
        }
        if (self.state.search_string.len == 0 and
            self.seed_search_string_from_selection != .never)
        {
            if (!selection.isEmpty() and selection.startLineNumber == selection.endLineNumber) {
                const text = try self.editor.model.getValueInRange(.{
                    .startLineNumber = selection.startLineNumber,
                    .startColumn = selection.startColumn,
                    .endLineNumber = selection.endLineNumber,
                    .endColumn = selection.endColumn,
                }, null);
                defer text.deinit();
                if (text.items.len > 0 and text.items.len < 524288) {
                    if (self.state.isRegex()) {
                        var escaped = try strings.escapeRegExpCharacters(self.allocator, text.items);
                        defer escaped.deinit(self.allocator);
                        try self.find_widget.find_input.setValue(escaped.items);
                    } else {
                        try self.find_widget.find_input.setValue(text.items);
                    }
                }
            } else if (selection.isEmpty() and self.seed_search_string_from_selection == .always) {
                if (self.editor.model.getWordAtPosition(selection.getStartPosition())) |word_value| {
                    var word = word_value;
                    defer word.deinit();
                    if (word.word.items.len > 0 and word.word.items.len < 524288) {
                        if (self.state.isRegex()) {
                            var escaped = try strings.escapeRegExpCharacters(self.allocator, word.word.items);
                            defer escaped.deinit(self.allocator);
                            try self.find_widget.find_input.setValue(escaped.items);
                        } else {
                            try self.find_widget.find_input.setValue(word.word.items);
                        }
                    }
                }
            }
        }

        const multi_line = selection.startLineNumber != selection.endLineNumber;
        const use_scope = !selection.isEmpty() and
            (self.auto_find_in_selection == .always or
                (self.auto_find_in_selection == .multiline and multi_line));
        if (use_scope) {
            const ranges = [_]Range{Range.init(
                selection.startLineNumber,
                selection.startColumn,
                selection.endLineNumber,
                selection.endColumn,
            )};
            self.state.change(.{ .search_scope = .{ .ranges = &ranges } }, true, true);
        } else if (self.auto_find_in_selection == .never) {
            self.state.change(.{ .search_scope = .none }, true, true);
        }

        if (replace) {
            self.find_widget.openReplace();
        } else {
            self.find_widget.open();
        }
        try self.model.research(true, .unset);
    }

    pub fn close(self: *FindController) void {
        self.find_widget.close();
    }

    pub fn attachWindow(self: *FindController, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
        self.window = window;
        if (self.model_attached) self.model.attachWindow(window);
        self.find_widget.attachWindow(window);
    }

    fn onClose(context: ?*anyopaque) void {
        const self: *FindController = @ptrCast(@alignCast(context orelse return));
        if (self.sink.set) |set| {
            set(self.sink.context, &.{});
        } else if (self.model_attached) {
            self.model.getDecorations().clearDecorations();
        }
        if (self.mounted_view) |view| view.focusEditor();
    }

    fn onDecorationsChanged(context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void {
        const self: *FindController = @ptrCast(@alignCast(context orelse return));
        if (self.sink.set) |set| set(self.sink.context, decorations);
    }
};

const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const platform_actions = @import("../../../../platform/actions/common/actions.zig");

pub const editor_actions = [_]platform_actions.Action2{
    EditorCommand.action(.{ .id = "actions.find", .title = "Find" }, false, startFindAction),
    EditorCommand.action(.{ .id = "editor.action.startFindReplaceAction", .title = "Replace" }, false, startReplaceAction),
    find_with_args_action,
    go_to_match_action,
    findAction("actions.findWithSelection", "Find with Selection", .with_selection, true),
    findAction("editor.action.nextMatchFindAction", "Find Next", .next, true),
    findAction("editor.action.previousMatchFindAction", "Find Previous", .previous, true),
    findAction("editor.action.nextSelectionMatchFindAction", "Find Next Selection", .next_selection, true),
    findAction("editor.action.previousSelectionMatchFindAction", "Find Previous Selection", .previous_selection, true),
    findAction("editor.action.selectAllMatches", "Select All Matches", .select_all, false),
    findAction("editor.action.replaceOne", "Replace One", .replace, false),
    findAction("editor.action.replaceAll", "Replace All", .replace_all, false),
    findAction("closeFindWidget", "Close Find Widget", .close, false),
    findAction("toggleFindCaseSensitive", "Toggle Find Case Sensitive", .case_sensitive, false),
    findAction("toggleFindWholeWord", "Toggle Find Whole Word", .whole_word, false),
    findAction("toggleFindRegex", "Toggle Find Regex", .regex, false),
    findAction("toggleFindInSelection", "Toggle Find in Selection", .scope, false),
    findAction("togglePreserveCase", "Toggle Preserve Case", .preserve_case, false),
};

fn startFindAction(editor: ICodeEditor) !void {
    if (editor.getContribution(FindController)) |controller| try controller.startFind();
}

fn startReplaceAction(editor: ICodeEditor) !void {
    if (editor.getContribution(FindController)) |controller| try controller.startReplace();
}

const FindOperation = enum {
    with_selection,
    next,
    previous,
    next_selection,
    previous_selection,
    select_all,
    replace,
    replace_all,
    close,
    case_sensitive,
    whole_word,
    regex,
    scope,
    preserve_case,
};

const key_codes = @import("../../../../base/common/keyCodes.zig");
const keybindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const editor_focus = contextkey.Expr{ .Defined = "editorTextFocus" };

fn findAction(comptime id: []const u8, comptime label: []const u8, comptime operation: FindOperation, comptime f1: bool) platform_actions.Action2 {
    var descriptor = EditorCommand.action(.{ .id = id, .title = label }, operation == .replace or operation == .replace_all, struct {
        fn run(editor: ICodeEditor) !void {
            const controller = editor.getContribution(FindController) orelse return;
            if (!controller.model_attached) return;
            try execute(controller, operation);
        }
    }.run);
    descriptor.f1 = f1;
    const key: ?keybindings.IKeybindings = switch (operation) {
        .next => .{ .primary = @backingInt(key_codes.KeyCode.F3), .mac = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyG), .secondary = &.{@backingInt(key_codes.KeyCode.F3)} } },
        .previous => .{ .primary = key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F3), .mac = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyG), .secondary = &.{key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F3)} } },
        .next_selection => .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.F3) },
        .previous_selection => .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.F3) },
        else => null,
    };
    descriptor.keybindings = if (key) |binding| &.{.{ .id = id, .weight = @backingInt(keybindings.KeybindingWeight.EditorContrib), .when = &editor_focus, .bindings = binding }} else &.{};
    return descriptor;
}

fn seedSelection(controller: *FindController, multiline: bool) !void {
    const selection = controller.editor.getSelection();
    const model = controller.editor.model;
    if (!selection.isEmpty() and (multiline or selection.startLineNumber == selection.endLineNumber)) {
        const text = try model.getValueInRange(Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn), null);
        defer text.deinit();
        try setSearchString(controller, text.items);
    } else if (selection.isEmpty()) {
        if (model.getWordAtPosition(selection.getPosition())) |word_value| {
            var word = word_value;
            defer word.deinit();
            try setSearchString(controller, word.word.items);
        }
    }
}

fn setSearchString(controller: *FindController, text: []const u8) !void {
    if (text.len == 0 or text.len >= 524288) return;
    if (controller.state.isRegex()) {
        var escaped = try strings.escapeRegExpCharacters(controller.allocator, text);
        defer escaped.deinit(controller.allocator);
        try controller.find_widget.find_input.setValue(escaped.items);
    } else try controller.find_widget.find_input.setValue(text);
}

fn execute(controller: *FindController, operation: FindOperation) !void {
    const widget = controller.find_widget;
    const state = controller.state;
    switch (operation) {
        .with_selection, .next, .previous, .next_selection, .previous_selection => {
            const was_focused = widget.focused;
            const was_visible = controller.isOpen();
            if (operation == .with_selection or operation == .next_selection or operation == .previous_selection) {
                try seedSelection(controller, operation == .with_selection);
            }
            if (!was_visible) {
                try controller.open(false);
                widget.focused = false;
            }
            if (operation == .with_selection) {
                widget.focused = was_focused;
                return;
            }
            if (operation == .next or operation == .next_selection) try controller.model.moveToNextMatch() else try controller.model.moveToPrevMatch();
            controller.editor.pushUndoStop();
            if (widget.close_on_result and was_visible and was_focused and state.current_match != null) controller.close();
        },
        .select_all => if (controller.isOpen()) {
            try controller.model.selectAllMatches();
            widget.focused = false;
        },
        .replace => if (controller.isOpen()) try controller.model.replace(),
        .replace_all => if (controller.isOpen()) try controller.model.replaceAll(),
        .close => if (controller.isOpen()) controller.close(),
        .case_sensitive => state.change(.{ .match_case = !state.matchCase() }, false, true),
        .whole_word => state.change(.{ .whole_word = !state.wholeWord() }, false, true),
        .regex => state.change(.{ .is_regex = !state.isRegex() }, false, true),
        .scope => widget.toggleSearchScope(),
        .preserve_case => state.change(.{ .preserve_case = !state.preserveCase() }, false, true),
    }
}

const QuickInput = @import("../../../../platform/quickinput/common/quickInput.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const CommandArgument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
const ModelDecorations = @import("../../../browser/widget/codeEditor/terminalModelDecorations.zig");
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const find_visible = contextkey.Expr{ .Defined = "findWidgetVisible" };

fn getController(accessor: Accessor) !?*FindController {
    const editors = try accessor.get(@import("../../../browser/services/codeEditorService.zig").code_editor_service_id);
    const editor = editors.getFocusedCodeEditor() orelse editors.getActiveCodeEditor() orelse return null;
    const controller = editor.getContribution(FindController) orelse return null;
    return if (controller.model_attached) controller else null;
}

const find_with_args_action: platform_actions.Action2 = .{
    .command = .{ .id = "editor.actions.findWithArgs", .title = "Find with Arguments" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor) !void {
            if (try getController(accessor)) |controller| try controller.startFind();
        }
    }.run,
    .run_with_argument_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor, argument: CommandArgument) !void {
            const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
            const controller = try getController(accessor) orelse return;
            if (args.len == 0 or args[0] == .null) return controller.startFind();
            if (args[0] != .object) return error.InvalidCommandArgument;
            const object = args[0].object;
            const read = struct {
                fn string(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
                    const value = obj.get(key) orelse return null;
                    return if (value == .string) value.string else null;
                }
                fn boolean(obj: std.json.ObjectMap, key: []const u8) ?bool {
                    const value = obj.get(key) orelse return null;
                    return if (value == .bool) value.bool else null;
                }
            };
            var change: @import("findState.zig").NewState = .{
                .search_string = read.string(object, "searchString"),
                .replace_string = read.string(object, "replaceString"),
                .is_revealed = true,
                .is_regex = read.boolean(object, "isRegex"),
                .match_case = read.boolean(object, "isCaseSensitive"),
                .whole_word = read.boolean(object, "matchWholeWord"),
                .preserve_case = read.boolean(object, "preserveCase"),
            };
            change.is_replace_revealed = (change.replace_string != null or controller.state.is_revealed and controller.state.is_replace_revealed) and !controller.editor.isReadOnly();
            const selections = try controller.editor.getSelections();
            defer controller.allocator.free(selections);
            const ranges = try controller.allocator.alloc(Range, selections.len);
            defer controller.allocator.free(ranges);
            var count: usize = 0;
            for (selections) |selection| {
                if (selection.isEmpty()) continue;
                ranges[count] = Range.init(selection.startLineNumber, selection.startColumn, selection.endLineNumber, selection.endColumn);
                count += 1;
            }
            const selection = controller.editor.getSelection();
            const use_scope = read.boolean(object, "findInSelection") orelse false;
            if (count != 0 and (use_scope or controller.auto_find_in_selection == .always or (controller.auto_find_in_selection == .multiline and selection.startLineNumber != selection.endLineNumber))) {
                change.search_scope = .{ .ranges = ranges[0..count] };
            }
            controller.model.getDecorations().setStartPosition(selection.getStartPosition());
            if (change.search_string == null and controller.state.search_string.len == 0 and controller.seed_search_string_from_selection != .never) {
                try seedSelection(controller, false);
            }
            controller.state.change(change, false, true);
            controller.find_widget.open();
            try controller.model.research(false, .unset);
            try controller.focusInput(false);
        }
    }.run,
};

const go_to_match_action: platform_actions.Action2 = .{
    .command = .{ .id = "editor.action.goToMatchFindAction", .title = "Go to Match...", .precondition = &find_visible },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor) !void {
            const controller = try getController(accessor) orelse return;
            if (!controller.isOpen()) return;
            if (controller.state.matches_count == 0) {
                const notification = @import("../../../../platform/notification/common/notification.zig");
                (try accessor.get(notification.notification_service_id)).warn(.{ .text = "No matches. Try searching for something else." });
                return;
            }
            try controller.showMatchPicker((try accessor.get(QuickInput.quick_input_service_id)).*);
        }
    }.run,
};

const MatchPicker = struct {
    controller: *FindController,
    service: QuickInput.IQuickInputService,
    prompt: [128]u8 = undefined,
    validation: [128]u8 = undefined,

    fn parse(value: []const u8, count: usize) ?usize {
        const number = std.fmt.parseInt(i64, std.mem.trim(u8, value, " \t"), 10) catch return null;
        if (number == 0 or @abs(number) > count) return null;
        return if (number > 0) @intCast(number - 1) else count - @as(usize, @intCast(@abs(number)));
    }

    fn preview(self: *MatchPicker, value: []const u8) bool {
        const controller = self.controller;
        const model = controller.editor.getModel() orelse return false;
        const index = parse(value, controller.state.matches_count) orelse {
            const message = std.fmt.bufPrint(&self.validation, "Please type a number between 1 and {d}", .{controller.state.matches_count}) catch "";
            _ = self.service.updateSession(self, .{ .validation_message = message }) catch false;
            ModelDecorations.setFindMatchPreview(model, null) catch {};
            return false;
        };
        _ = self.service.updateSession(self, .{ .validation_message = "" }) catch false;
        controller.model.moveToMatch(index) catch return false;
        ModelDecorations.setFindMatchPreview(model, controller.state.current_match) catch {};
        return true;
    }

    fn changed(context: *anyopaque, value: []const u8) void {
        const self: *MatchPicker = @ptrCast(@alignCast(context));
        _ = self.preview(value);
    }

    fn accept(context: *anyopaque, value: []const u8, _: []const []const u8) void {
        const self: *MatchPicker = @ptrCast(@alignCast(context));
        if (self.preview(value)) self.service.hideSession(self);
    }

    fn hide(context: *anyopaque) void {
        const self: *MatchPicker = @ptrCast(@alignCast(context));
        const controller = self.controller;
        if (controller.editor.getModel()) |model| ModelDecorations.setFindMatchPreview(model, null) catch {};
        if (controller.match_picker == self) controller.match_picker = null;
        controller.allocator.destroy(self);
    }
};
