// Mounted integration coverage for src/vs/workbench/contrib/terminal/test/browser/terminalEditor.test.ts.

const terminal_ids = @import("../../common/terminal.zig").TerminalCommandId;
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ui = @import("ui");
const TerminalService = @import("../../browser/terminalService.zig").TerminalService;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    const dispatchWindowKey = TestWindow.dispatchWindowKey;
    const launchTestTerminal = native.launchTestTerminal;
    return struct {
        test "Workbench: terminal editor moves the live instance between hosts and closes it once" {
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 96, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
            try workbench.terminal_controller.attachService(service);
            workbench.commands.execute(terminal_ids.new) catch |err| switch (err) {
                error.PtyOpenFailed => return error.SkipZigTest,
                else => return err,
            };
            const instance = service.active().?;
            const doc = workbench.ui_window.document();
            const view = &workbench.terminal_controller.tabbed_view;
            var inputs: usize = 0;
            const listener = try instance.onDidInputData.?.listenSignal(&inputs, struct {
                fn count(n: *usize) !void {
                    n.* += 1;
                }
            }.count);
            const key = ui.KeyEvent{ .key = .{ .char = 'x' } };
            try std.testing.expect(view.terminals.element != null and doc.focusedElement() == view.terminals.element);
            try std.testing.expect(dispatchWindowKey(workbench, &key));
            try std.testing.expectEqual(@as(usize, 1), inputs);
            instance.emulator.feed("session state");
            try workbench.commands.execute(terminal_ids.move_to_editor);
            const pane = workbench.activePane().?;
            const tab = pane.activeTab().?;
            try std.testing.expect(tab.element != null and doc.focusedElement() == tab.element);
            try std.testing.expect(dispatchWindowKey(workbench, &key));
            try std.testing.expectEqual(@as(usize, 2), inputs);
            try std.testing.expectEqual(instance, @import("../../browser/terminalEditorInput.zig").TerminalEditorInput.instanceOf(tab.input).?);
            try std.testing.expectEqual(@as(usize, 0), service.count());
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());
            const keys = &workbench.context_keys;
            try std.testing.expect(keys.getValue("terminalEditorActive").boolean);
            try std.testing.expectEqualStrings("vscode-terminal", keys.getValue("resourceScheme").string);
            try std.testing.expect(keys.getValue("terminalFocus").boolean);
            try std.testing.expectEqual(@as(f64, 1), keys.getValue("terminalCount").number);
            try std.testing.expectEqual(@as(f64, 0), keys.getValue("terminalGroupCount").number);
            try std.testing.expectEqual(instance, workbench.terminal_controller.focusedTerminal().?);
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(1, pane.toolbar_hits.items.len);
            try std.testing.expectEqualStrings(terminal_ids.editor_same_group, pane.toolbar_hits.items[0].id);
            try std.testing.expect(pane.toolbar_hits.items[0].dropdown_start != null);
            try std.testing.expectEqualStrings(terminal_ids.split, pane.title_control.primaryActions()[0].alt.?.id());
            const line = try workbench.ui_window.grid().rowText(allocator, pane.rect.y.snap() + pane.chromeHeight());
            defer allocator.free(line);
            try std.testing.expect(std.mem.indexOf(u8, line, "session state") != null);
            const caret = workbench.ui_window.textCursor() orelse return error.MissingTerminalEditorCaret;
            try std.testing.expectEqual(ui.screen.CursorShape.block, caret.shape);
            try std.testing.expectEqual(pane.rect.y.snap() + pane.chromeHeight(), caret.row);
            try std.testing.expectEqual(pane.rect.x.snap() + "session state".len, caret.col);
            try std.testing.expect(doc.text_cursor.?.owner == tab.element.?);

            // The same element receives reports after repaint. Moving back to
            // the panel must detach the old listener even if its node is retained.
            const element = tab.element.?.retain();
            defer element.release();
            try renderFrame(workbench, &out.writer);
            try std.testing.expectEqual(element, tab.element.?);
            instance.emulator.feed("\x1b[?1000h");
            var press = ui.MouseEvent{ .kind = .down, .button = .left, .x = pane.rect.x.snap() + 1, .y = pane.rect.y.snap() + pane.chromeHeight() };
            _ = try workbench.ui_window.dispatchMouseAt(&press);
            try std.testing.expect(press.default_prevented);
            try std.testing.expect(instance.input_encoder.button_down != null);
            var release = ui.MouseEvent{ .kind = .up, .button = .left, .x = press.x, .y = press.y };
            _ = try workbench.ui_window.dispatchMouseAt(&release);
            try std.testing.expect(release.default_prevented);
            try std.testing.expect(instance.input_encoder.button_down == null);

            // Both mouse reports above also write to the PTY.
            try std.testing.expectEqual(@as(usize, 4), inputs);
            try workbench.commands.execute(terminal_ids.move_to_panel);
            try std.testing.expect(view.terminals.element != null and doc.focusedElement() == view.terminals.element);
            try std.testing.expect(dispatchWindowKey(workbench, &key));
            try std.testing.expectEqual(@as(usize, 5), inputs);
            try std.testing.expect(keys.getValue("terminalFocus").boolean);
            listener.dispose();
            var detached = ui.MouseEvent{ .kind = .down, .button = .left, .x = press.x, .y = press.y };
            workbench.ui_window.document().dispatchMouse(element, &detached);
            try std.testing.expect(!detached.default_prevented);
            try std.testing.expectEqual(@as(usize, 0), service.editor.instances.items.len);
            try std.testing.expectEqual(instance, service.active().?);
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());
            try workbench.terminal_controller.killTerminal();
            try std.testing.expectEqual(@as(usize, 0), workbench.terminal_controller.count());
            try std.testing.expect(!keys.getValue("terminalFocus").boolean);
        }

        test "Workbench: copying a terminal editor opens an independent session in the target group" {
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.init(allocator, io, &.{}, 120, 28);
            defer window.deinit();
            const wb = window.workbench;
            const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
            try wb.terminal_controller.attachService(service);
            wb.commands.execute(terminal_ids.new) catch |err| switch (err) {
                error.PtyOpenFailed => return error.SkipZigTest,
                else => return err,
            };
            const instance = service.active().?;
            try wb.commands.execute(terminal_ids.move_to_editor);
            const source = wb.activePane().?;
            const original = source.activeTab().?;
            const target = try wb.part.addGroup(source, .RIGHT);
            const copy = try target.copyEditor(original, .{ .pinned = true }, wb.group_actions.transfer.copy);
            try std.testing.expectEqual(copy, target.activeTab().?);
            try std.testing.expectEqual(original, source.activeTab().?);
            const Input = @import("../../browser/terminalEditorInput.zig").TerminalEditorInput;
            try std.testing.expect(Input.instanceOf(copy.input).? != instance);
            try std.testing.expectEqual(2, wb.terminal_controller.count());
            try wb.group_actions.closeEditor(target, copy);
            try std.testing.expectEqual(1, wb.terminal_controller.count());
            try std.testing.expectEqual(instance, Input.instanceOf(original.input).?);
        }
    };
}
