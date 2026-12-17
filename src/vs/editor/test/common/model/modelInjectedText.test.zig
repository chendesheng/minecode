// Mounted integration coverage for src/vs/editor/test/common/model/modelInjectedText.test.ts.

const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const Range = @import("../../../common/core/range.zig").Range;
const Position = @import("../../../common/core/position.zig").Position;

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime window_fixture: type) type {
    const expectLine = window_fixture.expectLine;
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    return struct {
        test "Workbench: inlay decorations paint and hit-test injected text without changing the document" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "inlay.txt", .data = "abc" });
            const path = try tmp.dir.realPathFileAlloc(io, "inlay.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            const model_types = @import("../../../common/model.zig");
            const R = @import("../../../common/core/range.zig").Range;
            const P = @import("../../../common/core/position.zig").Position;
            var attached: u8 = 7;
            var options: model_types.ModelDecorationOptions = .init("InlayHint", .AlwaysGrowsWhenTypingAtEdges);
            options.after = .{ .content = " HintQ", .inlineClassName = "inlay-hint-type", .inlineClassNameAffectsLetterSpacing = false, .attachedData = &attached, .cursorStops = .Right };
            const ids = try model.deltaDecorations(&.{}, &.{.{ .range = R.init(1, 1, 1, 2), .options = &options }}, 0);
            defer a.free(ids);
            defer {
                const empty = model.deltaDecorations(ids, &.{}, 0) catch &.{};
                a.free(empty);
            }
            try expectLine(model, 1, "abc");
            const data = try editor.viewLineData(1);
            try std.testing.expectEqualStrings("a HintQbc", data.content);
            const injection = (try editor.injectedTextAtViewPoint(1, 4)).?;
            try std.testing.expectEqual(@as(?*anyopaque, &attached), injection.options.attachedData);
            try std.testing.expectEqual(P.init(1, 2), try editor.positionAtViewPoint(1, 4));
            var out: std.Io.Writer.Allocating = .init(a);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const wanted = ui.cell.packColor(.{ .r = 170, .g = 170, .b = 170 });
            const grid = wb.ui_window.grid();
            var found = false;
            for (grid.cluster, 0..) |glyph, i| {
                if (glyph == 'Q' and grid.fg[i] == wanted) found = true;
            }
            try std.testing.expect(found);
            try editor.setCursorPosition(P.init(1, 3));
            try editor.insertText("!");
            try expectLine(model, 1, "ab!c");
        }

        test "Workbench: wrapping inlay hints retire inserted and deleted view line DOM and boxes before layout" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            // More model lines than the viewport so a new wrapped view line ejects
            // a previously painted line. No source text changes in this scenario.
            var source: std.Io.Writer.Allocating = .init(a);
            defer source.deinit();
            for (0..60) |i| try source.writer.print("line {d}\n", .{i});
            try tmp.dir.writeFile(io, .{ .sub_path = "lines.txt", .data = source.written() });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"editor.wordWrap\":\"wordWrapColumn\",\"editor.wordWrapColumn\":20}" });
            const path = try tmp.dir.realPathFileAlloc(io, "lines.txt", a);
            defer a.free(path);
            const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
            defer a.free(settings);
            const window = try TestWindow.initWithOptions(a, io, &.{path}, 100, 24, .{ .initial_user_settings_paths = &.{settings} }, null);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            const editor = tab.editor;
            const model = editor.model;
            const model_types = @import("../../../common/model.zig");
            var output: std.Io.Writer.Allocating = .init(a);
            defer output.deinit();
            try renderFrame(wb, &output.writer);
            const lines = tab.view.terminal_view_host.viewRef().getViewLines();
            try std.testing.expect(lines.windowEnd() > 4);
            const tree = wb.ui_window.box_tree;
            const old_tail = lines.lineAt(lines.windowEnd()).dom_node.?.retain();
            defer old_tail.release();
            try std.testing.expect(old_tail.parent != null and tree.find(old_tail) != null);
            const tail_text = try old_tail.textContentAlloc(a);
            defer a.free(tail_text);

            var options = model_types.ModelDecorationOptions.init("InlayHint", .AlwaysGrowsWhenTypingAtEdges);
            options.after = .{ .content = " a very long type hint which causes this previously short line to wrap into several visible rows", .inlineClassName = "inlay-hint-type", .inlineClassNameAffectsLetterSpacing = false, .attachedData = null, .cursorStops = .Right };
            const previous_count = editor.viewLineCount();
            const ids = try model.deltaDecorations(&.{}, &.{.{ .range = Range.init(2, 1, 2, 2), .options = &options }}, 0);
            defer a.free(ids);
            try std.testing.expect(editor.viewLineCount() > previous_count);
            // The injected-text ViewLinesInserted event must remove ejected lines
            // from both the DOM and the box tree before the next layout.
            try std.testing.expect(old_tail.parent == null);
            try std.testing.expect(tree.find(old_tail) == null);
            try renderFrame(wb, &output.writer);

            const removed = lines.lineAt(3).dom_node.?.retain();
            defer removed.release();
            try std.testing.expect(removed.parent != null and tree.find(removed) != null);
            const empty = try model.deltaDecorations(ids, &.{}, 0);
            defer a.free(empty);
            try std.testing.expectEqual(previous_count, editor.viewLineCount());
            // Removing the hint emits ViewLinesDeleted and detaches the wrapped row.
            try std.testing.expect(removed.parent == null);
            try std.testing.expect(tree.find(removed) == null);
            tree.markFullRebuild();
            try renderFrame(wb, &output.writer);
            const detached_text = try old_tail.textContentAlloc(a);
            defer a.free(detached_text);
            try std.testing.expectEqualStrings(tail_text, detached_text);
            try expectLine(model, 2, "line 1");
        }
    };
}
