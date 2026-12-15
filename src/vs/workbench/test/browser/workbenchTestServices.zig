// Test window for the terminal adaptation of workbench.ts. It owns the
// UI window and its document for the lifetime of the mounted workbench.
const std = @import("std");
const ui = @import("ui");

const WorkbenchOptions = @import("../../browser/workbench.zig").IWorkbenchOptions;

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
            ui_window.* = try ui.Window.init(allocator, .{ .cols = @max(cols, 1), .rows = @max(rows, 1) });
            errdefer ui_window.deinit();
            const doc = ui_window.document();
            doc.setRoot(try doc.createElement(.div));
            var services = try @import("../../workbench.desktop.main.zig").createServices(allocator);
            defer services.deinit();
            const workbench = try Window.init(allocator, io, factory, ui_window, &services, options, previous);
            errdefer workbench.deinit();
            _ = try workbench.startup();
            for (paths) |path| try workbench.openPath(path);
            return .{ .ui_window = ui_window, .workbench = workbench };
        }

        pub fn deinit(self: Self) void {
            const allocator = self.ui_window.allocator;
            self.workbench.deinit();
            self.ui_window.deinit();
            allocator.destroy(self.ui_window);
        }
    };
}
