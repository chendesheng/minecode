// Terminal controller for the find contribution.
//
// Upstream `findController.ts` registers editor contributions and a large set
// of actions and keybindings. The TUI has no keybinding registry or editor
// contribution host yet, so this controller owns the state, the find model and
// the widget, exposes the commands the app calls (start, replace, close) and
// forwards decoration changes to the view.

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

        self.model = try FindModel.init(allocator, editor, state, onDecorationsChanged, self);
        errdefer self.model.deinit();
        self.find_widget = try FindWidget.init(allocator, state, self.model);
        errdefer self.find_widget.deinit();

        self.find_widget.close_context = self;
        self.find_widget.on_close = onClose;
        self.will_change_listener = try editor.on_will_change_model.listen(self, onWillChangeModel);
        errdefer editor.on_will_change_model.unlisten(self.will_change_listener);
        self.did_change_listener = try editor.on_did_change_model.listen(self, onDidChangeModel);

        return self;
    }

    /// The widget owns the contribution; the model-bound search and its
    /// decorations follow the model change events. Native view adapters only
    /// mount and unmount the retained FindWidget.
    pub fn getOrCreate(editor: *Editor) !*FindController {
        if (editor.getContribution(FindController)) |find| return find;
        const self = try init(editor.allocator, editor, .{ .context = editor, .set = setModelDecorations });
        errdefer self.deinit();
        try editor.registerOwnedContribution(FindController, self, deinit);
        return self;
    }

    fn setModelDecorations(context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void {
        const editor: *Editor = @ptrCast(@alignCast(context orelse return));
        const model = editor.getModel() orelse return;
        @import("../../../browser/widget/codeEditor/terminalModelDecorations.zig").replaceModelDecorationsFor(model, 1, decorations) catch {};
    }

    fn disposeModel(self: *FindController) void {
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
        self.disposeModel();
    }

    fn onDidChangeModel(_: ModelChange, self: *FindController) !void {
        self.state.change(.{ .search_scope = .none }, false, false);
        self.state.changeMatchInfo(0, 0, null, true);
        if (!self.editor.hasModel()) return;
        self.model = try FindModel.init(self.allocator, self.editor, self.state, onDecorationsChanged, self);
        self.model_attached = true;
        self.model.cursor_move_on_type = self.cursor_move_on_type;
        self.find_widget.model = self.model;
        if (self.window) |window| self.model.attachWindow(window);
        self.find_widget.onModelAttached();
    }

    pub fn deinit(self: *FindController) void {
        self.editor.on_will_change_model.unlisten(self.will_change_listener);
        self.editor.on_did_change_model.unlisten(self.did_change_listener);
        self.disposeModel();
        self.find_widget.deinit();
        self.state.deinit();
        self.allocator.destroy(self.state);
        self.allocator.destroy(self);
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
        if (self.state.is_revealed) {
            self.find_widget.open();
            return;
        }
        try self.open(false);
    }

    pub fn startReplace(self: *FindController) !void {
        if (!self.model_attached) return;
        if (self.editor.isReadOnly()) return self.startFind();
        if (!self.state.is_revealed) {
            try self.open(true);
        } else {
            self.find_widget.toggleReplace();
        }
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
                        defer escaped.deinit();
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
                            defer escaped.deinit();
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
        if (self.sink.set) |set| set(self.sink.context, &.{});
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
};

fn startFindAction(editor: *Editor) !void {
    if (editor.getContribution(FindController)) |controller| try controller.startFind();
}

fn startReplaceAction(editor: *Editor) !void {
    if (editor.getContribution(FindController)) |controller| try controller.startReplace();
}
