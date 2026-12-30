// Runtime enable/disable commands for the built-in Vim extension.

const std = @import("std");
const ui = @import("ui");
const VimRuntime = @import("../src/vimRuntime.zig").VimRuntime;
const time_compat = @import("../../../vs/base/common/timeCompat.zig");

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
        test "Vim runtime: enable/disable persist and control the key handler" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "vim.txt", .data = "hello\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "vim.txt", &path_buffer);
            const relative = path_buffer[0..relative_len];
            var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
            const settings_path = settings_buffer[0..settings_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            const runtime = try VimRuntime.init(allocator, workbench.builtin_host);
            defer runtime.deinit();

            try std.testing.expect(workbench.commands.get("vim.enable") != null);
            try std.testing.expect(workbench.commands.get("vim.disable") != null);
            try std.testing.expect(workbench.commands.get("vim.toggle") == null);
            try std.testing.expect(!runtime.isEnabled());

            try workbench.quick_access.interface().quick_access.show(">vim");
            defer workbench.quick_access.controller.hide();
            const picker = workbench.quick_access.controller.pickerRef();
            var saw_enable = false;
            var saw_disable = false;
            for (picker.items.items) |entry| {
                if (entry != .item) continue;
                if (std.mem.eql(u8, entry.item.id, "vim.enable")) {
                    try std.testing.expectEqualStrings("Vim: Enable", entry.item.label);
                    saw_enable = true;
                } else if (std.mem.eql(u8, entry.item.id, "vim.disable")) {
                    try std.testing.expectEqualStrings("Vim: Disable", entry.item.label);
                    saw_disable = true;
                }
            }
            try std.testing.expect(saw_enable and saw_disable);
            workbench.quick_access.controller.hide();

            try workbench.commands.execute("vim.enable");
            try std.testing.expect(runtime.isEnabled());
            try finishSettings(workbench);
            try std.testing.expect(workbench.configuration.?.getBool("vim.enabled", false));
            const insert = ui.KeyEvent{ .key = .{ .char = 'i' } };
            try std.testing.expect(workbench.builtin_host.hasKeyHandlers());
            try std.testing.expect(workbench.builtin_host.dispatchKey(&insert));
            try std.testing.expectEqualStrings("insert", workbench.context_keys.getValue("vim.mode").string);
            const escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(workbench.builtin_host.dispatchKey(&escape));
            try std.testing.expectEqualStrings("normal", workbench.context_keys.getValue("vim.mode").string);

            try workbench.commands.execute("vim.disable");
            try std.testing.expect(!runtime.isEnabled());
            try finishSettings(workbench);
            try std.testing.expect(!workbench.configuration.?.getBool("vim.enabled", true));
            try std.testing.expect(workbench.builtin_host.extensions.get("minecode.vim") == null);
            try std.testing.expect(workbench.context_keys.getValue("vim.mode") == .undefined_value);
            try std.testing.expect(!workbench.builtin_host.hasKeyHandlers());
            try std.testing.expect(!workbench.builtin_host.dispatchKey(&insert));

            const persisted = try tmp.dir.readFile(io, "settings.json", &settings_buffer);
            try std.testing.expect(std.mem.indexOf(u8, persisted, "\"vim.enabled\": false") != null);
        }
    };
}
