// Test window for the terminal adaptation of workbench.ts. It owns the
// UI window and its document for the lifetime of the mounted workbench.
const std = @import("std");
const ui = @import("ui");
const time_compat = @import("../../../base/common/timeCompat.zig");

pub const WorkbenchOptions = @import("../../browser/workbench.zig").IWorkbenchOptions;

pub fn expectLine(model: anytype, line: usize, expected: []const u8) !void {
    const content = try model.getLineContent(line);
    defer content.deinit();
    try std.testing.expectEqualStrings(expected, content.items);
}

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

pub fn seedBinary(
    allocator: std.mem.Allocator,
    io: std.Io,
    tmp: *std.testing.TmpDir,
    name: []const u8,
    contents: []const u8,
) ![]u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = contents });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPathFile(io, name, &buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

pub const test_png_1x1 = [_]u8{
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
    0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
    0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
    0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
};

pub fn isItalic(window: *ui.Window, col: usize, row: usize) bool {
    const grid = window.grid();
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
            return initWithTestIds(allocator, io, paths, cols, rows, options, previous, false);
        }

        pub fn initWithTestIds(allocator: std.mem.Allocator, io: std.Io, paths: []const []const u8, cols: usize, rows: usize, options: WorkbenchOptions, previous: ?Window.PreviousState, test_ids: bool) !Self {
            const ui_window = try allocator.create(ui.Window);
            errdefer allocator.destroy(ui_window);
            try @import("../../electron-browser/terminalHost.zig").initUiWindowWithOptions(ui_window, allocator, cols, rows, .{ .test_ids = test_ids });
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

        pub fn clickActivity(workbench: *Window, y: usize) !void {
            var event = ui.MouseEvent{ .kind = .down, .button = .left, .x = 1, .y = y };
            try dispatchWindowPointer(workbench, event);
            event.kind = .up;
            try dispatchWindowPointer(workbench, event);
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

        pub fn findPanelTitleActionCell(wb: *Window, id: []const u8) ?usize {
            const panel_part_mod = @import("../../browser/parts/panel/panelPart.zig");
            const rect = wb.geometry().panelRect();
            for (panel_part_mod.titleActionsStart(&wb.panel_part, rect)..rect.right().snap()) |x| {
                if (panel_part_mod.hitTitleAction(&wb.panel_part, rect, x, rect.y.snap())) |hit| {
                    if (std.mem.eql(u8, hit, id)) return x;
                }
            }
            return null;
        }

        pub fn clickStatusEntry(workbench: *Window, id: []const u8) !bool {
            const part = workbench.statusbar.main_part;
            const handle = part.model.findHandle(id) orelse return false;
            const y = ui.cell.snap(workbench.geometry().statusBarRect().y);
            const width = ui.cell.snap(workbench.geometry().statusBarRect().w);
            var x: usize = 0;
            while (x < width) : (x += 1) {
                const hit = part.hitAt(x, y) catch null;
                if (hit) |value| {
                    switch (value) {
                        .entry => |candidate| if (candidate == handle) {
                            var event = ui.MouseEvent{
                                .kind = .down,
                                .x = x,
                                .y = y,
                                .button = .left,
                            };
                            _ = try workbench.ui_window.dispatchMouseAt(&event);
                            event.kind = .up;
                            _ = try workbench.ui_window.dispatchMouseAt(&event);
                            return true;
                        },
                        .part => {},
                    }
                }
            }
            return false;
        }

        pub fn closeQuickAccess(workbench: *Window) !void {
            var escape = ui.KeyEvent{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(!workbench.isQuickAccessOpen());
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
