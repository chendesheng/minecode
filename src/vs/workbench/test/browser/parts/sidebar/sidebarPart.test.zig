// Port of the portable sidebar state exercised by
// `src/vs/workbench/test/browser/parts/sidebar/sidebarPart.test.ts`.
//
// The browser test checks which DOM boundary sash gets the primary-sidebar
// class when the side bar position changes. The terminal model exposes the
// position that the terminal divider and tab strip use instead.

const std = @import("std");
const sidebar_mod = @import("../../../../browser/parts/sidebar/sidebarPart.zig");
const SidebarPart = sidebar_mod.SidebarPart;
const Position = sidebar_mod.Position;

test "SidebarPart: width clamps to the terminal minimum" {
    var part = SidebarPart.init(std.testing.allocator, std.testing.io);
    defer part.deinit();

    try part.setWidth(4);
    try std.testing.expectEqual(@as(usize, 10), part.width);
    try part.setWidth(28);
    try std.testing.expectEqual(@as(usize, 28), part.width);
}

test "SidebarPart: visibility, position and active pane composite" {
    var part = SidebarPart.init(std.testing.allocator, std.testing.io);
    defer part.deinit();

    try part.pane.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 1 });
    try part.pane.addPaneComposite(.{ .id = "search", .name = "Search", .order = 2 });

    try std.testing.expect(!part.visible);
    try std.testing.expect(try part.openPaneComposite("search"));
    try std.testing.expect(part.visible);
    try std.testing.expectEqualStrings("search", part.activePaneComposite().?.id);

    try part.setPosition(.right);
    try std.testing.expectEqual(Position.right, part.position);
    try std.testing.expect(!try part.openPaneComposite("missing"));

    try part.hideActivePaneComposite();
    try std.testing.expect(!part.visible);
    try std.testing.expect(part.activePaneComposite() == null);
    try std.testing.expectEqualStrings("search", part.pane.last_active_id.?);
}

test "PaneCompositePart: visible ids follow descriptor order" {
    var part = sidebar_mod.SidebarPart.init(std.testing.allocator, std.testing.io);
    defer part.deinit();

    try part.pane.addPaneComposite(.{ .id = "search", .name = "Search", .order = 2 });
    try part.pane.addPaneComposite(.{ .id = "explorer", .name = "Explorer", .order = 1 });
    try part.pane.addPaneComposite(.{ .id = "settings", .name = "Settings", .order = 3 });
    try std.testing.expect(try part.pane.hidePaneComposite("settings"));

    const descriptors = try part.pane.visibleComposites(std.testing.allocator);
    defer std.testing.allocator.free(descriptors);
    try std.testing.expectEqual(@as(usize, 2), descriptors.len);
    try std.testing.expectEqualStrings("explorer", descriptors[0].id);
    try std.testing.expectEqualStrings("search", descriptors[1].id);
}

test "SidebarPart: horizontal activity badges beyond eight react to changes" {
    const ui = @import("ui");
    const ActivityService = @import("../../../../services/activity/browser/activityService.zig").ActivityService;
    const allocator = std.testing.allocator;
    var surface = try ui.Window.init(allocator, .{ .cols = 36, .rows = 3 });
    defer surface.deinit();
    const doc = surface.document();
    doc.setRoot(try doc.createElement(.div));
    var service = ActivityService.init(allocator);
    defer service.deinit();
    var part = SidebarPart.init(allocator, std.testing.io);
    defer part.deinit();
    try part.base.create(doc.root.?);
    part.visible = true;
    _ = try part.pane.setCompositeBar(true, .top);
    try part.bindActivities(&service);
    const ids = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i" };
    for (ids, 0..) |id, order| {
        try part.pane.addPaneComposite(.{ .id = id, .name = id, .order = order });
        try service.showViewContainerActivity(id, .{ .id = "count", .badge = .{ .description = if (order == 8) "9" else "1" } });
    }
    const rect = ui.Rect.fromFloats(0, 0, 36, 3);
    try sidebar_mod.render(&part, rect, null);
    try surface.paintFrame();
    const first = try surface.grid().rowText(allocator, 0);
    defer allocator.free(first);
    try std.testing.expect(std.mem.indexOfScalar(u8, first, '9') != null);
    try std.testing.expect(part.bar_signature != null);
    try service.showViewContainerActivity("unrelated", .{ .id = "other", .badge = .{ .description = "7" } });
    try std.testing.expect(part.bar_signature != null);
    try service.setViewContainerActivity("i", .{ .id = "count", .badge = .{ .description = "4" } });
    try std.testing.expect(part.bar_signature == null);
    try sidebar_mod.render(&part, rect, null);
    try surface.paintFrame();
    const second = try surface.grid().rowText(allocator, 0);
    defer allocator.free(second);
    try std.testing.expect(std.mem.indexOfScalar(u8, second, '4') != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, second, '9') == null);
}

test "SidebarPart: color theme subscriptions follow binding and disposal" {
    const Emitter = @import("../../../../../base/common/event.zig").Emitter;
    var first = Emitter(void).init(std.testing.allocator);
    defer first.deinit();
    var second = Emitter(void).init(std.testing.allocator);
    defer second.deinit();
    {
        var part = SidebarPart.init(std.testing.allocator, std.testing.io);
        defer part.deinit();
        try part.base.bindTheme(&first);
        try std.testing.expectEqual(1, first.listenerCount());
        try part.base.bindTheme(&second);
        try std.testing.expectEqual(0, first.listenerCount());
        try std.testing.expectEqual(1, second.listenerCount());
        try second.fire({});
    }
    try std.testing.expectEqual(0, second.listenerCount());
}
