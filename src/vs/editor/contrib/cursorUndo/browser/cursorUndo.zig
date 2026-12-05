// Port of the cursor undo/redo state machine from
// `src/vs/editor/contrib/cursorUndo/browser/cursorUndo.ts`.
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;

const Selection = @import("../../../common/core/selection.zig").Selection;
const editor_extensions = @import("../../../browser/editorExtensions.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ChangeListener = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").ChangeListener;
const actions = @import("../../../../platform/actions/common/actions.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");

const CursorState = struct {
    selections: []Selection,

    fn equals(self: CursorState, other: CursorState) bool {
        if (self.selections.len != other.selections.len) return false;
        for (self.selections, other.selections) |a, b| {
            if (!a.equalsSelection(&b)) return false;
        }
        return true;
    }
};

const StackElement = struct {
    cursor_state: CursorState,
    scroll_top: usize = 0,
    scroll_left: usize = 0,
};

pub const CursorUndoRedoController = struct {
    pub const ID = "editor.contrib.cursorUndoRedoController";
    editor: ?*Editor = null,
    model_listener: ?usize = null,
    cursor_listener: ?usize = null,
    allocator: Allocator,
    undo_stack: std.ArrayList(StackElement),
    redo_stack: std.ArrayList(StackElement),
    is_cursor_undo_redo: bool = false,

    pub fn registerFactory(editor: *Editor) !void {
        try editor.registerContributionFactory(.{ .id = ID, .instantiation = .eager, .context = editor, .instantiate = instantiate });
    }

    fn instantiate(context: *anyopaque) !void {
        const editor: *Editor = @ptrCast(@alignCast(context));
        const self = try editor.allocator.create(CursorUndoRedoController);
        self.* = init(editor.allocator);
        self.editor = editor;
        errdefer self.dispose();
        self.model_listener = try editor.on_will_change_model.listen(self, onModelChanged);
        self.cursor_listener = try editor.on_did_change_cursor_selection.listen(self, onSelectionChanged);
        editor.addWorkingCopyContentListener(self.contentListener());
        try editor.registerOwnedContribution(CursorUndoRedoController, self, dispose);
    }

    fn contentListener(self: *CursorUndoRedoController) ChangeListener {
        return .{ .context = self, .callback = contentChanged };
    }

    fn contentChanged(context: *anyopaque) void {
        const self: *CursorUndoRedoController = @ptrCast(@alignCast(context));
        self.clear();
    }

    fn onModelChanged(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *CursorUndoRedoController) !void {
        self.clear();
    }

    fn onSelectionChanged(event: @import("../../../common/cursorEvents.zig").ICursorSelectionChangedEvent, self: *CursorUndoRedoController) !void {
        const old = event.oldSelections orelse return;
        if (self.is_cursor_undo_redo or event.oldModelVersionId != event.modelVersionId) return;
        const editor = self.editor orelse return;
        try self.record(old, editor.scrollTop(), editor.scrollLeft());
    }

    fn clear(self: *CursorUndoRedoController) void {
        freeStack(&self.undo_stack, self.allocator);
        freeStack(&self.redo_stack, self.allocator);
    }

    fn dispose(self: *CursorUndoRedoController) void {
        if (self.editor) |editor| {
            if (self.model_listener) |id| editor.on_will_change_model.unlisten(id);
            if (self.cursor_listener) |id| editor.on_did_change_cursor_selection.unlisten(id);
            editor.removeWorkingCopyContentListener(self.contentListener());
        }
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    fn apply(self: *CursorUndoRedoController, redo: bool) !void {
        const editor = self.editor orelse return;
        if (!editor.hasModel()) return;
        const source = if (redo) &self.redo_stack else &self.undo_stack;
        const destination = if (redo) &self.undo_stack else &self.redo_stack;
        if (source.items.len == 0) return;
        const current = try editor.getSelections();
        defer self.allocator.free(current);
        try self.pushState(destination, current, editor.scrollTop(), editor.scrollLeft());
        const element = source.pop().?;
        defer self.allocator.free(element.cursor_state.selections);
        self.is_cursor_undo_redo = true;
        defer self.is_cursor_undo_redo = false;
        try editor.setSelections(element.cursor_state.selections);
        _ = editor.setScrollTop(element.scroll_top);
        _ = editor.setScrollLeft(element.scroll_left);
    }

    pub fn init(allocator: Allocator) CursorUndoRedoController {
        return .{
            .allocator = allocator,
            .undo_stack = .empty,
            .redo_stack = .empty,
        };
    }

    pub fn deinit(self: *CursorUndoRedoController) void {
        freeStack(&self.undo_stack, self.allocator);
        freeStack(&self.redo_stack, self.allocator);
        self.undo_stack.deinit(self.allocator);
        self.redo_stack.deinit(self.allocator);
    }

    fn freeStack(stack: *std.ArrayList(StackElement), allocator: Allocator) void {
        for (stack.items) |element| allocator.free(element.cursor_state.selections);
        stack.clearRetainingCapacity();
    }

    fn cloneSelections(allocator: Allocator, selections: []const Selection) ![]Selection {
        const copy = try allocator.alloc(Selection, selections.len);
        @memcpy(copy, selections);
        return copy;
    }

    fn pushState(self: *CursorUndoRedoController, stack: *std.ArrayList(StackElement), selections: []const Selection, scroll_top: usize, scroll_left: usize) !void {
        const copy = try cloneSelections(self.allocator, selections);
        errdefer self.allocator.free(copy);
        try stack.append(self.allocator, .{
            .cursor_state = .{ .selections = copy },
            .scroll_top = scroll_top,
            .scroll_left = scroll_left,
        });
    }

    /// Records the previous selection set. The caller supplies the old
    /// selections, matching upstream's selection-change listener.
    pub fn recordSelectionChange(self: *CursorUndoRedoController, old_selections: []const Selection, old_model_version: i64, model_version: i64) !void {
        if (self.is_cursor_undo_redo or old_model_version != model_version) return;
        try self.record(old_selections, 0, 0);
    }

    fn record(self: *CursorUndoRedoController, old_selections: []const Selection, scroll_top: usize, scroll_left: usize) !void {
        const state = CursorState{ .selections = try cloneSelections(self.allocator, old_selections) };
        defer self.allocator.free(state.selections);
        if (self.undo_stack.items.len > 0 and self.undo_stack.items[self.undo_stack.items.len - 1].cursor_state.equals(state)) return;
        try self.pushState(&self.undo_stack, old_selections, scroll_top, scroll_left);
        freeStack(&self.redo_stack, self.allocator);
        if (self.undo_stack.items.len > 50) {
            const first = self.undo_stack.orderedRemove(0);
            self.allocator.free(first.cursor_state.selections);
        }
    }

    pub fn cursorUndo(self: *CursorUndoRedoController, current_selections: []const Selection) []const Selection {
        if (self.undo_stack.items.len == 0) return current_selections;
        self.pushState(&self.redo_stack, current_selections, 0, 0) catch return current_selections;
        const element = self.undo_stack.pop().?;
        self.is_cursor_undo_redo = true;
        const result = element.cursor_state.selections;
        self.is_cursor_undo_redo = false;
        return result;
    }

    pub fn cursorRedo(self: *CursorUndoRedoController, current_selections: []const Selection) []const Selection {
        if (self.redo_stack.items.len == 0) return current_selections;
        self.pushState(&self.undo_stack, current_selections, 0, 0) catch return current_selections;
        const element = self.redo_stack.pop().?;
        self.is_cursor_undo_redo = true;
        const result = element.cursor_state.selections;
        self.is_cursor_undo_redo = false;
        return result;
    }
};

fn run(comptime redo: bool) fn (ICodeEditor) anyerror!void {
    return struct {
        fn action(editor: ICodeEditor) !void {
            if (editor.getContribution(CursorUndoRedoController)) |controller| try controller.apply(redo);
        }
    }.action;
}

const focus = keys.Expr{ .Defined = "textInputFocus" };
const undo_action = blk: {
    var action = editor_extensions.EditorCommand.action(.{ .id = "cursorUndo", .title = "Cursor Undo" }, false, run(false));
    action.keybindings = &.{.{
        .id = "cursorUndo",
        .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
        .when = &focus,
        .bindings = .{ .primary = codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyU) },
    }};
    break :blk action;
};

pub const editor_actions = [_]actions.Action2{
    undo_action,
    editor_extensions.EditorCommand.action(.{ .id = "cursorRedo", .title = "Cursor Redo" }, false, run(true)),
};
