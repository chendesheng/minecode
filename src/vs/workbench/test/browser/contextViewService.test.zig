// Mounted integration coverage for src/vs/workbench/test/browser/contextViewService.test.ts.

const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const window_fixture = @import("workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const renderFrame = Desktop.renderFrame;
    return struct {
        test "Workbench: context view renders on show and relayouts only on container layout" {
            const Probe = struct {
                renders: usize = 0,
                layouts: usize = 0,
                hides: usize = 0,
                parent: ?*ui.Node = null,
                fn render(ctx: *anyopaque, parent: *ui.Node) !void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.renders += 1;
                    self.parent = parent;
                }
                fn layout(ctx: *anyopaque, parent: *ui.Node) !void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    if (self.parent == parent) self.layouts += 1;
                }
                fn hide(ctx: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.hides += 1;
                }
            };
            var probe = Probe{};
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 22);
            defer window.deinit();
            const wb = window.workbench;
            var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer out.deinit();
            try renderFrame(wb, &out.writer);
            const service = wb.context_view_api;
            try service.showContextView(.{ .context = &probe, .render = Probe.render, .layout = Probe.layout, .on_hide = Probe.hide });
            try renderFrame(wb, &out.writer);
            try renderFrame(wb, &out.writer);
            try std.testing.expectEqual(1, probe.renders);
            try std.testing.expectEqual(0, probe.layouts);
            try wb.resize(92, 25);
            try std.testing.expect(probe.layouts > 0);
            const count = probe.layouts;
            service.hideContextView();
            try wb.resize(80, 22);
            try std.testing.expectEqual(count, probe.layouts);
            try std.testing.expectEqual(1, probe.hides);
        }
    };
}
