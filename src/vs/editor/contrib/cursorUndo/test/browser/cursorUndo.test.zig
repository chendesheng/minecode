// Port of the cursor undo/redo stack behavior from
// `src/vs/editor/contrib/cursorUndo/test/browser/cursorUndo.test.ts`.
const std = @import("std");
const Selection = @import("../../../../common/core/selection.zig").Selection;
const CursorUndoRedoController = @import("../../browser/cursorUndo.zig").CursorUndoRedoController;

test "cursorUndo: restores previous selections" {
    const allocator = std.testing.allocator;
    var controller = CursorUndoRedoController.init(allocator);
    defer controller.deinit();

    const old = [_]Selection{Selection.init(1, 1, 1, 1)};
    const current = [_]Selection{Selection.init(1, 2, 1, 2)};
    try controller.recordSelectionChange(&old, 0, 0);

    const restored = controller.cursorUndo(&current);
    defer allocator.free(@constCast(restored));
    try std.testing.expectEqual(@as(usize, 1), restored.len);
    try std.testing.expectEqual(@as(usize, 1), restored[0].startColumn);

    const redone = controller.cursorRedo(&old);
    defer allocator.free(@constCast(redone));
    try std.testing.expectEqual(@as(usize, 2), redone[0].startColumn);
}

test "cursorUndo: ignores selection changes across model versions" {
    const allocator = std.testing.allocator;
    var controller = CursorUndoRedoController.init(allocator);
    defer controller.deinit();

    const old = [_]Selection{Selection.init(1, 1, 1, 1)};
    try controller.recordSelectionChange(&old, 1, 2);
    try std.testing.expectEqual(@as(usize, 0), controller.undo_stack.items.len);
}

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const finishConfigurationUpdates = native.finishConfigurationUpdates;
    const seedFile = window_fixture.seedFile;
    return struct {
        test "Remaining commands: column selection mode and cursor undo follow editor state" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "column.txt", "alpha\nbravo\ncharlie");
            defer allocator.free(path);
            const settings = try seedFile(allocator, io, &tmp, "settings.json", "{}");
            defer allocator.free(settings);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const editor = wb.activeTab().?.editor;
            try editor.setCursorPosition(.{ .lineNumber = 1, .column = 2 });
            try editor.setCursorPosition(.{ .lineNumber = 2, .column = 3 });
            try wb.commands.execute("cursorUndo");
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("cursorRedo");
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
            try editor.setSelection(.{ .startLineNumber = 1, .startColumn = 2, .endLineNumber = 3, .endColumn = 4 });
            try wb.commands.execute("editor.action.toggleColumnSelection");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqual(@as(usize, 3), editor.cursorCount());
            try wb.commands.execute("cursorColumnSelectRight");
            try std.testing.expectEqual(@as(usize, 4), editor.getCursorColumnSelectData().toViewVisualColumn);
            try wb.commands.execute("editor.action.toggleColumnSelection");
            try finishConfigurationUpdates(wb);
            try std.testing.expectEqual(@as(usize, 1), editor.cursorCount());
            try std.testing.expectEqual(@as(usize, 3), editor.getSelection().endLineNumber);
        }
    };
}
