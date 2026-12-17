// Test window for the terminal adaptation of workbench.ts. It owns the
// UI window and its document for the lifetime of the mounted workbench.
const std = @import("std");
const ui = @import("ui");
const time_compat = @import("../../../base/common/timeCompat.zig");

const WorkbenchOptions = @import("../../browser/workbench.zig").IWorkbenchOptions;

/// A terminal fixture uses real paths so editor inputs exercise the file service.
pub fn seedFile(allocator: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir, name: []const u8, contents: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
    errdefer allocator.free(path);
    if (std.fs.path.dirname(path)) |directory| {
        std.Io.Dir.cwd().createDirPath(io, directory) catch {};
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
    return path;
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

pub fn grid_attr_italic(grid: *const ui.CellGrid, col: usize, row: usize) bool {
    if (row >= grid.rows or col >= grid.cols) return false;
    return grid.attrs[row * grid.cols + col] & ui.cell.Attr.italic != 0;
}

pub fn TestWindow(comptime Window: type, comptime factory: @import("../../browser/parts/editor/editorPane.zig").EditorViewFactory) type {
    return struct {
        const Self = @This();
        workbench: *Window,
        ui_window: *ui.Window,

        pub fn init(allocator: std.mem.Allocator, io: std.Io, paths: []const []const u8, cols: usize, rows: usize) !Self {
            return initWithOptions(allocator, io, paths, cols, rows, .{}, null);
        }

        pub fn initWithOptions(allocator: std.mem.Allocator, io: std.Io, paths: []const []const u8, cols: usize, rows: usize, options: WorkbenchOptions, previous: ?Window.PreviousState) !Self {
            const ui_window = try allocator.create(ui.Window);
            errdefer allocator.destroy(ui_window);
            try @import("../../electron-browser/terminalHost.zig").initUiWindow(ui_window, allocator, cols, rows);
            errdefer ui_window.deinit();
            const workbench = try @import("../../electron-browser/desktop.main.zig").DesktopMain.open(factory, allocator, io, ui_window, paths, previous, options);
            return .{ .ui_window = ui_window, .workbench = workbench };
        }

        pub fn createFileSerializer(wb: *Window) @import("../../contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer {
            return .{ .allocator = wb.allocator, .io = wb.io, .undo_store = wb.text_model_resolver.undo_store };
        }

        pub fn dispatchWindowKey(workbench: *Window, key: *const ui.KeyEvent) bool {
            var event = key.*;
            return ui.event.dispatchEventInFocusScope(workbench.ui_window.document(), &event, null);
        }

        pub fn dispatchWindowPointer(workbench: *Window, sample: ui.MouseEvent) !void {
            var event = sample;
            _ = try workbench.ui_window.dispatchMouseAt(&event);
        }

        // Keep the caller's sample intact for tests that reuse coordinates.
        pub fn dispatchDomPointer(workbench: *Window, sample: *const ui.MouseEvent) bool {
            var event = sample.*;
            _ = workbench.ui_window.dispatchMouseAt(&event) catch return false;
            return event.document != null;
        }

        pub fn dispatchCapturedPointer(workbench: *Window, mouse: *const ui.MouseEvent) bool {
            defer workbench.window_events.endPointerInput();
            return workbench.window_events.beginPointerInput(.fromMouse(mouse.*));
        }

        pub fn chooseContextMenuItem(wb: *Window, label: []const u8) !void {
            const service = &wb.context_menu_service;
            try std.testing.expect(service.handleKey(&.{ .key = .home }));
            const count = service.current.?.items.items.len;
            for (0..count) |_| {
                if (service.current.?.popup.?.focusedItem()) |item| {
                    if (std.mem.eql(u8, item.label, label)) {
                        try std.testing.expect(service.handleKey(&.{ .key = .enter }));
                        return;
                    }
                }
                try std.testing.expect(service.handleKey(&.{ .key = .down }));
            }
            return error.TestUnexpectedResult;
        }

        pub fn dispatchOverlayPointer(workbench: *Window, event: *ui.MouseEvent) !bool {
            const target = try workbench.ui_window.elementFromPoint(event.x, event.y) orelse return false;
            if (!workbench.layout.isOverlayTarget(target)) return false;
            _ = try workbench.ui_window.dispatchMouseAt(event);
            return true;
        }

        pub fn pumpOpenForTests(workbench: *Window) void {
            var guard: usize = 0;
            while (workbench.editor_opening.pending_opens.items.len != 0 and guard < 1000) : (guard += 1) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (workbench.editor_opening.pending_opens.items.len != 0) std.Io.sleep(workbench.async_io, .fromMilliseconds(1), .awake) catch {};
            }
        }

        pub fn waitForContributions(wb: *Window) !void {
            const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (wb.contributions.idle_phase != null) {
                const now = time_compat.milliTimestamp(std.testing.io);
                if (now >= deadline) return error.WorkbenchContributionsTimeout;
                _ = wb.window_events.dispatch(now);
            }
        }

        pub fn restoreContributions(wb: *Window) !void {
            if (!wb.lifecycle.phase.reached(.Restored)) try wb.lifecycle.setPhase(.Restored);
            try waitForContributions(wb);
        }

        pub fn eventuallyContributions(wb: *Window) !void {
            try restoreContributions(wb);
            if (!wb.lifecycle.phase.reached(.Eventually)) try wb.lifecycle.setPhase(.Eventually);
            try waitForContributions(wb);
        }

        pub fn deinit(self: Self) void {
            const allocator = self.ui_window.allocator;
            self.workbench.deinit();
            self.ui_window.deinit();
            allocator.destroy(self.ui_window);
        }
    };
}
