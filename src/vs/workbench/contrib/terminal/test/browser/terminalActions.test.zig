// Mounted integration coverage for src/vs/workbench/contrib/terminal/test/browser/terminalActions.test.ts.

const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const TerminalService = @import("../../browser/terminalService.zig").TerminalService;
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype, comptime native: type) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const launchTestTerminal = native.launchTestTerminal;
    const launchFakeTerminal = native.launchFakeTerminal;
    return struct {
        test "terminal command overrides follow changes and detach on configuration replacement" {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try seedFile(a, std.testing.io, &tmp, "terminal.json",
                \\{"terminal.integrated.commandsToSkipShell":["-workbench.action.quickOpen","test.add","-test.add","test.add"]}
            );
            defer a.free(settings);
            const window = try TestWindow.init(a, std.testing.io, &.{}, 70, 20);
            defer window.deinit();
            const wb = window.workbench;
            const controller = &wb.terminal_controller;
            try wb.setUserSettingsPaths(&.{settings});
            try std.testing.expect(!controller.skipsShell("workbench.action.quickOpen"));
            try std.testing.expect(controller.skipsShell("test.add"));
            try wb.configuration.?.updateValue("terminal.integrated.commandsToSkipShell", null, .USER);
            try std.testing.expect(controller.skipsShell("workbench.action.quickOpen"));
            try std.testing.expect(!controller.skipsShell("test.add"));
            try wb.setUserSettingsPaths(&.{});
            try std.testing.expect(controller.skipsShell("workbench.action.quickOpen"));
        }

        test "Workbench: new terminal creates one tab and hover does not act" {
            if (builtin.os.tag == .windows) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const service = try TerminalService.init(allocator, io, .{ .launch = launchTestTerminal });
            try workbench.terminal_controller.attachService(service);

            workbench.terminal_controller.newTerminal() catch |err| switch (err) {
                error.PtyOpenFailed => return error.SkipZigTest,
                else => return err,
            };
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

            const TerminalView = @import("../../browser/terminalWindowController.zig").Controller;
            try std.testing.expect(workbench.views_api.getActiveViewWithId(TerminalView) == &workbench.terminal_controller);
            try workbench.views_api.closeView(TerminalView.ID);
            try std.testing.expect(!workbench.views_api.isViewVisible(TerminalView.ID));
            try std.testing.expect(workbench.views_api.getViewWithId(TerminalView) == &workbench.terminal_controller);

            // Toggling the panel with a terminal present must not create another.
            try workbench.terminal_controller.showTerminal();
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

            try workbench.terminal_controller.action_services.showMenu(.switch_instance, workbench.context_menu_api, .{ .x = 1, .y = 1 });
            const switch_menu = workbench.context_menu_service.current.?;
            try std.testing.expectEqual(@as(usize, 1), switch_menu.items.items.len);
            try std.testing.expect(switch_menu.items.items[0].checked);
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .home }));
            try std.testing.expect(workbench.context_menu_service.handleKey(&.{ .key = .enter }));
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

            const panel = workbench.geometry().panelRect();
            const view = &workbench.terminal_controller.tabbed_view;
            const layout = view.layoutForService(panel, service);
            try std.testing.expect(layout.sash_x == null);
            const expected_cols: u16 = @intCast(ui.cell.snap(layout.terminal.w));
            const expected_rows: u16 = @intCast(ui.cell.snap(layout.terminal.h));
            const first = service.at(0).?;
            try std.testing.expectEqual(expected_cols, first.cols);
            try std.testing.expectEqual(expected_rows, first.rows);

            const title_y = panel.y.snap();
            var plus_x = panel.x.snap();
            while (view.hitTest(service, plus_x, title_y) != .new_terminal) : (plus_x += 1) {
                if (plus_x >= panel.right().snap()) return error.TestUnexpectedResult;
            }
            var move = ui.MouseEvent{ .kind = .move, .x = plus_x, .y = title_y };
            _ = try workbench.ui_window.dispatchMouseAt(&move);
            try std.testing.expect(move.default_prevented);
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

            var right = ui.MouseEvent{ .kind = .down, .button = .right, .x = plus_x, .y = title_y };
            _ = try workbench.ui_window.dispatchMouseAt(&right);
            try std.testing.expect(right.default_prevented);
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.count());

            var click = ui.MouseEvent{ .kind = .down, .button = .left, .x = plus_x, .y = title_y };
            _ = try workbench.ui_window.dispatchMouseAt(&click);
            try std.testing.expect(click.default_prevented);
            try std.testing.expectEqual(@as(usize, 2), workbench.terminal_controller.count());
            // Both terminals resize when the second instance reveals the side list.
            const with_tabs = view.layoutForService(panel, service);
            try std.testing.expect(with_tabs.sash_x != null);
            try std.testing.expectEqual(with_tabs.terminal.right().add(ui.LayoutUnit.one), with_tabs.tabs.x);
            const resized_cols: u16 = @intCast(ui.cell.snap(with_tabs.terminal.w));
            try std.testing.expectEqual(resized_cols, first.cols);
            const second = service.at(1).?;
            try std.testing.expectEqual(resized_cols, second.cols);
            try std.testing.expectEqual(expected_rows, second.rows);

            // The tab strip switches on a left press only.
            try std.testing.expectEqual(@as(usize, 1), service.group.active);
            var tab_move = ui.MouseEvent{ .kind = .move, .x = ui.cell.snap(with_tabs.tabs.x) + 1, .y = ui.cell.snap(with_tabs.tabs.y) };
            _ = try workbench.ui_window.dispatchMouseAt(&tab_move);
            try std.testing.expect(tab_move.default_prevented);
            try std.testing.expectEqual(@as(usize, 1), service.group.active);
            var tab_right = ui.MouseEvent{ .kind = .down, .button = .right, .x = ui.cell.snap(with_tabs.tabs.x) + 1, .y = ui.cell.snap(with_tabs.tabs.y) };
            _ = try workbench.ui_window.dispatchMouseAt(&tab_right);
            try std.testing.expect(tab_right.default_prevented);
            try std.testing.expectEqual(@as(usize, 1), service.group.active);
            var escape: ui.KeyEvent = .{ .key = .escape };
            try std.testing.expect(workbench.context_menu_service.handleKey(&escape));
            var tab_click = ui.MouseEvent{ .kind = .down, .button = .left, .x = ui.cell.snap(with_tabs.tabs.x) + 1, .y = ui.cell.snap(with_tabs.tabs.y) };
            _ = try workbench.ui_window.dispatchMouseAt(&tab_click);
            try std.testing.expect(tab_click.default_prevented);
            try std.testing.expectEqual(@as(usize, 0), service.group.active);
        }

        test "Workbench: switching to the terminal view creates one terminal" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try seedFile(allocator, io, &tmp, "terminal-view.json", "{}");
            defer allocator.free(settings);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings});
            const service = try TerminalService.init(allocator, io, .{ .launch = launchFakeTerminal });
            try workbench.terminal_controller.attachService(service);

            try workbench.showProblems();
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqual(@as(usize, 0), service.count());
            try std.testing.expect(try workbench.openPanelContainer("terminal"));
            try std.testing.expectEqual(@as(usize, 1), service.count());
            try std.testing.expectEqualStrings("terminal", workbench.geometry().activePanelId());
            try std.testing.expectEqual(.panel, workbench.focus);
            try std.testing.expect(service.active().?.view_focused);
            try std.testing.expect(workbench.context_keys.getValue("terminalViewShowing").boolean);
            try std.testing.expect(workbench.context_keys.getValue("terminalFocus").boolean);

            // Switching away and back keeps the existing terminal.
            try workbench.showProblems();
            try std.testing.expect(try workbench.openPanelContainer("terminal"));
            try std.testing.expectEqual(@as(usize, 1), service.count());
            try std.testing.expectEqualStrings("terminal", workbench.geometry().activePanelId());

            // Focusing the visible view after the last terminal closes creates
            // the replacement.
            try workbench.setUserConfigurationValue("terminal.integrated.hideOnLastClosed", .{ .bool = false });
            try workbench.terminal_controller.killTerminal();
            try std.testing.expectEqual(@as(usize, 0), service.count());
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expect(try workbench.openPanelContainer("terminal"));
            try std.testing.expectEqual(@as(usize, 1), service.count());
            try std.testing.expect(service.active().?.view_focused);
        }

        test "Workbench: terminal view hideOnStartup hides before creating the first terminal" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings = try seedFile(allocator, io, &tmp, "terminal-hide-on-startup.json", "{}");
            defer allocator.free(settings);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 70, 20);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.setUserSettingsPaths(&.{settings});
            try workbench.setUserConfigurationValue("terminal.integrated.hideOnStartup", .{ .string = "whenEmpty" });
            const service = try TerminalService.init(allocator, io, .{ .launch = launchFakeTerminal });
            try workbench.terminal_controller.attachService(service);
            try workbench.showProblems();
            try std.testing.expect(try workbench.openPanelContainer("terminal"));
            try std.testing.expect(!workbench.geometry().panelShown());
            try std.testing.expectEqual(@as(usize, 0), service.count());

            // The first view initialization has passed; a later explicit open
            // creates a terminal.
            try std.testing.expect(try workbench.openPanelContainer("terminal"));
            try std.testing.expect(workbench.geometry().panelShown());
            try std.testing.expectEqual(@as(usize, 1), service.count());
        }
    };
}
