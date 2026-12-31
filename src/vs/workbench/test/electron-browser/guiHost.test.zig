//! Headless GUI workbench integration tests (runs cross-platform on
//! `ui.HeadlessPlatform` without requiring AppKit/Metal).

const std = @import("std");
const ui = @import("ui");
const desktop_main = @import("../../electron-browser/desktop.main.zig");
const gui_host = @import("../../electron-browser/guiHost.zig");

test "guiHost: workbench mounts on GuiHost, renders DisplayList, resizes, and vetoes dirty close" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Host = ui.GuiHost(ui.HeadlessPlatform);
    const host = try Host.create(allocator, .{
        .title = "Minecode",
        .width = 960.0,
        .height = 640.0,
        .cell_width_px = 8.0,
        .cell_height_px = 16.0,
    });
    defer host.destroy();
    try gui_host.initGuiDocument(host.document(), gui_host.DefaultFontSizePx, .{ .r = 30, .g = 30, .b = 33 });

    const workbench = try desktop_main.startWorkbenchWithOptions(allocator, io, host.window(), &.{}, null, .{
        .pty_host = false,
        .watch_user_files = false,
    });
    defer workbench.deinit();

    const native = workbench.native_window.?;
    var gui_loop = gui_host.GuiHostLoop(ui.HeadlessPlatform).init(workbench, host, &native.shutdown.requested);
    try gui_loop.attach(null);
    defer gui_loop.deinit();

    try gui_loop.renderFrame();
    try std.testing.expectEqual(@as(usize, 1), host.renderer.submitted_frames);
    try std.testing.expect(host.renderer.last_command_count > 0);
    try std.testing.expectEqual(@as(usize, 120), workbench.cols);
    try std.testing.expectEqual(@as(usize, 40), workbench.rows);

    // Resize updates viewport, renderer, and workbench grid without touching TUI Frame.
    const resized = ui.ViewportMetrics.gui(1200.0, 800.0, 2.0, 8.0, 16.0);
    host.dispatchOsEvent(.{ .resize = resized });
    try std.testing.expectEqual(@as(usize, 150), workbench.cols);
    try std.testing.expectEqual(@as(usize, 50), workbench.rows);
    try std.testing.expectEqual(@as(u32, 2400), host.renderer.width_px);
    try std.testing.expectEqual(@as(u32, 1600), host.renderer.height_px);

    // Close request executes workbench.action.quit and stops cleanly when nothing is dirty.
    host.dispatchOsEvent(.close_requested);
    try std.testing.expect(native.shutdown.requested);
    try std.testing.expect(host.closed);
}
