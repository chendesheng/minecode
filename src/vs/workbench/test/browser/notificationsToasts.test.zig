// Port of `src/vs/workbench/test/browser/notificationsToasts.test.ts`.
// The window dispatch queue advances the animation-frame boundary; cell row
// counts replace DOM querySelectorAll and layout measurement. The list DOM
// cases live here because this is the registered notification test file.
const std = @import("std");
const t = std.testing;
const a = t.allocator;
const ui = @import("ui");
const notifications = @import("../../common/notifications.zig");
const Toasts = @import("../../browser/parts/notifications/notificationsToasts.zig").NotificationsToasts;
const List = @import("../../browser/parts/notifications/notificationsList.zig").NotificationsList;
const actions = @import("../../../base/common/actions.zig");
const Queue = @import("../../../base/common/windowDispatch.zig").Queue;
const time = @import("../../../base/common/timeCompat.zig");

const Harness = struct {
    model: notifications.NotificationsModel,
    queue: Queue,
    toasts: *Toasts,
    fn init(self: *Harness) !void {
        self.model = .init(a);
        errdefer self.model.deinit();
        self.queue = .{ .io = t.io };
        self.toasts = try Toasts.create(a, &self.model, &self.queue);
        errdefer self.toasts.deinit();
        try self.toasts.start();
        self.toasts.layout(56, 1000);
    }
    fn deinit(self: *Harness) void {
        self.toasts.deinit();
        self.model.deinit();
    }
    fn flush(self: *Harness) void {
        _ = self.queue.dispatch(time.milliTimestamp(std.testing.io) + 1);
    }
};

test "NotificationsToasts: shows one toast for rapidly added duplicate notifications" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    for (0..15) |_| (try harness.model.addNotification(.{ .severity = .Error, .message = .{ .text = "Hello!" } })).release();
    try t.expectEqual(@as(usize, 1), harness.model.notifications.items.len);
    try t.expectEqual(@as(usize, 0), harness.toasts.visibleCount());
    harness.flush();
    try t.expectEqual(@as(usize, 1), harness.toasts.visibleCount());
    try t.expect(harness.toasts.is_visible);
}

test "NotificationsToasts: limits rapidly added distinct notification toasts" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    for (0..15) |index| {
        var buf: [32]u8 = undefined;
        const message = try std.fmt.bufPrint(&buf, "Message {d}", .{index});
        (try harness.model.addNotification(.{ .severity = .Error, .message = .{ .text = message } })).release();
    }
    harness.flush();
    try t.expectEqual(@as(usize, 15), harness.model.notifications.items.len);
    try t.expectEqual(@as(usize, 3), harness.toasts.visibleCount());
    try t.expect(harness.toasts.is_visible);
}

test "NotificationsToasts: does not show a pending notification removed before rendering" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    const handle = try harness.model.addNotification(.{ .severity = .Error, .message = .{ .text = "Hello!" } });
    handle.close();
    handle.release();
    harness.flush();
    try t.expectEqual(@as(usize, 0), harness.model.notifications.items.len);
    try t.expectEqual(@as(usize, 0), harness.toasts.visibleCount());
    try t.expect(!harness.toasts.is_visible);
    try t.expectEqual(@as(usize, 0), harness.model.all_items.items.len);
}

test "NotificationsToasts: recalculates visible toasts when row height changes" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    harness.toasts.setRowHeight(1);
    (try harness.model.addNotification(.{ .severity = .Error, .message = .{ .text = "First" }, .sticky = true })).release();
    (try harness.model.addNotification(.{ .severity = .Error, .message = .{ .text = "Second" }, .sticky = true })).release();
    harness.flush();
    harness.toasts.layout(56, 3);
    try t.expectEqual(@as(usize, 2), harness.toasts.visibleCount());
    harness.toasts.setRowHeight(2);
    try t.expectEqual(@as(usize, 1), harness.toasts.visibleCount());
    harness.toasts.setRowHeight(1);
    try t.expectEqual(@as(usize, 2), harness.toasts.visibleCount());
}

test "NotificationsToasts: purge is a deadline event, not a model scan" {
    var harness: Harness = undefined;
    try harness.init();
    defer harness.deinit();
    (try harness.model.addNotification(.{ .severity = .Info, .message = .{ .text = "Hello!" } })).release();
    harness.flush();
    const toast = harness.toasts.toasts.items[0];
    const due = toast.timer.at.?;
    try t.expect(!harness.queue.dispatch(due - 1));
    try t.expect(harness.queue.dispatch(due));
    try t.expectEqual(@as(usize, 0), harness.toasts.visibleCount());
    try t.expectEqual(@as(usize, 1), harness.model.notifications.items.len);
}

test "Notifications: DOM list wraps message text, actions and header" {
    var model = notifications.NotificationsModel.init(a);
    defer model.deinit();

    var action = actions.Action.init(a, "notification.complete", "Complete", null, true, null, undefined);
    defer action.deinit();
    const handle = try model.addNotification(.{
        .severity = .Info,
        .message = .{ .text = "a very long notification message that must wrap across rows" },
        .actions = .{ .primary = &.{action.interface()} },
    });
    defer handle.release();
    const item = model.notifications.items[0];
    try t.expect(item.expanded);

    var list = List.init(a);
    defer list.deinit();
    var grid = try ui.CellGrid.init(a, 32, 10);
    defer grid.deinit();

    const width: usize = 30;
    try list.beginFrame(1, 0, width, 10);
    try list.renderHeader(&model, .{ .x = 1, .y = 0, .w = @floatFromInt(width), .h = 1 }, null);
    const height = List.rowHeight(item, width, 2);
    try list.renderItem(item, .{ .x = 1, .y = 1, .w = @floatFromInt(width), .h = @floatFromInt(height) }, null, false);
    try list.endFrame(&grid);

    const header = try grid.rowText(a, 0);
    defer a.free(header);
    try t.expect(std.mem.indexOf(u8, header, "Notifications") != null);

    const first_message_row = try grid.rowText(a, 1);
    defer a.free(first_message_row);
    try t.expect(std.mem.indexOf(u8, first_message_row, "a very long") != null);

    // The action button sits on the row after the wrapped message.
    const button_row = 1 + @min(List.textRows(item, width), height);
    const button_text = try grid.rowText(a, button_row);
    defer a.free(button_text);
    try t.expect(std.mem.indexOf(u8, button_text, "Complete") != null);

    // The row background and the action hit box match the model.
    const row_bg = ui.cell.packColor(ui.Color{ .r = 37, .g = 37, .b = 38 });
    try t.expectEqual(row_bg, grid.bg[grid.index(2, 1)]);
    var primary_hit: ?List.Hit = null;
    for (list.hits.items) |hit| {
        switch (hit.action) {
            .primary => primary_hit = hit,
            else => {},
        }
        if (primary_hit != null) break;
    }
    const primary = primary_hit orelse return error.MissingPrimaryAction;
    try t.expect(list.hitAt(ui.cell.snap(primary.rect.x), ui.cell.snap(primary.rect.y)) != null);

    // The retained widget document contains the header, message and button
    // spans; cells below the painted rows are not composited.
    const root = list.dom_root orelse return error.MissingDomRoot;
    const content = try root.textContentAlloc(a);
    defer a.free(content);
    try t.expect(std.mem.indexOf(u8, content, "Notifications") != null);
    try t.expect(std.mem.indexOf(u8, content, "must wrap across rows") != null);
    try t.expect(std.mem.indexOf(u8, content, "Complete") != null);
    const below = try grid.rowText(a, 9);
    defer a.free(below);
    try t.expectEqualStrings("", std.mem.trim(u8, below, " "));
}
