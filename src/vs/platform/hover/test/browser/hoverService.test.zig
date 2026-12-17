// Port of src/vs/platform/hover/test/browser/hoverService.test.ts.
// Drive the window clock directly, including cancellation before display.
const std = @import("std");
const ui = @import("ui");
const DelayedHover = @import("../../browser/hoverService.zig").DelayedHover;

test "HoverService: disposing a pending target prevents a later show" {
    var scheduler = try ui.WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer scheduler.deinit();
    var queue = ui.window_queue.Queue.initWithWorkerIo(&scheduler);
    var hover = DelayedHover{};
    var shown: usize = 0;
    hover.bind(&queue, &shown, struct {
        fn show(context: *anyopaque) void {
            const calls: *usize = @ptrCast(@alignCast(context));
            calls.* += 1;
        }
    }.show);
    defer hover.hideHover();
    hover.showDelayedHover(null);
    const due = hover.deadline.at.?;
    _ = queue.dispatch(due - 1);
    try std.testing.expect(!hover.visible);
    hover.hideHover();
    _ = queue.dispatch(due);
    try std.testing.expectEqual(0, shown);
    hover.showDelayedHover(null);
    const second = hover.deadline.at.?;
    hover.showInstantHover();
    try std.testing.expect(hover.visible);
    _ = queue.dispatch(second);
    try std.testing.expectEqual(1, shown);
}
