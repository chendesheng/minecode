// Port of src/vs/workbench/test/browser/notificationsList.test.ts.
// The terminal center and toasts share a focusable list in the main window.
const std = @import("std");
const ui = @import("ui");
const time_compat = @import("../../../base/common/timeCompat.zig");

pub fn Tests(comptime Window: type, comptime factory: @import("../../browser/parts/editor/editorPane.zig").EditorViewFactory) type {
    return struct {
        const TestWindow = @import("workbenchTestServices.zig").TestWindow(Window, factory);

        test "Workbench: notification links activate by mouse, Enter and Space" {
            const Opener = @import("../../../platform/opener/common/opener.zig");
            const NotificationText = @import("../../../platform/notification/common/notificationMessage.zig").NotificationText;
            const Recorder = struct {
                calls: usize = 0,
                expected: []const u8 = "",

                fn open(context: *anyopaque, url: []const u8, options: Opener.OpenOptions) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    try std.testing.expect(options.allow_commands);
                    try std.testing.expectEqualStrings(self.expected, url);
                    self.calls += 1;
                }
            };
            const allocator = std.testing.allocator;
            var recorder = Recorder{};
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            wb.opener_api = .{ .context = &recorder, .open_url = Recorder.open };
            const controller = wb.core.notification_controller.?;
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            const filename = "README [Open](command:unexpected)";
            var link = try NotificationText.link(allocator, "Logs", "command:showLogs", null);
            defer link.deinit();
            var message = try NotificationText.concat(allocator, &.{ .{ .text = filename ++ " " }, .{ .content = &link } });
            defer message.deinit();
            for ([_]?[]const u8{ null, "command:showLogs", "command:unexpected" }, 0..) |expected, index| {
                const handle = try wb.notification_service.model.addNotification(.{
                    .severity = .Info,
                    .message = if (index == 1) .{ .content = &message } else .{ .text = filename },
                    .legacy_extension_link_parsing = if (index == 2) .legacyExtensionLinkParsing else null,
                });
                defer handle.release();
                defer handle.close();
                try wb.commands.execute("notifications.showList");
                try wb.ui_window.render(&output.writer, .{});
                const list = &controller.list;
                const item = controller.focusedItem() orelse return error.MissingNotification;
                const rendered = try item.message.linked_text.toString(allocator);
                defer allocator.free(rendered);
                try std.testing.expectEqualStrings(if (index == 1) filename ++ " Logs" else if (index == 2) "README Open" else filename, rendered);
                try std.testing.expectEqual(@as(usize, @intFromBool(expected != null)), list.links.items.len);
                recorder.expected = expected orelse continue;
                recorder.calls = 0;
                const hit = for (list.hits.items) |candidate| {
                    if (candidate.action == .link) break candidate;
                } else return error.MissingLink;
                var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = hit.rect.x.snap(), .y = hit.rect.y.snap() };
                try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &press));
                try std.testing.expectEqual(1, recorder.calls);
                const doc = wb.ui_window.document();
                for ([_]ui.KeyEvent{ .{ .key = .enter }, .{ .key = .{ .char = ' ' } } }) |key| {
                    var tab: ui.KeyEvent = .{ .key = .tab };
                    try std.testing.expect(ui.event.dispatchEventInFocusScope(doc, &tab, null));
                    try wb.ui_window.render(&output.writer, .{});
                    try std.testing.expect(list.focusedAction(item).?.action == .link);
                    var activate = key;
                    try std.testing.expect(ui.event.dispatchEventInFocusScope(doc, &activate, null));
                }
                try std.testing.expectEqual(3, recorder.calls);
            }
        }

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

        test "Workbench: notification center ScrollView clips, themes and drags overflowing items" {
            const allocator = std.testing.allocator;
            const window = try TestWindow.init(allocator, std.testing.io, &.{}, 80, 12);
            defer window.deinit();
            const wb = window.workbench;
            const controller = wb.core.notification_controller.?;
            var handles: [14]@import("../../../platform/notification/common/notification.zig").INotificationHandle = undefined;
            var added: usize = 0;
            defer {
                for (handles[0..added]) |handle| handle.close();
                for (handles[0..added]) |handle| handle.release();
            }
            var messages: [14][24]u8 = undefined;
            for (&handles, 0..) |*slot, index| {
                const text = try std.fmt.bufPrint(&messages[index], "Notice {d}", .{index});
                slot.* = try wb.notification_service.model.addNotification(.{ .severity = .Info, .message = .{ .text = text } });
                added += 1;
            }
            try wb.commands.execute("notifications.showList");
            try std.testing.expect(controller.center.is_visible);
            var output: std.Io.Writer.Allocating = .init(allocator);
            defer output.deinit();
            try wb.ui_window.render(&output.writer, .{});
            const view = controller.list.center_scroll orelse return error.MissingCenterScrollView;
            try std.testing.expect(view.hasVerticalScrollbar());
            const scrollbar_color = ui.cell.packColor(view.thumb_color);
            const center_x: usize = if (controller.position == .bottom_left) 1 else 80 - controller.toasts.max_width - 1;
            const scrollbar_x = center_x + controller.toasts.max_width - 1;
            var found_thumb = false;
            for (0..12) |y| {
                for (0..80) |x| {
                    if (wb.ui_window.grid().bg[wb.ui_window.grid().index(x, y)] == scrollbar_color) found_thumb = true;
                }
            }
            try std.testing.expect(found_thumb);
            const root_y: usize = if (controller.position == .top_right) 1 else 12 - (1 + view.viewport_height) - 1;
            const start_y = root_y + 1;
            const before = view.scroll_top;
            var down = ui.MouseEvent{ .kind = .down, .button = .left, .x = scrollbar_x, .y = start_y };
            try std.testing.expect(try TestWindow.dispatchOverlayPointer(wb, &down));
            try std.testing.expect(wb.ui_window.document().pointer_capture != null);
            var move = ui.MouseEvent{ .kind = .move, .button = .left, .x = scrollbar_x, .y = start_y + view.viewport_height - 1 };
            _ = try wb.ui_window.dispatchMouseAt(&move);
            try std.testing.expect(view.scroll_top > before);
            var up = ui.MouseEvent{ .kind = .up, .button = .left, .x = scrollbar_x, .y = start_y + view.viewport_height - 1 };
            _ = try wb.ui_window.dispatchMouseAt(&up);
            try std.testing.expect(wb.ui_window.document().pointer_capture == null);
            try wb.ui_window.render(&output.writer, .{});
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
