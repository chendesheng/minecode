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
        test "Helix runtime: user selection keybindings and runCommands" {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "text.txt", .data = "abcdef\nabcdef\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "keybindings.json", .data =
                \\[
                \\ {"key":"g g","when":"editorTextFocus && helix.mode == normal","command":"helix.select_mode"},
                \\ {"key":"o","when":"editorTextFocus && helix.mode == select","command":"helix.flip_selections"},
                \\ {"key":"escape","when":"editorTextFocus && helix.mode == select","command":"runCommands",
                \\  "args":{"commands":["helix.collapse_selection","helix.keep_primary_selection","helix.normal_mode"]}}
                \\]
            });
            var file: [std.Io.Dir.max_path_bytes]u8 = undefined;
            var keys: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const file_len = try tmp.dir.realPathFile(io, "text.txt", &file);
            const keys_len = try tmp.dir.realPathFile(io, "keybindings.json", &keys);
            const window = try TestWindow.init(std.testing.allocator, io, &.{file[0..file_len]}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            wb.focusEditor();
            try wb.setKeybindingsPaths(&.{keys[0..keys_len]});
            _ = try wb.window_keybindings.get();
            const runtime = try HelixRuntime.init(std.testing.allocator, wb.builtin_host);
            defer runtime.deinit();
            try runtime.enable();
            const editor = wb.activeTab().?.editor;
            const Command = @import("../../../vs/editor/contrib/helix/browser/helixEngine.zig").Command;
            inline for (comptime std.meta.tags(Command)) |command| {
                try std.testing.expect(wb.commands.get("helix." ++ @tagName(command)) != null);
            }
            // The resolver owns both successful and canceled user chords.
            for ("go") |k| _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = k } });
            try std.testing.expect(!wb.window_keybindings.inChordMode());
            try std.testing.expectEqualStrings("normal", wb.context_keys.getValue("helix.mode").string);
            for ("ggllC") |k| try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = k } }));
            try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .text = "o" } }));
            try std.testing.expectEqualStrings("select", wb.context_keys.getValue("helix.mode").string);
            try std.testing.expectEqual(@as(usize, 1), editor.getSelection().getPosition().column);
            try std.testing.expect(TestWindow.dispatchWindowKey(wb, &.{ .key = .escape }));
            try std.testing.expectEqualStrings("normal", wb.context_keys.getValue("helix.mode").string);
            const selections = try editor.getSelectionsWithAllocator(std.testing.allocator);
            defer std.testing.allocator.free(selections);
            try std.testing.expectEqual(1, selections.len);
            try std.testing.expect(editor.getSelection().isEmpty());
            try std.testing.expectEqual(@as(usize, 2), editor.getSelection().getPosition().lineNumber);
            // A pending find consumes o as its argument. A prefix consumes
            // Escape without running the Select-mode sequence.
            for ("vfo") |k| _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = k } });
            try std.testing.expectEqualStrings("select", wb.context_keys.getValue("helix.mode").string);
            _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = 'g' } });
            _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .escape });
            try std.testing.expectEqualStrings("select", wb.context_keys.getValue("helix.mode").string);
            // The save and the resolver update are separate events. Wait for
            // the profile watcher to remove the override in the active editor.
            var updated = false;
            const listener = try wb.window_keybindings.on_did_update_keybindings.listenDisposable(&updated, struct {
                fn changed(_: void, flag: *bool) !void {
                    flag.* = true;
                }
            }.changed);
            defer listener.dispose();
            try wb.file_service_api.writeFile(.{ .scheme = "file", .path = .{ .raw = keys[0..keys_len] } }, "[]", .{ .create = true, .overwrite = true });
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (!updated and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 1);
            }
            try std.testing.expect(updated);
            _ = TestWindow.dispatchWindowKey(wb, &.{ .key = .{ .char = 'o' } });
            try std.testing.expectEqualStrings("insert", wb.context_keys.getValue("helix.mode").string);
            try wb.commands.execute("helix.normal_mode");
            try std.testing.expectEqualStrings("normal", wb.context_keys.getValue("helix.mode").string);
            runtime.disable();
            try std.testing.expect(wb.context_keys.getValue("helix.mode") == .undefined_value);
            try std.testing.expect(wb.commands.get("helix.flip_selections") == null);
        }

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
            workbench.quick_access.controller.hide();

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
            try std.testing.expect(workbench.builtin_host.extensions.get("minecode.helix") == null);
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
