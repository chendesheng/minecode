// Port of src/vs/workbench/test/browser/notificationsList.test.ts.
// The terminal center and toasts share a focusable list in the main window.
const std = @import("std");
const ui = @import("ui");
const time_compat = @import("../../../base/common/timeCompat.zig");

pub fn Tests(comptime Window: type, comptime factory: @import("../../browser/parts/editor/editorPane.zig").EditorViewFactory) type {
    return struct {
        const TestWindow = @import("workbenchTestServices.zig").TestWindow(Window, factory);

        test "Workbench: notification center and toast input use the mounted list" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const controller = wb.core.notification_controller.?;
            const doc = wb.ui_window.document();
            try controller.toasts.start();
            const handle = try wb.notification_service.model.addNotification(.{ .severity = .Info, .message = .{ .text = "Temporary notice" } });
            defer handle.release();
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 1);
            var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer output.deinit();
            try wb.ui_window.render(&output.writer, .{});
            try std.testing.expect(controller.list.hits.items.len > 0);
            try std.testing.expect(controller.before_paint == null);
            const retained = controller.list.dom_root.?.firstChild().?.retain();
            defer retained.release();
            try wb.ui_window.render(&output.writer, .{});
            try std.testing.expect(retained == controller.list.dom_root.?.firstChild());
            const row = controller.list.hits.items[0];
            try std.testing.expect(row.item != null);
            try std.testing.expect(doc.focusedElement() != controller.list.dom_root);
            var move = ui.MouseEvent{ .kind = .move, .x = row.rect.x.snap(), .y = row.rect.y.snap() };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &move));
            try std.testing.expect(controller.toasts.hovered == row.item);
            var leave = ui.MouseEvent{ .kind = .move, .x = 0, .y = 0 };
            _ = try wb.ui_window.dispatchMouseAt(&leave);
            try std.testing.expect(controller.toasts.hovered == null);
            const expanded = row.item.?.expanded;
            var click = ui.MouseEvent{ .kind = .click, .button = .left, .detail = 2, .x = move.x, .y = move.y };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &click));
            try std.testing.expect(row.item.?.expanded != expanded);
            try wb.commands.execute("notifications.focusToasts");
            try std.testing.expect(doc.focusedElement() == controller.list.dom_root);
            var escape: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
            try std.testing.expect(!controller.toasts.is_visible);
            try std.testing.expect(doc.focusedElement() != controller.list.dom_root);
        }

        test "Workbench: notification center takes focus before painting and releases it on blur" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const controller = wb.core.notification_controller.?;
            const doc = wb.ui_window.document();
            try wb.commands.execute("notifications.showList");
            try std.testing.expect(controller.list.dom_root != null);
            try std.testing.expect(doc.focusedElement() == controller.list.dom_root);
            var escape: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(wb.ui_window.document(), &escape, null));
            try std.testing.expect(!controller.center.is_visible);
            try std.testing.expect(doc.focusedElement() != controller.list.dom_root);

            try wb.commands.execute("notifications.showList");
            const other = try doc.createElement(.div);
            _ = try wb.layout.main_container.?.appendChild(other);
            other.setFocusable(true);
            try std.testing.expect(other.focus());
            try std.testing.expect(!controller.center_focus);
            try wb.commands.execute("notifications.hideList");
            try std.testing.expect(doc.focusedElement() == other);
        }

        test "Workbench: notification center commands render an actionable notification and close it" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const controller = wb.core.notification_controller.?;
            var count: usize = 0;
            const handle = wb.notification_api.prompt(.Info, .{ .text = "Complete the operation" }, &.{.{ .label = "Complete", .context = &count, .run_fn = struct {
                fn run(ctx: *anyopaque) void {
                    const calls: *usize = @ptrCast(@alignCast(ctx));
                    calls.* += 1;
                }
            }.run }}, null);
            defer handle.release();
            try wb.commands.execute("notifications.showList");
            try std.testing.expect(controller.center.is_visible);
            try std.testing.expectEqual(true, handle.visible().?);
            var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer output.deinit();
            try wb.ui_window.render(&output.writer, .{});
            var hit: ?@import("../../browser/parts/notifications/notificationsList.zig").NotificationsList.Hit = null;
            for (controller.list.hits.items) |candidate| if (candidate.action == .primary) {
                hit = candidate;
                break;
            };
            const action = hit orelse return error.MissingNotificationAction;
            var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = action.rect.x.snap(), .y = action.rect.y.snap() };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &press));
            try std.testing.expect(press.default_prevented);
            try std.testing.expectEqual(@as(usize, 1), count);
            try std.testing.expectEqual(@as(usize, 0), wb.notification_service.model.notifications.items.len);
            try std.testing.expect(!controller.center.is_visible);
        }
    };
}
