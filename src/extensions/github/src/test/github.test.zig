// Mounted integration coverage for extensions/github/src/test/github.test.ts.

const std = @import("std");
const window_fixture = @import("../../../../vs/workbench/test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: GitHub publish reports a missing folder without starting a terminal" {
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 100, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.commands.execute("github.publish");
            const hint = wb.statusbar.model().findEntry("workbench.hint").?;
            try std.testing.expectEqualStrings("Open a folder to publish to GitHub", hint.item.text());
        }
    };
}
