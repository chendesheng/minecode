// Port of the portable activity-bar state tested by
// `src/vs/workbench/test/browser/parts/activitybar/activitybarPart.test.ts`.
//
// The browser suite mostly asserts CSS/theme/DOM dimensions and the custom
// menu bar. The terminal port tests the model those assertions are built on:
// activity order/visibility, compact width constraints and change events.

const std = @import("std");
const activitybar = @import("../../../../browser/parts/activitybar/activitybarPart.zig");
const ActivityBarPart = activitybar.ActivityBarPart;
const Activity = activitybar.Activity;
const activity_service_mod = @import("../../../../services/activity/browser/activityService.zig");
const ActivityService = activity_service_mod.ActivityService;

test "ActivityBarPart: default and compact width constraints" {
    var part = ActivityBarPart.init(std.testing.allocator);
    defer part.deinit();

    try std.testing.expectEqual(@as(usize, 3), part.width());
    try std.testing.expectEqual(@as(usize, 3), part.minimumWidth());
    try std.testing.expectEqual(@as(usize, 3), part.maximumWidth());
    try std.testing.expectEqual(@as(usize, 0), part.minimumHeight());
    try std.testing.expectEqual(std.math.maxInt(usize), part.maximumHeight());

    try part.setCompact(true);
    try std.testing.expectEqual(@as(usize, 2), part.width());
    try std.testing.expectEqual(@as(usize, 2), part.minimumWidth());
    try std.testing.expectEqual(@as(usize, 2), part.maximumWidth());
}

test "ActivityBarPart: compact and visibility changes fire onDidChange" {
    var part = ActivityBarPart.init(std.testing.allocator);
    defer part.deinit();

    var changes: usize = 0;
    try part.base.on_did_change.event(&changes, struct {
        fn callback(_: void, context: *usize) !void {
            context.* += 1;
        }
    }.callback);

    try part.setCompact(false);
    try std.testing.expectEqual(@as(usize, 0), changes);

    try part.setCompact(true);
    try std.testing.expectEqual(@as(usize, 1), changes);

    try part.setVisible(true);
    try std.testing.expectEqual(@as(usize, 2), changes);
    try part.setVisible(true);
    try std.testing.expectEqual(@as(usize, 2), changes);
    try part.setVisible(false);
    try std.testing.expectEqual(@as(usize, 3), changes);
}

test "ActivityBarPart: activities order, visibility and activation" {
    var part = ActivityBarPart.init(std.testing.allocator);
    defer part.deinit();

    try part.addActivity(.{ .id = "search", .name = "Search", .icon = .{ .theme_icon = .{ .id = "search" }, .fallback = "F" }, .order = 2 });
    try part.addActivity(.{ .id = "explorer", .name = "Explorer", .icon = .{ .theme_icon = .{ .id = "files" }, .fallback = "E" }, .order = 1 });
    try part.addActivity(.{ .id = "settings", .name = "Settings", .icon = .{ .theme_icon = .{ .id = "gear" }, .fallback = "S" }, .order = 3, .visible = false });

    const visible = try part.visibleActivities(std.testing.allocator);
    defer std.testing.allocator.free(visible);
    try std.testing.expectEqual(@as(usize, 2), visible.len);
    try std.testing.expectEqualStrings("explorer", visible[0].id);
    try std.testing.expectEqualStrings("search", visible[1].id);

    _ = try part.setActive("explorer");
    try std.testing.expectEqualStrings("explorer", part.active_id.?);
    try std.testing.expect(try part.setActive("search"));
    try std.testing.expectEqual(@as(?usize, 1), part.activeIndex());
    try std.testing.expect(!try part.setActive("settings"));
    try std.testing.expectEqual(@as(usize, 0), part.next(1, 1));
    try std.testing.expectEqual(@as(usize, 1), part.next(0, -1));

    try part.removeActivity("search");
    try std.testing.expectEqualStrings("explorer", part.active_id.?);
    try std.testing.expectEqual(@as(usize, 2), part.count());
}

test "ActivityBarPart: replacing an activity keeps its position" {
    var part = ActivityBarPart.init(std.testing.allocator);
    defer part.deinit();

    try part.addActivity(.{ .id = "explorer", .name = "Explorer", .order = 1 });
    try part.addActivity(.{ .id = "search", .name = "Search", .order = 2 });
    try part.addActivity(.{ .id = "explorer", .name = "Files", .order = 1 });

    try std.testing.expectEqual(@as(usize, 2), part.count());
    try std.testing.expectEqualStrings("Files", part.activities.items[0].name);
}

test "ActivityService: view container and global activities" {
    var service = ActivityService.init(std.testing.allocator);
    defer service.deinit();

    try service.showViewContainerActivity("explorer", .{ .id = "explorer.badge", .badge = .{ .description = "3" } });
    try service.showViewActivity("explorer.view", .{ .id = "view.badge", .badge = .{ .description = "1" } });
    try service.showGlobalActivity(.{ .id = "global.badge", .badge = .{ .description = "2" } });

    const explorer = try service.getViewContainerActivities(std.testing.allocator, "explorer");
    defer std.testing.allocator.free(explorer);
    try std.testing.expectEqual(@as(usize, 1), explorer.len);
    try std.testing.expectEqualStrings("3", explorer[0].badge.description);

    const view = try service.getViewContainerActivities(std.testing.allocator, "explorer.view");
    defer std.testing.allocator.free(view);
    try std.testing.expectEqual(@as(usize, 1), view.len);
    try std.testing.expectEqualStrings("1", view[0].badge.description);

    const global = try service.getActivity(std.testing.allocator, "global");
    defer std.testing.allocator.free(global);
    try std.testing.expectEqual(@as(usize, 1), global.len);
    try std.testing.expectEqualStrings("2", global[0].badge.description);

    const accounts = try service.getViewContainerActivities(std.testing.allocator, "accounts");
    defer std.testing.allocator.free(accounts);
    try std.testing.expectEqual(@as(usize, 0), accounts.len);

    try service.setViewContainerActivity("explorer", .{
        .id = "explorer.badge",
        .badge = .{ .description = "4" },
    });
    try std.testing.expectEqualStrings("4", service.getContainerBadgeDescription("explorer").?);

    service.removeActivity("explorer", "explorer.badge");
    const after_remove = try service.getViewContainerActivities(std.testing.allocator, "explorer");
    defer std.testing.allocator.free(after_remove);
    try std.testing.expectEqual(@as(usize, 0), after_remove.len);
}

const Io = std.Io;
const ui = @import("ui");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const clickActivity = TestWindow.clickActivity;
    const frameText = native.frameText;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const setWideSidebar = native.setWideSidebar;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    return struct {
        test "Workbench: activity bar switches view containers" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            const path = try seedFile(allocator, io, &tmp, "activity.txt", "alpha");
            defer allocator.free(path);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            try setWideSidebar(workbench);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);
            workbench.focusSidebar();

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const search_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 2, .button = .left };
            try dispatchWindowPointer(workbench, search_click);
            try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
            try dispatchWindowPointer(workbench, .{ .kind = .up, .x = 1, .y = 3, .button = .left });
            try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
            try clickActivity(workbench, 2);
            try std.testing.expectEqual(@as(usize, 1), workbench.activeActivity());
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "SEARCH") != null);
            const search_frame = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(search_frame);
            try std.testing.expect(std.mem.indexOf(u8, search_frame, "No results") != null or
                std.mem.indexOf(u8, search_frame, "Search") != null);

            try clickActivity(workbench, 3);
            try std.testing.expectEqual(@as(usize, 2), workbench.activeActivity());
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Source Control") != null);

            // The fourth activity opens the Extensions container. The view has no
            // inventory in this fixture, so it renders the empty state.
            try clickActivity(workbench, 4);
            try std.testing.expectEqual(@as(usize, 3), workbench.activeActivity());
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "EXTENSIONS") != null);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "No extensions found") != null);

            // A click below the last entry changes nothing.
            const empty_rail_click = ui.MouseEvent{ .kind = .down, .x = 1, .y = 5 };
            try dispatchWindowPointer(workbench, empty_rail_click);
            try std.testing.expectEqual(@as(usize, 3), workbench.activeActivity());
            try std.testing.expectEqual(@as(usize, 4), workbench.activity_bar_part.count());

            workbench.layout_api.focusPart(.activitybar);
            const doc = workbench.ui_window.document();
            try std.testing.expectEqualStrings("explorer", doc.focusedElement().?.getAttribute("data-activity").?);
            var down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &down, null));
            workbench.activity_bar_part.markDirty();
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqualStrings("search", doc.focusedElement().?.getAttribute("data-activity").?);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &enter, null));
            try std.testing.expectEqual(@as(usize, 1), workbench.activeActivity());

            // The overflowing rail resolves its selection through the pane-composite
            // service, without invoking a native window menu-action dispatcher.
            try workbench.activity_bar_part.showOverflowMenu(ui.Rect.fromFloats(0, 0, 3, 2), workbench.pane_composite_api, workbench.context_menu_api, .{ .x = 1, .y = 1 });
            try chooseContextMenuItem(workbench, "Search");
            try std.testing.expectEqualStrings("search", workbench.pane_composite_api.getActivePaneComposite(.sidebar).?.id);

            // Problems is a panel container: no activity-bar entry and no sidebar
            // container (upstream registers it in `ViewContainerLocation.Panel`).
            try std.testing.expect(!try workbench.showActivityById("problems"));
            try std.testing.expect(!workbench.geometry().panelShown());

            const alt_1 = ui.KeyEvent{ .key = .{ .char = '1' }, .mods = .{ .alt = true } };
            try std.testing.expect(dispatchWindowKey(workbench, &alt_1));
            try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
        }

        test "Workbench: activity bar gear opens the manage menu" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 18);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            const rect = workbench.geometry().activityRect();
            // The gear leaves one blank cell below it at the bottom of the rail.
            const gear_y = rect.y.snap() + rect.h.snap() - 2;
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            const gear_row = try workbench.ui_window.grid().rowText(allocator, gear_y);
            defer allocator.free(gear_row);
            try std.testing.expect(std.mem.indexOf(u8, gear_row, "⚙") != null);
            const gap_row = try workbench.ui_window.grid().rowText(allocator, gear_y + 1);
            defer allocator.free(gap_row);
            try std.testing.expect(std.mem.indexOf(u8, gap_row, "⚙") == null);

            const click = ui.MouseEvent{ .kind = .down, .x = 1, .y = gear_y };
            try dispatchWindowPointer(workbench, click);
            const popup = workbench.context_menu_service.current.?.popup.?;
            // The rail menu opens beside the gear row like upstream's right-aligned
            // activity action instead of covering the rail.
            const anchor = popup.options.anchor.?;
            try std.testing.expectEqual(rect.x.snap(), anchor.x);
            try std.testing.expectEqual(gear_y, anchor.y);
            try std.testing.expectEqual(rect.w.snap(), anchor.width);
            try std.testing.expectEqual(@as(usize, 1), anchor.height);
            try std.testing.expectEqual(ui.contextmenu.AnchorAxisAlignment.horizontal, popup.options.anchor_axis);
            try std.testing.expectEqual(ui.contextmenu.AnchorAlignment.right, popup.options.anchor_alignment);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(rect.x.snap() + rect.w.snap(), popup.levels.items[0].rect.x);
            try chooseContextMenuItem(workbench, "Settings");
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expect(@import("../../../../contrib/preferences/browser/settingsEditor2.zig").fromTab(workbench.activeTab().?) != null);
        }
    };
}
