// Native event delivery and presented terminal output shared by mounted
// workbench tests. Production startup never imports this fixture.
const std = @import("std");
const ui = @import("ui");
const Workbench = @import("../vs/workbench/electron-browser/terminalHost.zig").TerminalWorkbench;
const SearchEditorInput = @import("../vs/workbench/contrib/searchEditor/browser/searchEditorInput.zig").SearchEditorInput;

comptime {
    if (!@import("builtin").is_test) @compileError("Window fixture requires a test build");
}

pub fn frameText(allocator: std.mem.Allocator, grid: *const ui.CellGrid) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    var row: usize = 0;
    while (row < grid.rows) : (row += 1) {
        const line = try grid.rowText(allocator, row);
        defer allocator.free(line);
        try text.appendSlice(allocator, line);
        try text.append(allocator, '\n');
    }
    return text.toOwnedSlice(allocator);
}

pub fn pumpSidebarForTests(workbench: *Workbench) void {
    const sidebar = workbench.explorer.view orelse return;
    var guard: usize = 0;
    while (sidebar.hasPendingLoad() and guard < 1000) : (guard += 1) {
        _ = sidebar.pollLoad();
        if (sidebar.hasPendingLoad()) std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
    }
}

pub fn waitForSearch(workbench: *Workbench) !void {
    const Signal = ui.WakeSignal;
    const clock = @import("../vs/base/common/timeCompat.zig");
    var signal = try Signal.init();
    defer signal.deinit();
    workbench.window_events.setWake(.{ .context = &signal, .signal = Signal.notify });
    defer workbench.window_events.setWake(null);
    const end = clock.milliTimestamp(std.testing.io) + 5000;
    while (true) {
        const sidebar_busy = if (workbench.search_window.view) |view| view.isSearchPending() else false;
        const tab = workbench.activeTab();
        const editor_busy = if (tab != null and SearchEditorInput.fromBase(tab.?.input) != null) SearchEditorInput.fromBase(tab.?.input).?.search_editor.isSearchPending() else false;
        if (!sidebar_busy and !editor_busy) return;
        const now = clock.milliTimestamp(std.testing.io);
        if (now >= end) return error.SearchCompletionTimeout;
        const timeout = workbench.window_events.nextTimeout(now, @intCast(end - now));
        if (timeout > 0) {
            if (@import("builtin").os.tag == .windows) {
                const native = struct {
                    extern "kernel32" fn WaitForSingleObject(handle: std.os.windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
                };
                if (native.WaitForSingleObject(signal.handles, @intCast(timeout)) == 0xffffffff) return error.SearchWaitFailed;
            } else {
                var fds = [_]std.posix.pollfd{.{ .fd = signal.handles[0], .events = std.posix.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&fds, timeout) > 0) signal.drain();
            }
        }
        const ready_at = clock.milliTimestamp(std.testing.io);
        if (ready_at >= end) return error.SearchCompletionTimeout;
        _ = workbench.window_events.dispatch(ready_at);
    }
}

pub fn sendDragMouse(workbench: *Workbench, report: usize, x: usize, y: usize, release: bool) !void {
    var buf: [64]u8 = undefined;
    const bytes = try std.fmt.bufPrint(&buf, "\x1b[<{d};{d};{d}{c}", .{ report, x + 1, y + 1, @as(u8, if (release) 'm' else 'M') });
    var decoded = try ui.input.decode(workbench.allocator, bytes);
    defer decoded.deinit(workbench.allocator);
    try std.testing.expectEqual(@as(usize, 1), decoded.items.len);
    const mouse = &decoded.items[0].mouse;
    _ = try workbench.window_events.dispatchPointerInput(workbench.ui_window, mouse);
}

pub fn finishConfigurationUpdates(workbench: *Workbench) !void {
    const service = workbench.configuration orelse return;
    for (0..5000) |_| {
        if (service.update_group.token.load(.acquire) == null) return;
        _ = workbench.window_events.dispatch(@import("../vs/base/common/timeCompat.zig").milliTimestamp(std.testing.io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return error.ConfigurationUpdateTimedOut;
}

pub fn waitForSaveCompletion(workbench: *Workbench, completion: enum { closed, next_dialog, quit }) !void {
    const clock = @import("../vs/base/common/timeCompat.zig");
    const deadline = clock.milliTimestamp(std.testing.io) + 5000;
    while (clock.milliTimestamp(std.testing.io) < deadline) {
        const done = switch (completion) {
            .closed => workbench.tabCount() == 0,
            .next_dialog => workbench.isDialogOpen(),
            .quit => workbench.lifecycle.will_shutdown,
        };
        if (done) return;
        _ = workbench.window_events.dispatch(clock.milliTimestamp(std.testing.io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return error.SaveTimeout;
}

pub fn dispatchWindowShortcut(workbench: *Workbench, key: *const ui.KeyEvent) bool {
    var event = key.*;
    workbench.ui_window.document().dispatchEvent(&event);
    return event.default_prevented;
}

// Full-label checks and the 80x24 reference frames use a 28-column sash.
// Fresh windows exercise Layout's client-dependent default separately.
pub fn setWideSidebar(wb: *Workbench) !void {
    try wb.layout.setSize(.sidebar, 28);
}

pub fn findPanelTitleRow(allocator: std.mem.Allocator, workbench: *Workbench) ![]u8 {
    const title = workbench.geometry().panelRect();
    return workbench.ui_window.grid().rowText(allocator, ui.cell.snap(title.y));
}

const terminal_service_mod = @import("../vs/workbench/contrib/terminal/browser/terminalService.zig");
const ext_host = @import("../vs/workbench/contrib/terminal/browser/terminalProcessExtHostProxy.zig");
pub fn launchTestTerminal(service: *terminal_service_mod.TerminalService, allocator: std.mem.Allocator) anyerror!*terminal_service_mod.TerminalInstance {
    const instance = try terminal_service_mod.TerminalInstance.create(allocator, service.io, service.next_id, .{
        .shell = "/bin/true",
        .profile_name = "true",
    });
    service.next_id += 1;
    return instance;
}

/// Cross-platform launch seam for mounted tests that should create a
/// terminal without spawning a native process.
pub fn launchFakeTerminal(service: *terminal_service_mod.TerminalService, allocator: std.mem.Allocator) anyerror!*terminal_service_mod.TerminalInstance {
    const instance = try terminal_service_mod.TerminalInstance.create(allocator, service.io, service.next_id, .{
        .shell = "shell",
        .profile_name = "shell",
        .extension_pty = .{ .context = undefined, .request = noopHostRequest },
    });
    service.next_id += 1;
    return instance;
}

fn noopHostRequest(_: *anyopaque, _: usize, _: ext_host.Request) anyerror!void {}
