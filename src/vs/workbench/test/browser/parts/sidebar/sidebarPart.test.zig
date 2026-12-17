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

const sidebar_part_mod = @import("../../../../browser/parts/sidebar/sidebarPart.zig");
const search_command_ids = @import("../../../../contrib/search/common/constants.zig").SearchCommandIds;
const Io = std.Io;
const ui = @import("ui");
const search_widget_mod = @import("../../../../contrib/search/browser/searchWidget.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const setWideSidebar = native.setWideSidebar;
    const waitForSearch = native.waitForSearch;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    return struct {
        test "Workbench: side bar part paints the title and runs its actions" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "title_action.txt", "alpha beta\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try setWideSidebar(workbench);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            // The title row belongs to the side bar part and the label is uppercased.
            const explorer_title = try workbench.ui_window.grid().rowText(allocator, 0);
            defer allocator.free(explorer_title);
            try std.testing.expect(std.mem.indexOf(u8, explorer_title, "EXPLORER") != null);
            // The Explorer view has no header of its own: its first tree row follows
            // the title directly.
            const first_tree_row = try workbench.ui_window.grid().rowText(allocator, 1);
            defer allocator.free(first_tree_row);
            try std.testing.expect(std.mem.indexOf(u8, first_tree_row, "title_action.txt") != null);

            // The title row, the content and the divider column share the side bar
            // background; only the divider glyph gets the border foreground.
            const side_bar_bg = ui.cell.packColor(ui.Color{ .r = 30, .g = 30, .b = 33 });
            const presented = workbench.ui_window.grid();
            const title_right = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w) + workbench.layout.size(.sidebar) - 1;
            try std.testing.expectEqual(side_bar_bg, presented.bg[presented.index(title_right, 0)]);
            const divider = ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w) + workbench.layout.size(.sidebar);
            try std.testing.expectEqual(side_bar_bg, presented.bg[presented.index(divider, 0)]);
            try std.testing.expectEqual(side_bar_bg, presented.bg[presented.index(divider, 5)]);
            try std.testing.expectEqual(
                ui.cell.packColor(ui.Color{ .r = 70, .g = 70, .b = 70 }),
                presented.fg[presented.index(divider, 5)],
            );

            try workbench.findInFiles();
            const view = workbench.search_window.view.?;
            try view.widget.setValue(.search, "alpha");
            try view.startSearch();
            try waitForSearch(workbench);
            try std.testing.expect(view.rows.items.len > 0);
            const details_before = view.widget.details_visible;

            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            const search_title = try workbench.ui_window.grid().rowText(allocator, 0);
            defer allocator.free(search_title);
            try std.testing.expect(std.mem.indexOf(u8, search_title, "SEARCH") != null);

            // Find the title action through the same hit testing as a mouse press.
            const sidebar_rect = sidebar_part_mod.SidebarPart.innerRect(workbench.sidebar_part.base.bounds.?, workbench.part.cell_borders, workbench.layout.getSideBarPosition());
            const title_y = sidebar_rect.y.snap();
            var clear_x: ?usize = null;
            for (sidebar_rect.x.snap()..sidebar_rect.right().snap()) |x| {
                if (sidebar_part_mod.hitTest(&workbench.sidebar_part, x, title_y)) |hit| {
                    if (hit == .action and std.mem.eql(u8, hit.action, search_command_ids.clear_search_results)) {
                        clear_x = x;
                        break;
                    }
                }
            }
            var clear_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = clear_x.?, .y = title_y };
            try dispatchWindowPointer(workbench, clear_click);
            clear_click.kind = .up;
            try dispatchWindowPointer(workbench, clear_click);
            try std.testing.expectEqual(@as(usize, 0), view.rows.items.len);

            const details = view.widget.controlRect(.more).?;
            const details_click = ui.MouseEvent{
                .kind = .down,
                .button = .left,
                .x = ui.cell.snap(view.last_rect.floatX() + details.floatX()),
                .y = ui.cell.snap(view.last_rect.floatY() + details.floatY()),
            };
            try std.testing.expect(details_click.y > title_y);
            try dispatchWindowPointer(workbench, details_click);
            try std.testing.expectEqual(!details_before, view.widget.details_visible);
            try std.testing.expectEqual(search_widget_mod.Field.includes, view.widget.focus_field);
        }
    };
}
