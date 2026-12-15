// Portable display assertions adapted from
// src/vs/workbench/contrib/testing/test/browser/testResultsOutput.test.ts.
// The output subject renders a DOM body; the tests paint the test-owned window
// and assert the produced node structure. Native xterm DOM/marker selection or
// detached asynchronous terminal creation stay deferred.
const std = @import("std");
const ui = @import("ui");
const subject = @import("../../browser/testResultsView/testResultsSubject.zig");
const output = @import("../../browser/testResultsView/testResultsOutput.zig");
const Result = @import("../../common/testResult.zig").LiveTestResult;
const a = std.testing.allocator;

const background = ui.Color{ .r = 30, .g = 30, .b = 33 };

test "Testing output subjects preserve task, test, and message byte ranges" {
    var result = try Result.init(a, "result", .null, false);
    defer result.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, temp, "{\"id\":\"task\",\"name\":\"task\"}", .{});
    try result.addTask(task);
    const items = try std.json.parseFromSliceLeaky(std.json.Value, temp, "[{\"extId\":\"ctrl\",\"label\":\"test\"}]", .{});
    try result.addTests("ctrl", items.array.items);
    try result.appendOutput("task", "hello ✓\r\n", .null, "ctrl");
    try result.appendOutput("task", "unscoped\r\n", .null, null);
    try result.appendOutput("task", "second\r\n", .null, "ctrl");
    const whole: subject.InspectSubject = .{ .task = .{ .result = &result, .task_index = 0 } };
    const scoped: subject.InspectSubject = .{ .test_output = .{ .result = &result, .task_index = 0, .test_id = "ctrl" } };
    const message: subject.InspectSubject = .{ .message = .{ .result = &result, .task_index = 0, .test_id = "ctrl", .message_index = 1 } };
    try std.testing.expectEqualStrings("hello ✓\r\nunscoped\r\nsecond\r\n", try whole.output(temp));
    try std.testing.expectEqualStrings("hello ✓\r\nsecond\r\n", try scoped.output(temp));
    try std.testing.expectEqualStrings("second\r\n", try message.output(temp));
}

test "Testing output does not paint terminal marker sequences as text" {
    var scroll: usize = 0;
    var ui_window = try ui.Window.init(a, .{ .cols = 48, .rows = 8 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    try parent.setStyle(.{ .background = background });
    try output.renderDom(parent, ui.Rect.fromFloats(0, 0, 48, 8), "task", "\x1b]633;SetMark;Id=s1\x07hello ✓\x1b]633;SetMark;Id=e1\x1b\\\r\nstreamed\r\n", &scroll, false);
    try ui_window.paintFrame();
    const first = try ui_window.grid().rowText(a, 1);
    defer a.free(first);
    const second = try ui_window.grid().rowText(a, 2);
    defer a.free(second);
    try std.testing.expectEqualStrings("hello ✓", std.mem.trimEnd(u8, first, " "));
    try std.testing.expectEqualStrings("streamed", std.mem.trimEnd(u8, second, " "));
}

test "Testing output builds absolute title and line spans and focuses the title" {
    var ui_window = try ui.Window.init(a, .{ .cols = 20, .rows = 4 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    try parent.setStyle(.{ .background = background });
    var scroll: usize = 0;
    try output.renderDom(parent, ui.Rect.fromFloats(0, 0, 20, 4), "task", "one\ntwo\nthree\nfour\n", &scroll, true);
    const root = parent;

    var count: usize = 0;
    var title_span: ?*ui.Node = null;
    var third_span: ?*ui.Node = null;
    var child = root.firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        const span_style = node.style();
        try std.testing.expectEqual(ui.Position.absolute, span_style.position.?);
        // `pre` keeps indentation and still never wraps; the cell painter
        // wrote every space, so a collapsing white-space mode would shift text.
        try std.testing.expectEqual(ui.WhiteSpace.pre, span_style.white_space.?);
        try std.testing.expectEqual(ui.Overflow.hidden, span_style.overflow.?);
        try std.testing.expectEqual(@as(f64, 1), span_style.height.?.cells);
        try std.testing.expectEqual(@as(f64, 20), span_style.width.?.cells);
        try std.testing.expectEqual(@as(f64, @floatFromInt(count)), span_style.top.?.cells);
        // The first page holds the title and the first three lines; the fourth
        // line scrolls below the three-row page.
        try std.testing.expect(count < 4);
        switch (count) {
            0 => title_span = node,
            2 => third_span = node,
            else => {},
        }
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expect(third_span != null);

    // Focus paints the title bold; the body lines stay regular.
    const title_text = title_span.?.firstChild().?;
    const title_paint = title_text.paintStyle().?;
    try std.testing.expect(title_paint.bold orelse false);
    const line_text = third_span.?.firstChild().?;
    const line_paint = line_text.paintStyle().?;
    try std.testing.expect(!(line_paint.bold orelse false));
    try std.testing.expectEqual(ui.Color{ .r = 210, .g = 210, .b = 210 }, line_paint.color.?);

    // The body surface hit-tests the span rather than the background root.
    const hit = (try ui_window.elementFromPoint(0, 0)) orelse return error.MissingHit;
    try std.testing.expectEqual(title_span.?, hit);
}

// These Testing view modules carry inline rendering tests. The workbench layer
// test root imports this file directly, so reach them from the same test root
// rather than relying on a transitive import that Zig does not collect tests
// from.
comptime {
    _ = @import("../../browser/testResultsView/testResultsTree.zig");
    _ = @import("../../browser/testResultsView/testResultsViewContent.zig");
}
