// Port of `src/vs/editor/contrib/anchorSelect/browser/anchorSelect.ts`.
//
// The terminal keeps the upstream tracked decoration (`selection-anchor`,
// NeverGrowsWhenTypingAtEdges) and the selection-anchor context key is replaced
// by the controller's decoration state. The 2px browser anchor collapses to one
// themed cell on the anchor column.
const std = @import("std");
const Position = @import("../../../common/core/position.zig").Position;
const Range = @import("../../../common/core/range.zig").Range;
const Selection = @import("../../../common/core/selection.zig").Selection;
const model_mod = @import("../../../common/model.zig");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const editor_extensions = @import("../../../browser/editorExtensions.zig");
const EditorCommand = editor_extensions.EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");

const anchor_set_expr = contextkey.Expr{ .Defined = SelectionAnchorSet };

pub const SelectionAnchorSet = "selectionAnchorSet";

pub const SelectionAnchorController = struct {
    pub const ID = "editor.contrib.selectionAnchorController";
    // TextModel retains these options for the lifetime of the decoration.
    const decoration_options = blk: {
        var options = model_mod.ModelDecorationOptions.init("selection-anchor", .NeverGrowsWhenTypingAtEdges);
        options.className = "selection-anchor";
        options.hoverMessage = "Selection Anchor";
        options.zIndex = 0;
        break :blk options;
    };
    editor: *Editor,
    decoration_id: ?u64 = null,
    anchor: ?Position = null,
    model_listener: ?usize = null,

    pub fn getOrCreate(editor: *Editor) !*SelectionAnchorController {
        if (editor.getContribution(SelectionAnchorController)) |self| return self;
        const self = try create(editor);
        errdefer self.dispose();
        try editor.registerOwnedContribution(SelectionAnchorController, self, dispose);
        return self;
    }

    pub fn create(editor: *Editor) !*SelectionAnchorController {
        const self = try editor.allocator.create(SelectionAnchorController);
        errdefer editor.allocator.destroy(self);
        self.* = .{ .editor = editor };
        self.model_listener = try editor.on_did_change_model.listen(self, onDidChangeModel);
        return self;
    }

    fn onDidChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *SelectionAnchorController) !void {
        self.anchor = null;
    }

    pub fn dispose(self: *SelectionAnchorController) void {
        self.cancelSelectionAnchor();
        if (self.model_listener) |id| self.editor.on_did_change_model.unlisten(id);
        self.editor.allocator.destroy(self);
    }

    pub fn setSelectionAnchor(self: *SelectionAnchorController) void {
        if (!self.editor.hasModel()) return;
        const position = self.editor.modelCursorPosition();
        const model = self.editor.model;
        const empty = Range.init(position.lineNumber, position.column, position.lineNumber, position.column);
        var old_storage: [1]u64 = undefined;
        var old: []const u64 = &.{};
        if (self.decoration_id) |id| {
            old_storage[0] = id;
            old = old_storage[0..1];
        }
        const ids = model.deltaDecorations(old, &.{.{ .range = empty, .options = @constCast(&decoration_options) }}, 0) catch {
            self.decoration_id = null;
            self.anchor = null;
            return;
        };
        defer model.getAllocator().free(ids);
        if (ids.len > 0) self.decoration_id = ids[0];
        self.anchor = position;
    }

    pub fn goToSelectionAnchor(self: *SelectionAnchorController) void {
        const position = self.decorationRange() orelse self.anchor orelse return;
        self.editor.setCursorPosition(position) catch {};
    }

    pub fn selectFromAnchorToCursor(self: *SelectionAnchorController) void {
        const start = self.decorationRange() orelse self.anchor orelse return;
        const cursor = self.editor.modelCursorPosition();
        const selections = [_]Selection{Selection.init(start.lineNumber, start.column, cursor.lineNumber, cursor.column)};
        self.editor.setSelections(&selections) catch {};
        self.cancelSelectionAnchor();
    }

    pub fn cancelSelectionAnchor(self: *SelectionAnchorController) void {
        const id = self.decoration_id orelse return;
        if (self.editor.hasModel()) {
            var old = [1]u64{id};
            const remaining = self.editor.model.deltaDecorations(&old, &.{}, 0) catch &.{};
            self.editor.model.getAllocator().free(remaining);
        }
        self.decoration_id = null;
        self.anchor = null;
    }

    fn decorationRange(self: *SelectionAnchorController) ?Position {
        const id = self.decoration_id orelse return null;
        if (!self.editor.hasModel()) return null;
        const range = self.editor.model.getDecorationRange(id) orelse return null;
        return range.getStartPosition();
    }
};

const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;

fn operation(comptime action: fn (*SelectionAnchorController) void) fn (ICodeEditor) anyerror!void {
    return struct {
        fn run(editor: ICodeEditor) anyerror!void {
            const controller = editor.getContribution(SelectionAnchorController) orelse return;
            action(controller);
        }
    }.run;
}

pub const editor_actions = [_]action_registry.Action2{
    EditorCommand.action(.{ .id = "editor.action.setSelectionAnchor", .title = "Set Selection Anchor", .category = "Selection" }, false, operation(SelectionAnchorController.setSelectionAnchor)),
    EditorCommand.action(.{ .id = "editor.action.goToSelectionAnchor", .title = "Go to Selection Anchor", .category = "Selection", .precondition = &anchor_set_expr }, false, operation(SelectionAnchorController.goToSelectionAnchor)),
    EditorCommand.action(.{ .id = "editor.action.selectFromAnchorToCursor", .title = "Select from Anchor to Cursor", .category = "Selection", .precondition = &anchor_set_expr }, false, operation(SelectionAnchorController.selectFromAnchorToCursor)),
    EditorCommand.action(.{ .id = "editor.action.cancelSelectionAnchor", .title = "Cancel Selection Anchor", .category = "Selection", .precondition = &anchor_set_expr }, false, operation(SelectionAnchorController.cancelSelectionAnchor)),
};

pub fn EditorTests(comptime editor_factory: type) type {
    return struct {
        test "anchorSelect: set, go, select, cancel" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const editor = try editor_factory.createFromText(allocator, io, "hello world", "test.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            try editor.setCursorPosition(Position.init(1, 3));
            const controller = try SelectionAnchorController.getOrCreate(editor);
            controller.setSelectionAnchor();
            try std.testing.expect(controller.decorationRange() != null);
            try std.testing.expectEqual(@as(usize, 3), controller.decorationRange().?.column);
            try editor.setCursorPosition(Position.init(1, 8));
            controller.goToSelectionAnchor();
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().column);
            controller.setSelectionAnchor();
            try editor.setCursorPosition(Position.init(1, 9));
            controller.selectFromAnchorToCursor();
            try std.testing.expectEqual(Position.init(1, 9), editor.modelCursorPosition());
            try std.testing.expect(controller.decorationRange() == null);
            const remaining = try editor.model.getAllDecorations(0, false);
            defer allocator.free(remaining);
            for (remaining) |decoration| try std.testing.expect(!std.mem.eql(u8, decoration.options.description, "selection-anchor"));
        }
    };
}
