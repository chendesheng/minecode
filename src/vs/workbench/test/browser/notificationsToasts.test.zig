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

    var window = try ui.Window.init(a, .{ .cols = 32, .rows = 10 });
    defer window.deinit();
    const parent = try window.document().createElement(.div);
    window.document().setRoot(parent);
    var list = List.init(a);
    defer list.deinit();

    const width: usize = 30;
    try list.beginFrame(parent, 1, 0, width, 10);
    try list.renderHeader(&model, ui.Rect.fromFloats(1, 0, @floatFromInt(width), 1), null);
    const height = List.rowHeight(item, width, 2);
    try list.renderItem(item, ui.Rect.fromFloats(1, 1, @floatFromInt(width), @floatFromInt(height)), null, false);
    try list.endFrame();
    try window.paintFrame();

    const header = try window.grid().rowText(a, 0);
    defer a.free(header);
    try t.expect(std.mem.indexOf(u8, header, "Notifications") != null);

    const first_message_row = try window.grid().rowText(a, 1);
    defer a.free(first_message_row);
    // A word which fits by itself moves intact to the following row.
    try t.expectEqual(@as(usize, 4), List.textRows(item, width));
    try t.expectEqualStrings("i  a very long", std.mem.trim(u8, first_message_row[0 .. first_message_row.len - 2], " "));
    const second_message_row = try window.grid().rowText(a, 2);
    defer a.free(second_message_row);
    try t.expectEqualStrings("notification message", std.mem.trim(u8, second_message_row, " "));

    // The right inset and hit regions must follow the actual icon widths.
    // The upstream header toolbar exposes clear all, do-not-disturb, position
    // and hide actions.
    try t.expect(std.mem.endsWith(u8, header, "▾ "));
    try t.expectEqual(List.Action.hide, list.hitAt(29, 0).?.action);
    try t.expectEqual(List.Action.position, list.hitAt(27, 0).?.action);
    try t.expectEqual(List.Action.filter, list.hitAt(25, 0).?.action);
    try t.expectEqual(List.Action.clear_all, list.hitAt(23, 0).?.action);
    try t.expectEqual(List.Action.close, list.hitAt(29, 1).?.action);
    try t.expect(std.mem.endsWith(u8, first_message_row, "x "));

    // The action button sits on the row after the wrapped message.
    const button_row = 1 + @min(List.textRows(item, width), height);
    const button_text = try window.grid().rowText(a, button_row);
    defer a.free(button_text);
    try t.expect(std.mem.indexOf(u8, button_text, "Complete") != null);

    // The row background and the action hit box match the model.
    const row_bg = ui.cell.packColor(ui.Color{ .r = 37, .g = 37, .b = 38 });
    try t.expectEqual(row_bg, window.grid().bg[window.grid().index(2, 1)]);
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
    const below = try window.grid().rowText(a, 9);
    defer a.free(below);
    try t.expectEqualStrings("", std.mem.trim(u8, below, " "));
}

test "Notifications: uses inline layout for wrapped links and wide words" {
    const Text = @import("../../../platform/notification/common/notificationMessage.zig").NotificationText;
    var model = notifications.NotificationsModel.init(a);
    defer model.deinit();
    var link = try Text.link(a, "alpha beta gamma delta", "https://example.com", null);
    defer link.deinit();
    var message = try Text.concat(a, &.{ .{ .text = "Go " }, .{ .content = &link }, .{ .text = " 漢字漢字漢字漢字漢字" } });
    defer message.deinit();
    var action = actions.Action.init(a, "notification.complete", "Complete", null, true, null, undefined);
    defer action.deinit();
    const handle = try model.addNotification(.{
        .severity = .Info,
        .message = .{ .content = &message },
        .actions = .{ .primary = &.{action.interface()} },
    });
    defer handle.release();
    const item = model.notifications.items[0];

    var window = try ui.Window.init(a, .{ .cols = 26, .rows = 10 });
    defer window.deinit();
    const parent = try window.document().createElement(.div);
    window.document().setRoot(parent);
    var list = List.init(a);
    defer list.deinit();
    const width: usize = 24;
    const height = List.rowHeight(item, width, 2);
    try list.beginFrame(parent, 1, 0, width, 10);
    try list.renderItem(item, ui.Rect.fromFloats(1, 1, width, @floatFromInt(height)), null, false);
    try list.endFrame();
    try window.paintFrame();

    // Link fragments are clickable on both rows, but the preceding text
    // and whitespace on the remainder of a line are not link targets.
    try t.expectEqual(List.Action.row, list.hitAt(5, 1).?.action);
    try t.expectEqual(@as(usize, 1), list.hitAt(8, 1).?.action.link);
    try t.expectEqual(@as(usize, 1), list.hitAt(5, 2).?.action.link);
    try t.expectEqual(List.Action.row, list.hitAt(19, 1).?.action);
    try t.expect(List.textRows(item, width) >= 3);
    const text = try window.grid().rowText(a, 1);
    defer a.free(text);
    try t.expect(std.mem.indexOf(u8, text, "Go alpha beta") != null);

    // Refocusing a primary action after a resize must not depend on how
    // many fragments the preceding link happens to wrap across.
    for (list.hits.items) |_| {
        try t.expect(list.focusAction(item, false));
        if (list.focusedAction(item).?.action == .primary) break;
    }
    try t.expectEqual(@as(usize, 0), list.focusedAction(item).?.action.primary);
    list.clear();
    try list.beginFrame(parent, 1, 0, 20, 10);
    try list.renderItem(item, ui.Rect.fromFloats(1, 1, 20, @floatFromInt(List.rowHeight(item, 20, 2))), null, true);
    try list.endFrame();
    try window.paintFrame();
    try t.expectEqual(@as(usize, 0), list.focusedAction(item).?.action.primary);
}

test "Notifications: Git prompt keeps codicon toolbar inset and words intact" {
    const ThemeColors = @import("../../browser/themeColors.zig").ThemeColors;
    const ColorThemeData = @import("../../services/themes/common/colorThemeData.zig").ColorThemeData;
    const ColorRegistry = @import("../../../platform/theme/common/colorUtils.zig").ColorRegistry;
    const icons = @import("../../../platform/theme/common/iconPresentation.zig");
    const codicons = @import("../../../base/common/codicons.zig");
    var registry = ColorRegistry.init(a);
    defer registry.deinit();
    const theme = try ColorThemeData.createUnloadedTheme(a, &registry, "test", &.{});
    defer theme.deinit();
    const palette = ThemeColors.init(theme).withIcons(.{
        .context = &registry,
        .resolve = struct {
            fn resolve(_: *anyopaque, icon: icons.Icon) []const u8 {
                for (codicons.getCodiconFontCharacters()) |entry| {
                    if (std.mem.eql(u8, entry.id, icon.theme_icon.id)) return entry.text;
                }
                return icon.fallback;
            }
        }.resolve,
    });

    var model = notifications.NotificationsModel.init(a);
    defer model.deinit();
    var action = actions.Action.init(a, "git.open", "Yes", null, true, null, undefined);
    defer action.deinit();
    const handle = try model.addNotification(.{
        .severity = .Info,
        .message = .{ .text = "A git repository was found in the parent folders of the workspace or the open file(s). Would you like to open the repository?" },
        .source = .{ .text = "Git" },
        .actions = .{ .primary = &.{action.interface()} },
    });
    defer handle.release();
    const item = model.notifications.items[0];
    var window = try ui.Window.init(a, .{ .cols = 58, .rows = 10 });
    defer window.deinit();
    const parent = try window.document().createElement(.div);
    window.document().setRoot(parent);
    var list = List.init(a);
    defer list.deinit();
    const width = 56;
    try list.beginFrame(parent, 1, 0, width, 10);
    try list.renderHeader(&model, ui.Rect.fromFloats(1, 0, width, 1), &palette);
    try list.renderItem(item, ui.Rect.fromFloats(1, 1, width, @floatFromInt(List.rowHeight(item, width, 2))), &palette, false);
    try list.endFrame();
    try window.paintFrame();

    try t.expectEqual(@as(usize, 3), List.textRows(item, width));
    for ([_][]const u8{
        "A git repository was found in the parent folders",
        "of the workspace or the open file(s). Would you",
        "like to open the repository?",
        "Source: Git",
    }, 1..) |expected, y| {
        const row = try window.grid().rowText(a, y);
        defer a.free(row);
        try t.expect(std.mem.indexOf(u8, row, expected) != null);
    }
    // Header icons and close share the right inset. The severity icon
    // leaves two empty cells before the message.
    try t.expectEqual(List.Action.hide, list.hitAt(55, 0).?.action);
    try t.expectEqual(List.Action.position, list.hitAt(53, 0).?.action);
    try t.expectEqual(List.Action.filter, list.hitAt(51, 0).?.action);
    try t.expectEqual(List.Action.clear_all, list.hitAt(49, 0).?.action);
    try t.expectEqual(List.Action.close, list.hitAt(55, 1).?.action);
    try t.expectEqual(@as(u32, ' '), window.grid().cluster[window.grid().index(56, 0)]);
    try t.expectEqual(@as(u32, ' '), window.grid().cluster[window.grid().index(56, 1)]);
    try t.expectEqual(@as(u32, ' '), window.grid().cluster[window.grid().index(3, 1)]);
    try t.expectEqual(@as(u32, ' '), window.grid().cluster[window.grid().index(4, 1)]);
}

fn findNotificationControl(root: *ui.Node, tag: ui.dom.Tag, label: []const u8) ?*ui.Node {
    if (root.isElement() and root.tag() == tag) {
        if (root.getAttribute("aria-label")) |value| {
            if (std.mem.eql(u8, value, label)) return root;
        }
    }
    var child = root.firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        if (findNotificationControl(node, tag, label)) |found| return found;
    }
    return null;
}

fn collectNotificationAnchors(root: *ui.Node, out: *std.ArrayList(*ui.Node), allocator: std.mem.Allocator) !void {
    if (root.isElement() and root.tag() == .a) try out.append(allocator, root);
    var child = root.firstChild();
    while (child) |node| : (child = node.nextSibling()) try collectNotificationAnchors(node, out, allocator);
}

test "Notifications: primary action buttons are native controls and track disabled state" {
    var model = notifications.NotificationsModel.init(a);
    defer model.deinit();
    var invoked: usize = 0;
    const Run = struct {
        fn run(context: *anyopaque, _: ?*const anyopaque) !void {
            const count: *usize = @ptrCast(@alignCast(context));
            count.* += 1;
        }
    };
    var action = actions.Action.init(a, "cancel", "Cancel", null, false, Run.run, &invoked);
    defer action.deinit();
    const handle = try model.addNotification(.{
        .severity = .Info,
        .message = .{ .text = "Exporting" },
        .actions = .{ .primary = &.{action.interface()} },
    });
    defer handle.release();
    const item = model.notifications.items[0];
    try t.expect(item.expanded);

    var window = try ui.Window.init(a, .{ .cols = 24, .rows = 6 });
    defer window.deinit();
    const parent = try window.document().createElement(.div);
    window.document().setRoot(parent);
    var list = List.init(a);
    defer list.deinit();
    const width = 22;
    try list.beginFrame(parent, 1, 0, width, 6);
    try list.renderItem(item, ui.Rect.fromFloats(1, 1, width, @floatFromInt(List.rowHeight(item, width, 2))), null, false);
    try list.endFrame();
    try window.paintFrame();

    const button = findNotificationControl(list.dom_root.?, .button, "Cancel") orelse return error.MissingPrimaryButton;
    try t.expectEqualStrings("button", button.getAttribute("type").?);
    try t.expectEqualStrings("button", button.getAttribute("role").?);
    try t.expectEqualStrings("true", button.getAttribute("aria-disabled").?);
    try t.expect(button.hasClass(@import("../../browser/parts/notifications/media/notificationsList_css.zig").Class.disabled));

    action.setEnabled(true);
    try t.expectEqualStrings("false", button.getAttribute("aria-disabled").?);
    action.setEnabled(false);
    try t.expectEqualStrings("true", button.getAttribute("aria-disabled").?);

    var click: ui.MouseEvent = .{ .kind = .click, .button = .left };
    window.document().dispatchMouse(button, &click);
    var enter: ui.KeyEvent = .{ .key = .enter };
    _ = button.dispatchEvent(&enter);
    try t.expectEqual(@as(usize, 0), invoked);
    try t.expectEqual(@as(usize, 1), model.notifications.items.len);

    action.setEnabled(true);
    window.document().dispatchMouse(button, &click);
    try t.expectEqual(@as(usize, 1), invoked);
    try t.expectEqual(@as(usize, 0), model.notifications.items.len);
}

test "Notifications: message links render as anchors and open on click, Enter and Space" {
    const Text = @import("../../../platform/notification/common/notificationMessage.zig").NotificationText;
    const Opener = struct {
        calls: usize = 0,
        opened: [8][]const u8 = undefined,
        fn open(context: *anyopaque, href: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.opened[self.calls] = href;
            self.calls += 1;
        }
    };
    var opener: Opener = .{};
    var model = notifications.NotificationsModel.init(a);
    defer model.deinit();
    var link = try Text.link(a, "Show Logs", "command:showLogs", null);
    defer link.deinit();
    var message = try Text.concat(a, &.{
        .{ .text = "README.md [Open](command:unexpected) " },
        .{ .content = &link },
    });
    defer message.deinit();
    const handle = try model.addNotification(.{
        .severity = .Info,
        .message = .{ .content = &message },
    });
    defer handle.release();
    const item = model.notifications.items[0];

    var window = try ui.Window.init(a, .{ .cols = 40, .rows = 6 });
    defer window.deinit();
    const parent = try window.document().createElement(.div);
    window.document().setRoot(parent);
    var list = List.init(a);
    defer list.deinit();
    list.host = .{ .context = &opener, .open_link = Opener.open };
    try list.beginFrame(parent, 1, 0, 38, 6);
    try list.renderItem(item, ui.Rect.fromFloats(1, 1, 38, @floatFromInt(List.rowHeight(item, 38, 2))), null, false);
    try list.endFrame();
    try window.paintFrame();

    var anchors: std.ArrayList(*ui.Node) = .empty;
    defer anchors.deinit(a);
    try collectNotificationAnchors(list.dom_root.?, &anchors, a);
    try t.expectEqual(@as(usize, 1), anchors.items.len);
    const anchor = anchors.items[0];
    try t.expectEqualStrings("command:showLogs", anchor.getAttribute("href").?);
    try t.expectEqualStrings("Click to execute command 'showLogs'", anchor.getAttribute("title").?);
    const anchor_text = try anchor.textContentAlloc(a);
    defer a.free(anchor_text);
    try t.expectEqualStrings("Show Logs", anchor_text);
    const root_text = try list.dom_root.?.textContentAlloc(a);
    defer a.free(root_text);
    try t.expect(std.mem.indexOf(u8, root_text, "README.md [Open](command:unexpected)") != null);
    // The legacy link parser is not invoked for structured messages.
    try t.expectEqual(@as(usize, 1), list.links.items.len);

    var click: ui.MouseEvent = .{ .kind = .click, .button = .left };
    window.document().dispatchMouse(anchor, &click);
    var enter: ui.KeyEvent = .{ .key = .enter };
    _ = anchor.dispatchEvent(&enter);
    var space: ui.KeyEvent = .{ .key = .{ .char = ' ' } };
    _ = anchor.dispatchEvent(&space);
    try t.expectEqual(@as(usize, 3), opener.calls);
    for (opener.opened[0..3]) |href| try t.expectEqualStrings("command:showLogs", href);
}
