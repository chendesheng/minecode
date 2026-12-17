// Mounted integration coverage for src/vs/workbench/test/browser/parts/editor/editorPane.test.ts.

const std = @import("std");
const Range = @import("../../../../../editor/common/core/range.zig").Range;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: reopening an editor stores pane options and visibility follows the part" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "pane_lifecycle_options.txt", "one\ntwo\nthree\n");
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 12);
            defer window.deinit();
            const wb = window.workbench;
            const tab = wb.activeTab().?;
            try std.testing.expect(tab.visible);
            try std.testing.expect(tab.options != null);
            try std.testing.expectEqual(true, tab.options.?.pinned.?);

            try wb.openPathWithOptions(path, .{ .selection_model = Range.init(2, 1, 2, 3) });
            try std.testing.expectEqual(tab, wb.activeTab().?);
            try std.testing.expect(tab.options.?.selection != null);
            try std.testing.expectEqual(@as(usize, 2), tab.options.?.selection.?.startLineNumber);
            try std.testing.expectEqual(@as(usize, 1), tab.options.?.selection.?.startColumn);
            try std.testing.expectEqual(@as(usize, 3), tab.options.?.selection.?.endColumn);

            try wb.part.setVisible(false);
            try std.testing.expect(!tab.visible);
            try wb.part.setVisible(true);
            try std.testing.expect(tab.visible);
        }
    };
}
