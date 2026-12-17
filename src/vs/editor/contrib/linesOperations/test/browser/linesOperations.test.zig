const std = @import("std");
const Selection = @import("../../../../common/core/selection.zig").Selection;
const lines_ops = @import("../../browser/linesOperations.zig");
const support = @import("../../../../test/common/port/commandTestSupport.zig");

test "duplicate selection on empty and non-empty selections" {
    const allocator = std.testing.allocator;
    var ctx = try support.TestCommand.init(allocator, &[_][]const u8{ "first", "second" }, "nullLanguage", null);
    defer ctx.deinit();
    const selection = Selection.init(1, 1, 1, 1);
    const result = try lines_ops.duplicateSelection(allocator, ctx.model.model, &[_]Selection{selection});
    defer if (result) |value| allocator.free(value);
    try ctx.expectLines(&[_][]const u8{ "first", "first", "second" });

    var ctx2 = try support.TestCommand.init(allocator, &[_][]const u8{"abcdef"}, "nullLanguage", null);
    defer ctx2.deinit();
    const selection2 = Selection.init(1, 2, 1, 4);
    const result2 = try lines_ops.duplicateSelection(allocator, ctx2.model.model, &[_]Selection{selection2});
    defer if (result2) |value| allocator.free(value);
    try ctx2.expectValue("abcbcdef");
    try support.expectSelections(result2, &[_]Selection{Selection.init(1, 4, 1, 6)});
}

test "sortLines applies to whole document for a single-line selection" {
    const allocator = std.testing.allocator;
    var ctx = try support.TestCommand.init(allocator, &[_][]const u8{ "c", "a", "b" }, "nullLanguage", null);
    defer ctx.deinit();
    const result = try lines_ops.sortLines(allocator, ctx.model.model, &[_]Selection{Selection.init(1, 1, 1, 1)}, false);
    defer if (result) |value| allocator.free(value);
    try ctx.expectLines(&[_][]const u8{ "a", "b", "c" });
}

test "trimTrailingWhitespace removes trailing spaces" {
    const allocator = std.testing.allocator;
    var ctx = try support.TestCommand.init(allocator, &[_][]const u8{ "a   ", "b\t" }, "nullLanguage", null);
    defer ctx.deinit();
    const selection = Selection.init(2, 1, 2, 1);
    const result = try lines_ops.trimTrailingWhitespace(allocator, ctx.model.model, &[_]Selection{selection});
    defer if (result) |value| allocator.free(value);
    try ctx.expectLines(&[_][]const u8{ "a", "b" });
}

test "copyLines ignores adjacent duplicate selections" {
    const allocator = std.testing.allocator;
    var ctx = try support.TestCommand.init(allocator, &[_][]const u8{ "a", "b", "c" }, "nullLanguage", null);
    defer ctx.deinit();
    const selections = [_]Selection{ Selection.init(1, 1, 1, 1), Selection.init(2, 1, 2, 1) };
    const result = try lines_ops.copyLines(allocator, ctx.model.model, &selections, true);
    defer if (result) |value| allocator.free(value);
    try ctx.expectLines(&[_][]const u8{ "a", "a", "b", "b", "c" });
}

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime window_fixture: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const seedFile = window_fixture.seedFile;
    return struct {
        test "Missing commands: line insert above and below and delete line are undoable" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "line.txt", "first\nsecond\nthird");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const editor = wb.activeTab().?.editor;
            try editor.setCursorPosition(.{ .lineNumber = 1, .column = 3 });
            try wb.commands.execute("editor.action.insertLineBefore");
            try std.testing.expectEqual(@as(usize, 4), editor.model.getLineCount());
            try std.testing.expectEqual(@as(usize, 1), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("undo");
            try std.testing.expectEqual(@as(usize, 3), editor.model.getLineCount());
            try editor.setCursorPosition(.{ .lineNumber = 2, .column = 2 });
            try wb.commands.execute("editor.action.insertLineAfter");
            try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("undo");
            try editor.setCursorPosition(.{ .lineNumber = 3, .column = 2 });
            try wb.commands.execute("editor.action.deleteLines");
            try std.testing.expectEqual(@as(usize, 2), editor.model.getLineCount());
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
            try wb.commands.execute("undo");
            try std.testing.expectEqual(@as(usize, 3), editor.model.getLineCount());
        }

        test "Remaining commands: whole-line edits preserve selections and undo" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "lines.txt", "alpha  \nbeta\nbeta\nalpha  \nomicron\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            const editor = wb.activeTab().?.editor;
            try wb.commands.execute("editor.action.trimTrailingWhitespace");
            const trimmed = try editor.model.getValue(.LF, false);
            defer trimmed.deinit();
            try std.testing.expectEqualStrings("alpha\nbeta\nbeta\nalpha\nomicron\n", trimmed.items);
            try editor.setSelections(&.{Selection.init(1, 3, 5, 4)});
            try wb.commands.execute("editor.action.removeDuplicateLines");
            const unique = try editor.model.getValue(.LF, false);
            defer unique.deinit();
            try std.testing.expectEqualStrings("alpha\nbeta\nomicron\n", unique.items);
            try std.testing.expect(editor.getSelection().equalsSelection(&Selection.init(1, 1, 3, 8)));
            try editor.setCursorPosition(.{ .lineNumber = 3, .column = 3 });
            try wb.commands.execute("editor.action.reverseLines");
            const reversed = try editor.model.getValue(.LF, false);
            defer reversed.deinit();
            try std.testing.expectEqualStrings("omicron\nbeta\nalpha\n", reversed.items);
            try std.testing.expect(editor.getSelection().equalsSelection(&Selection.init(1, 3, 1, 3)));
            try wb.commands.execute("editor.action.joinLines");
            const joined = try editor.model.getLineContent(1);
            defer joined.deinit();
            try std.testing.expectEqualStrings("omicron beta", joined.items);
            try std.testing.expect(editor.getSelection().equalsSelection(&Selection.init(1, 8, 1, 8)));
            try wb.commands.execute("deleteAllLeft");
            const left = try editor.model.getLineContent(1);
            defer left.deinit();
            try std.testing.expectEqualStrings(" beta", left.items);
            try wb.commands.execute("deleteAllRight");
            try std.testing.expectEqual(@as(usize, 1), editor.model.getLineMaxColumn(1));
            try wb.commands.execute("undo");
            const undone = try editor.model.getLineContent(1);
            defer undone.deinit();
            try std.testing.expectEqualStrings(" beta", undone.items);
            try editor.setSelections(&.{Selection.init(2, 3, 2, 3)});
            try wb.commands.execute("editor.action.transpose");
            const transposed = try editor.model.getLineContent(2);
            defer transposed.deinit();
            try std.testing.expectEqualStrings("aplha", transposed.items);
        }
    };
}
