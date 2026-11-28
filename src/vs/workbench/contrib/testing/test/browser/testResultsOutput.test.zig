// Portable display assertions adapted from
// src/vs/workbench/contrib/testing/test/browser/testResultsOutput.test.ts.
// Native cell rendering has no xterm DOM/marker selection or detached
// asynchronous terminal creation; those integration assertions are deferred.
const std = @import("std");
const ui = @import("ui");
const subject = @import("../../browser/testResultsView/testResultsSubject.zig");
const output = @import("../../browser/testResultsView/testResultsOutput.zig");
const Result = @import("../../common/testResult.zig").LiveTestResult;
const a = std.testing.allocator;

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
    var grid = try ui.CellGrid.init(a, 50, 8);
    defer grid.deinit();
    var scroll: usize = 0;
    output.render(&grid, .{ .x = 0, .y = 0, .w = 50, .h = 8 }, "task", "\x1b]633;SetMark;Id=s1\x07hello ✓\x1b]633;SetMark;Id=e1\x1b\\\r\nstreamed\r\n", &scroll, false);
    const first = try grid.rowText(a, 1);
    defer a.free(first);
    const second = try grid.rowText(a, 2);
    defer a.free(second);
    try std.testing.expectEqualStrings("hello ✓", std.mem.trimEnd(u8, first, " "));
    try std.testing.expectEqualStrings("streamed", std.mem.trimEnd(u8, second, " "));
}
