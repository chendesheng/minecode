// Mounted integration coverage for src/vs/workbench/test/browser/parts/editor/textEditorPane.test.ts.

const std = @import("std");
const ui = @import("ui");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    return struct {
        test "Workbench: resource tab focus option is ORed with the global toggle" {
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(a, io, &tmp, "tab-focus.txt", "alpha\nbeta");
            defer a.free(path);
            const settings = try seedFile(a, io, &tmp, "tab-focus-settings.json", "{\"editor.tabFocusMode\":false,\"[plaintext]\":{\"editor.tabFocusMode\":true}}");
            defer a.free(settings);
            const window = try TestWindow.init(a, io, &.{path}, 80, 20);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setUserSettingsPaths(&.{settings});
            const tab = wb.activeTab().?;
            try std.testing.expectEqualStrings("plaintext", tab.editor.languageId());
            try std.testing.expect(!wb.tab_focus.getTabFocusMode());
            try std.testing.expect(tab.editor.getTabFocusMode());
            try std.testing.expect(tab.view.terminal_view_host.options.get(.tabFocusMode));
            const keys = &wb.context_keys;
            try std.testing.expect(keys.getValue("editorTabMovesFocus").boolean);
            try wb.commands.execute("editor.action.toggleTabFocusMode");
            try std.testing.expect(wb.tab_focus.getTabFocusMode());
            try wb.commands.execute("editor.action.toggleTabFocusMode");
            try std.testing.expect(!wb.tab_focus.getTabFocusMode());
            try std.testing.expect(tab.view.terminal_view_host.options.get(.tabFocusMode));
            try std.testing.expect(keys.getValue("editorTabMovesFocus").boolean);
            const version = tab.editor.model.getVersionId();
            const key: ui.KeyEvent = .{ .key = .tab };
            try std.testing.expect(dispatchWindowKey(wb, &key));
            try std.testing.expectEqual(version, tab.editor.model.getVersionId());

            try wb.setUserConfigurationValue("editor.tabFocusMode", .{ .bool = true });
            try std.testing.expect(wb.tab_focus.getTabFocusMode());
            try std.testing.expect(wb.editor_status.?.tab_focus_accessor != null);
            try wb.setUserConfigurationValue("editor.tabFocusMode", .{ .bool = false });
            try std.testing.expect(!wb.tab_focus.getTabFocusMode());
            try std.testing.expect(wb.editor_status.?.tab_focus_accessor == null);
            try std.testing.expect(tab.editor.getTabFocusMode());
        }
    };
}
