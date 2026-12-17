// Mounted integration coverage for src/vs/workbench/services/preferences/test/browser/preferencesService.test.ts.

const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const frameText = native.frameText;
    return struct {
        test "Workbench: Preferences JSON commands create and open the TUI layer" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/config/settings.json", .{buffer[0..root_len]});
            defer allocator.free(settings_path);
            const keybindings_path = try std.fmt.allocPrint(allocator, "{s}/config/keybindings.json", .{buffer[0..root_len]});
            defer allocator.free(keybindings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 14);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const profile_settings = try seedFile(allocator, io, &tmp, "profile-settings.json", "{\"editor.tabSize\":2}");
            defer allocator.free(profile_settings);
            const profile_keybindings = try seedFile(allocator, io, &tmp, "profile-keybindings.json", "[]");
            defer allocator.free(profile_keybindings);
            try workbench.setUserSettingsPaths(&.{ profile_settings, settings_path });
            try workbench.setKeybindingsPaths(&.{ profile_keybindings, keybindings_path });

            try workbench.commands.execute("workbench.action.openSettingsJson");
            try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
            try std.testing.expectEqualStrings("settings.json", workbench.activeTab().?.input.getName());
            var settings_content = try workbench.activeTab().?.editor.model.getValue(.TextDefined, false);
            defer settings_content.deinit();
            try std.testing.expectEqualStrings("{\n}\n", settings_content.items);

            try workbench.commands.execute("workbench.action.openGlobalKeybindingsFile");
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expectEqualStrings("keybindings.json", workbench.activeTab().?.input.getName());
            var keybindings_content = try workbench.activeTab().?.editor.model.getValue(.TextDefined, false);
            defer keybindings_content.deinit();
            try std.testing.expectEqualStrings("[\n]\n", keybindings_content.items);
            const profile_contents = try workbench.text_file_service.read(profile_settings, allocator);
            defer allocator.free(profile_contents);
            try std.testing.expectEqualStrings("{\"editor.tabSize\":2}", profile_contents);
            // Opening the same editable resource must preserve existing contents.
            try workbench.commands.execute("workbench.action.openSettingsJson");
            try std.testing.expectEqual(@as(usize, 2), workbench.tabCount());
            try std.testing.expectEqualStrings("settings.json", workbench.activeTab().?.input.getName());
        }

        test "Workbench: openDefaultKeybindingsFile shows the generated defaults" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            defer window.deinit();
            const wb = window.workbench;

            try wb.commands.execute("workbench.action.openDefaultKeybindingsFile");
            const tab = wb.activeTab() orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("keybindings.json", tab.input.getName());
            try std.testing.expectEqualStrings("Default Keybindings", tab.input.getDescription(.SHORT) orelse "");
            try std.testing.expect(tab.input.isReadonly());

            var content = try tab.editor.model.getValue(.TextDefined, false);
            defer content.deinit();
            const text = content.items;
            try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.action.clipboardCopyAction\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "\"key\": \"ctrl+c\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.action.selectAll\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "\"editor.action.commentLine\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, "\"workbench.action.files.save\"") != null);
            // The read-only view mirrors upstream's resource-backed editor: it has no
            // dirty state and no save path.
            try std.testing.expect(!tab.input.isDirty());

            // Re-running the command focuses the same virtual resource instead of
            // registering a second model for it.
            const tabs_before = wb.tabCount();
            try wb.commands.execute("workbench.action.openDefaultKeybindingsFile");
            try std.testing.expectEqual(tabs_before, wb.tabCount());
        }

        test "Workbench: openDefaultSettings shows the read-only defaults" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try seedFile(allocator, io, &tmp, "config/settings.json", "{}\n");
            defer allocator.free(settings_path);
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 110, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.commands.execute("workbench.action.openDefaultSettings");
            const pane = @import("../../../../contrib/preferences/browser/settingsEditor2.zig").fromTab(workbench.activeTab().?) orelse return error.TestUnexpectedResult;
            try std.testing.expect(pane.show_defaults);

            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Default Settings (read-only)") != null);
            // The expanded editor option catalog no longer fits in the first viewport.
            const defaults = pane.defaults_text.?;
            try std.testing.expect(std.mem.indexOf(u8, defaults, "\"editor.tabSize\": 4") != null);
            try std.testing.expect(std.mem.indexOf(u8, defaults, "\"editor.guides.bracketPairs\": false") != null);
            const found = for (0..std.mem.count(u8, defaults, "\n")) |_| {
                const visible = try frameText(allocator, workbench.ui_window.grid());
                defer allocator.free(visible);
                if (std.mem.indexOf(u8, visible, "editor.tabSize") != null) break true;
                try std.testing.expect(try pane.handleKey(&.{ .key = .page_down }));
                out.clearRetainingCapacity();
                try renderFrame(workbench, &out.writer);
            } else false;
            try std.testing.expect(found);

            var key = ui.KeyEvent{ .key = .escape };
            _ = try pane.handleKey(&key);
            try std.testing.expect(!pane.show_defaults);
            out.clearRetainingCapacity();
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(std.mem.indexOf(u8, out.written(), "Text Editor") != null);
        }
    };
}
