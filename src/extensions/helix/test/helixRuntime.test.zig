// Runtime enable/disable commands for the built-in Helix extension.

const std = @import("std");
const ui = @import("ui");
const HelixRuntime = @import("../src/helixRuntime.zig").HelixRuntime;
const VimRuntime = @import("../../vim/src/vimRuntime.zig").VimRuntime;
const time_compat = @import("../../../vs/base/common/timeCompat.zig");

fn disableHelix(context: *anyopaque) void {
    const helix: *HelixRuntime = @ptrCast(@alignCast(context));
    if (helix.isEnabled()) helix.setEnabledPersistent(false) catch {};
}

fn disableVim(context: *anyopaque) void {
    const vim: *VimRuntime = @ptrCast(@alignCast(context));
    if (vim.isEnabled()) vim.setEnabledPersistent(false) catch {};
}

fn finishSettings(workbench: anytype) !void {
    const service = workbench.configuration orelse return error.ConfigurationUnavailable;
    for (0..5000) |_| {
        if (service.update_group.token.load(.acquire) == null) return;
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return error.ConfigurationUpdateTimedOut;
}

pub fn Tests(comptime terminal_window_type: type, comptime factory: anytype) type {
    return struct {
        const TestWindow = @import("../../../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(terminal_window_type, factory);
        test "Helix runtime: enable/disable persist and control the key handler" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "helix.txt", .data = "hello\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "helix.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            const settings_path = settings_buffer[0..settings_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            const runtime = try HelixRuntime.init(allocator, workbench.builtin_host);
            defer runtime.deinit();

            try std.testing.expect(workbench.commands.get("helix.enable") != null);
            try std.testing.expect(workbench.commands.get("helix.disable") != null);
            try std.testing.expect(workbench.commands.get("helix.toggle") == null);
            try std.testing.expect(!runtime.isEnabled());

            try workbench.quick_access.interface().quick_access.show(">helix");
            defer workbench.quick_access.controller.hide();
            const picker = workbench.quick_access.controller.pickerRef();
            var saw_enable = false;
            var saw_disable = false;
            for (picker.items.items) |entry| {
                if (entry != .item) continue;
                if (std.mem.eql(u8, entry.item.id, "helix.enable")) {
                    try std.testing.expectEqualStrings("Helix: Enable", entry.item.label);
                    saw_enable = true;
                } else if (std.mem.eql(u8, entry.item.id, "helix.disable")) {
                    try std.testing.expectEqualStrings("Helix: Disable", entry.item.label);
                    saw_disable = true;
                }
            }
            try std.testing.expect(saw_enable and saw_disable);

            try workbench.commands.execute("helix.enable");
            try std.testing.expect(runtime.isEnabled());
            try finishSettings(workbench);
            try std.testing.expect(workbench.configuration.?.getBool("helix.enabled", false));
            const insert = ui.KeyEvent{ .key = .{ .char = 'i' } };
            try std.testing.expect(workbench.builtin_host.hasKeyHandlers());
            try std.testing.expect(workbench.builtin_host.dispatchKey(&insert));

            try workbench.commands.execute("helix.disable");
            try std.testing.expect(!runtime.isEnabled());
            try finishSettings(workbench);
            try std.testing.expect(!workbench.configuration.?.getBool("helix.enabled", true));
            try std.testing.expect(runtime.host == null);
            try std.testing.expect(!workbench.builtin_host.hasKeyHandlers());
            try std.testing.expect(!workbench.builtin_host.dispatchKey(&insert));

            const persisted = try tmp.dir.readFile(io, "settings.json", &settings_buffer);
            try std.testing.expect(std.mem.indexOf(u8, persisted, "\"helix.enabled\": false") != null);
        }

        test "Helix runtime: enabling Helix disables and persists Vim off" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "helix.txt", .data = "hello\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "helix.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            const settings_path = settings_buffer[0..settings_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});

            const vim = try VimRuntime.init(allocator, workbench.builtin_host);
            defer vim.deinit();
            const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
            defer helix.deinit();
            vim.setOnEnable(.{ .context = helix, .on_enable = disableHelix });
            helix.setOnEnable(.{ .context = vim, .on_enable = disableVim });

            try workbench.commands.execute("vim.enable");
            try std.testing.expect(vim.isEnabled());
            try std.testing.expect(!helix.isEnabled());
            try std.testing.expectEqual(@as(?@import("../../../vs/editor/common/config/editorOptions.zig").TextEditorCursorStyle, .Block), workbench.activeTab().?.editor.cursorStyleOverride());

            try workbench.commands.execute("helix.enable");
            try std.testing.expect(helix.isEnabled());
            try std.testing.expect(!vim.isEnabled());
            try std.testing.expectEqual(@as(?@import("../../../vs/editor/common/config/editorOptions.zig").TextEditorCursorStyle, .Block), workbench.activeTab().?.editor.cursorStyleOverride());
            try finishSettings(workbench);
            try std.testing.expect(!workbench.configuration.?.getBool("vim.enabled", true));

            try workbench.commands.execute("vim.enable");
            try std.testing.expect(vim.isEnabled());
            try std.testing.expect(!helix.isEnabled());
            try std.testing.expectEqual(@as(?@import("../../../vs/editor/common/config/editorOptions.zig").TextEditorCursorStyle, .Block), workbench.activeTab().?.editor.cursorStyleOverride());
            try finishSettings(workbench);
            try std.testing.expect(!workbench.configuration.?.getBool("helix.enabled", true));
        }
    };
}
