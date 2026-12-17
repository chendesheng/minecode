// Mounted integration coverage for src/vs/workbench/test/browser/parts/editor/editorGroupWatermark.test.ts.

const Editor = @import("../../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const editor_group_watermark = @import("../../../../browser/parts/editor/editorGroupWatermark.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../workbenchTestServices.zig");

/// Exercise the installed commands and real group lifecycle through the desktop test window.
pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const frameText = native.frameText;
    return struct {
        test "Workbench: empty editor renders the watermark and runs its shortcuts" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "watermark.txt", "");
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 90, 32);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();

            try renderFrame(workbench, &out.writer);
            const initial = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(initial);
            try std.testing.expect(std.mem.indexOf(u8, initial, "▟████▙▄  ▗▄████████▀▘▐██████") != null);
            const commands = std.mem.indexOf(u8, initial, "Show All Commands").?;
            const terminal = std.mem.indexOf(u8, initial, "Toggle Terminal").?;
            const search = std.mem.indexOf(u8, initial, "Find in Files").?;
            try std.testing.expect(commands < terminal and terminal < search);
            try std.testing.expect(std.mem.indexOf(u8, initial, "Ctrl+Shift+P") != null);

            const pane = workbench.activePane().?;
            const group = pane.dom.?.group;
            try std.testing.expect(group.isFocusableFlag());
            try std.testing.expectEqualStrings("Editor Group 1 (empty)", group.getAttribute("aria-label").?);
            const watermark = &pane.watermark.?;
            const commands_row = watermark.shortcuts.?.firstChild().?;
            const terminal_row = commands_row.next.?;
            const search_row = terminal_row.next.?;
            const label_x = commands_row.firstChild().?.next.?.boundingRect().floatX();
            try std.testing.expectEqual(label_x, terminal_row.firstChild().?.next.?.boundingRect().floatX());
            try std.testing.expectEqual(label_x, search_row.firstChild().?.next.?.boundingRect().floatX());
            const doc = workbench.ui_window.document();
            var tab_key = ui.KeyEvent{ .key = .tab };
            try std.testing.expectEqual(group, doc.focusedElement() orelse return error.ExpectedEmptyGroupFocus);
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab_key, null));
            try std.testing.expectEqual(group, tab_key.target.?);
            try std.testing.expectEqual(commands_row, watermark.root.ownerDocument().focusedElement().?);
            var leave = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &leave, null));
            try std.testing.expectEqual(group, doc.focusedElement().?);
            tab_key = .{ .key = .tab };
            try std.testing.expect(ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &tab_key, null));
            var down_key = ui.KeyEvent{ .key = .down };
            doc.dispatchEvent(&down_key);
            try std.testing.expect(down_key.default_prevented);
            try std.testing.expectEqual(terminal_row, watermark.root.ownerDocument().focusedElement().?);
            var up_key = ui.KeyEvent{ .key = .up };
            doc.dispatchEvent(&up_key);
            try std.testing.expect(up_key.default_prevented);
            try std.testing.expectEqual(commands_row, watermark.root.ownerDocument().focusedElement().?);
            var enter_key = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(workbench.quick_access.before_paint == null);
            doc.dispatchEvent(&enter_key);
            try std.testing.expect(enter_key.default_prevented);
            try std.testing.expect(workbench.quick_access.before_paint != null);
            try std.testing.expect(workbench.quick_access.isOpen());
            var escape = ui.KeyEvent{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(workbench.quick_access.before_paint == null);

            const hit = search_row.firstChild().?.prev.?.boundingRect();
            var mouse = ui.MouseEvent{ .kind = .move, .x = hit.x.snap(), .y = hit.y.snap() };
            _ = try workbench.ui_window.dispatchMouseAt(&mouse);
            try std.testing.expectEqual(ui.Pointer.pointer, (try workbench.ui_window.pointerAt(mouse.x, mouse.y)).?);
            mouse.kind = .down;
            mouse.button = .left;
            _ = try workbench.ui_window.dispatchMouseAt(&mouse);
            try std.testing.expect(mouse.default_prevented);
            try std.testing.expectEqualStrings("search", workbench.activity_bar_part.active_id.?);

            try workbench.openPath(path);
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(!group.isFocusableFlag());
            try std.testing.expect(group.getAttribute("aria-label") == null);
            try std.testing.expectEqual(ui.style.Display.none, watermark.root.declaredDisplay());
            try std.testing.expect(workbench.activeTab() != null);
            _ = try workbench.closeActive();
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(ui.style.Display.block, watermark.root.declaredDisplay());
        }

        test "Workbench: watermark tips respond to resized panes, settings, and keybindings" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const path = try seedFile(allocator, io, &tmp, "watermark-keybindings.json",
                \\[
                \\  { "key": "ctrl+alt+g", "command": "workbench.action.showCommands" },
                \\  { "key": "alt+shift+t", "command": "-workbench.action.terminal.toggleTerminal" }
                \\]
            );
            defer allocator.free(path);
            const settings_path = try seedFile(allocator, io, &tmp, "watermark-settings.json", "{}");
            defer allocator.free(settings_path);
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 90, 32);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings_path});
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);

            const watermark = &workbench.activePane().?.watermark.?;
            const old_rows = watermark.shortcuts.?;
            try workbench.setKeybindingsPaths(&.{path});
            // The service event replaces the rows before the next layout or paint.
            try std.testing.expect(watermark.shortcuts != null and watermark.shortcuts != old_rows);
            try workbench.resize(90, 12);
            try renderFrame(workbench, &out.writer);
            const short = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(short);
            try std.testing.expect(std.mem.indexOf(u8, short, "Ctrl+Alt+G") != null);
            try std.testing.expect(std.mem.indexOf(u8, short, "Find in Files") != null);
            try std.testing.expect(std.mem.indexOf(u8, short, "Toggle Terminal") == null);
            try std.testing.expect(std.mem.indexOf(u8, short, "▗▄██▙▄▖") == null);

            try workbench.setUserConfigurationValue(editor_group_watermark.settings_key, .{ .bool = false });
            try workbench.resize(90, 32);
            try renderFrame(workbench, &out.writer);
            try std.testing.expect(watermark.subscription == null);
            const inactive = try frameText(allocator, workbench.ui_window.grid());
            defer allocator.free(inactive);
            try std.testing.expect(std.mem.indexOf(u8, inactive, "▗▄██▙▄▖") != null);
            try std.testing.expect(std.mem.indexOf(u8, inactive, "Show All Commands") == null);
            const doc = workbench.ui_window.document();
            var tab_key = ui.KeyEvent{ .key = .tab };
            doc.dispatchEvent(&tab_key);
            try std.testing.expect(workbench.activePane().?.watermark.?.rowAt(doc.focusedElement()) == null);
        }
    };
}
