// Mounted integration coverage for src/vs/workbench/test/browser/parts/titlebar/titlebarPart.test.ts.

const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const setWideSidebar = native.setWideSidebar;
    const pumpSidebarForTests = native.pumpSidebarForTests;
    const dispatchWindowPointer = TestWindow.dispatchWindowPointer;
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    return struct {
        test "Workbench: Settings Manage gear moves to the title bar with the horizontal activity bar" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, ".vscode");
            const path = try seedFile(allocator, io, &tmp, "top_bar.txt", "alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const profile = try seedFile(allocator, io, &tmp, ".vscode/profile.json", "{\"workbench.activityBar.location\": \"top\"}");
            defer allocator.free(profile);
            try workbench.setUserSettingsPaths(&.{profile});
            try setWideSidebar(workbench);
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            // The rail is gone and the side bar takes the left column.
            try std.testing.expectEqual(@as(usize, 0), ui.cell.snap(workbench.activity_bar_part.base.bounds.?.w));
            try std.testing.expect(workbench.sidebar_part.shouldShowCompositeBar());
            try std.testing.expectEqual(@as(usize, 29), workbench.part.base.bounds.?.x.snap());

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            // The title toolbar is above the sidebar composite bar and title.
            const grid = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, 'E'), grid.cluster[grid.index(1, 1)]);
            try std.testing.expectEqual(@as(u32, 'F'), grid.cluster[grid.index(4, 1)]);
            const title_row = try grid.rowText(allocator, 2);
            defer allocator.free(title_row);
            try std.testing.expect(std.mem.indexOf(u8, title_row, "EXPLORER") != null);
            // The tree is the first thing below the title (`.vscode` sorts first).
            var found_file = false;
            for (3..6) |row| {
                const content_row = try workbench.ui_window.grid().rowText(allocator, row);
                defer allocator.free(content_row);
                if (std.mem.indexOf(u8, content_row, "top_bar.txt") != null) found_file = true;
            }
            try std.testing.expect(found_file);

            // Clicking a composite bar item switches the view container.
            var search_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = 4, .y = 1 };
            try dispatchWindowPointer(workbench, search_click);
            try std.testing.expectEqual(@as(usize, 0), workbench.activeActivity());
            search_click.kind = .up;
            try dispatchWindowPointer(workbench, search_click);
            try std.testing.expectEqual(@as(usize, 1), workbench.activeActivity());

            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            const search_title = try workbench.ui_window.grid().rowText(allocator, 2);
            defer allocator.free(search_title);
            try std.testing.expect(std.mem.indexOf(u8, search_title, "SEARCH") != null);

            for ([_][]const u8{ "top", "bottom" }) |position| {
                if (std.mem.eql(u8, position, "bottom")) {
                    try workbench.configuration_api.updateResourceValue("workbench.activityBar.location", .{ .string = position }, .{}, .USER);
                }
                try std.testing.expectEqualStrings(position, @tagName(workbench.sidebar_part.activity_bar_position));
                try workbench.setSidebarVisible(false);
                try renderFrame(workbench, &out.writer);
                const action = workbench.titlebar_part.manageRect();
                try std.testing.expectEqual(@as(f64, 70), action.floatRight());
                const gear_row = try workbench.ui_window.grid().rowText(allocator, 0);
                defer allocator.free(gear_row);
                try std.testing.expect(std.mem.indexOf(u8, gear_row, "⚙") != null);
                var manage = ui.MouseEvent{ .kind = .down, .button = .left, .x = 68, .y = 0 };
                _ = try workbench.ui_window.dispatchMouseAt(&manage);
                try chooseContextMenuItem(workbench, "Settings");
                try std.testing.expectEqualStrings("Settings", workbench.activeTab().?.input.getName());

                // The Settings modal covers the title bar. Dismiss it before testing
                // the other activity bar location, just as the app's input loop does.
                try renderFrame(workbench, &out.writer);
                const backdrop = workbench.part.modal.backdrop.?;
                try std.testing.expect(backdrop.hasClass(@import("../../../../browser/parts/editor/media/modalEditorPart_css.zig").Class.monaco_modal_editor_block));
                try std.testing.expectEqual(backdrop, (try workbench.ui_window.elementFromPoint(68, 0)).?);
                const dismiss = ui.MouseEvent{ .kind = .down, .button = .left, .x = 68, .y = 0 };
                try std.testing.expect(!workbench.titlebar_part.base.parent.?.contains(backdrop));
                try dispatchWindowPointer(workbench, dismiss);
                try std.testing.expect(workbench.part.modal.view == null);
            }
        }

        test "Workbench: titlebar Manage gear hovers and opens its menu below the icon" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            try tmp.dir.createDirPath(io, ".vscode");
            const path = try seedFile(allocator, io, &tmp, "title_gear.txt", "alpha\n");
            defer allocator.free(path);
            const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
            defer allocator.free(root);

            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 70, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const profile = try seedFile(allocator, io, &tmp, ".vscode/profile.json", "{\"workbench.activityBar.location\": \"top\"}");
            defer allocator.free(profile);
            try workbench.setUserSettingsPaths(&.{profile});
            try workbench.initSidebar(root);
            pumpSidebarForTests(workbench);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const action = workbench.titlebar_part.manageRect();
            try std.testing.expectEqual(@as(f64, 70), action.floatRight());
            const gear_x = action.x.snap() + 1;
            const idle_background = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, 0)];

            // Hovering the gear paints the toolbar hover background and pointer shape.
            var move = ui.MouseEvent{ .kind = .move, .x = gear_x, .y = 0 };
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try std.testing.expectEqual(ui.Pointer.pointer, (try workbench.ui_window.pointerAt(move.x, move.y)).?);
            try renderFrame(workbench, &out.writer);
            const hovered_background = workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, 0)];
            try std.testing.expect(hovered_background != idle_background);

            // Leaving the gear clears the background again.
            move.x = 1;
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(idle_background, workbench.ui_window.grid().bg[workbench.ui_window.grid().index(gear_x, 0)]);

            // The menu opens below the gear instead of covering its title-bar row.
            var manage = ui.MouseEvent{ .kind = .down, .button = .left, .x = gear_x, .y = 0 };
            _ = try workbench.ui_window.dispatchMouseAt(&manage);
            const popup = workbench.context_menu_service.current.?.popup.?;
            try renderFrame(workbench, &out.writer);
            const menu = workbench.ui_window.grid();
            try std.testing.expectEqual(@as(u32, '⚙'), menu.cluster[menu.index(gear_x, 0)]);
            try std.testing.expectEqual(action.y.snap() + 1, popup.levels.items[0].rect.y);
        }
    };
}
