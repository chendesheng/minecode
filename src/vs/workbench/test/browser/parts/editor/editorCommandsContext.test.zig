// Mounted integration coverage for src/vs/workbench/test/browser/parts/editor/editorCommandsContext.test.ts.

const std = @import("std");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const chooseContextMenuItem = TestWindow.chooseContextMenuItem;
    return struct {
        test "Workbench: editor title context uses picked tab keys and sticky pinning" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const a = try seedFile(allocator, io, &tmp, "pin_a.txt", "a");
            defer allocator.free(a);
            const b = try seedFile(allocator, io, &tmp, "pin_b.txt", "b");
            defer allocator.free(b);
            const window = try TestWindow.init(allocator, io, &.{ a, b }, 60, 12);
            defer window.deinit();
            const wb = window.workbench;
            try wb.group_actions.activateIndex(1);
            const pane = wb.activePane().?;
            const first = pane.tabAtIndex(allocator, 0).?;
            const second = pane.tabAtIndex(allocator, 1).?;
            const anchor = @import("../../../../../platform/contextview/browser/contextMenuService.zig").Anchor{ .x = 1, .y = 1 };
            try wb.editor_tab_menus.onTabContextMenu(pane, first, anchor);
            try chooseContextMenuItem(wb, "Pin");
            try std.testing.expect(pane.group.model.isSticky(.{ .editor = first.input }));
            try std.testing.expect(!pane.group.model.isSticky(.{ .editor = second.input }));
            try wb.editor_tab_menus.onTabContextMenu(pane, second, anchor);
            const rows = wb.context_menu_service.current.?.items.items;
            var found = false;
            for (rows) |row| {
                if (std.mem.eql(u8, row.label, "Close to the Right")) {
                    try std.testing.expect(!row.enabled);
                    found = true;
                }
            }
            try std.testing.expect(found);
            try chooseContextMenuItem(wb, "Close All");
            try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
            try std.testing.expectEqual(first, wb.activeTab().?);
            try wb.editor_tab_menus.onTabContextMenu(pane, first, anchor);
            try chooseContextMenuItem(wb, "Unpin");
            try std.testing.expect(!pane.group.model.isSticky(.{ .editor = first.input }));
            try std.testing.expect(pane.group.model.isPinned(.{ .editor = first.input }));
        }
    };
}
