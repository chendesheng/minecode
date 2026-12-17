// Mounted integration coverage for src/vs/workbench/contrib/terminalContrib/suggest/test/browser/terminalSuggestAddon.test.ts.

const std = @import("std");
const window_fixture = @import("../../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    return struct {
        test "Workbench: terminal suggest requests belong to each terminal and detach on close" {
            const api = @import("../../browser/terminalCompletionService.zig");
            const Suggest = @import("../../browser/terminal.suggest.contribution.zig").TerminalSuggestContribution;
            const Instance = @import("../../../../terminal/browser/terminalInstance.zig").TerminalInstance;
            const Proxy = @import("../../../../terminal/browser/terminalProcessExtHostProxy.zig");
            const Request = struct {
                pending: ?api.Results = null,
                disposed: bool = false,
                fn provide(ctx: *anyopaque, _: *Instance, _: []const u8, _: usize, result: api.Results) !void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.pending = result;
                }
                fn cancel(ctx: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.pending = null;
                }
                fn dispose(ctx: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    std.debug.assert(self.pending == null);
                    self.disposed = true;
                }
                fn reply(self: *@This()) bool {
                    const result = self.pending orelse return false;
                    self.pending = null;
                    result.accept(result.context, &.{});
                    return true;
                }
            };
            const Provider = struct {
                requests: [2]Request = .{ .{}, .{} },
                count: usize = 0,
                fn create(context: *anyopaque) !api.Session {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const request = &self.requests[self.count];
                    self.count += 1;
                    return .{ .service = .{ .context = request, .provide = Request.provide, .cancel_fn = Request.cancel }, .disposable = .{ .context = request, .disposeFn = Request.dispose } };
                }
                fn process(_: *anyopaque, _: usize, _: Proxy.Request) !void {}
            };
            var provider = Provider{};
            const window = try TestWindow.init(std.testing.allocator, std.testing.io, &.{}, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            const service = try wb.terminal_controller.ensureService();
            const host = Proxy.Host{ .context = &provider, .request = Provider.process };
            const a = try service.createExtensionTerminal(.{ .extension_pty = host, .name = "A" });
            const b = try service.createExtensionTerminal(.{ .extension_pty = host, .name = "B" });
            const first = a.getContribution(Suggest) orelse return error.MissingTerminalContribution;
            const second = b.getContribution(Suggest) orelse return error.MissingTerminalContribution;
            try std.testing.expect(first != second);
            const registration = try wb.terminal_controller.suggest.service.registerTerminalCompletionProvider(.{ .context = &provider, .create = Provider.create });
            try std.testing.expectEqual(0, provider.count);
            a.emulator.feed("\x1b]133;A\x07$ \x1b]133;B\x07git");
            b.emulator.feed("\x1b]133;A\x07$ \x1b]133;B\x07ls");
            try first.requestCompletions();
            try second.requestCompletions();
            try std.testing.expectEqual(2, provider.count);
            try std.testing.expect(provider.requests[0].pending != null);
            try std.testing.expect(provider.requests[1].pending != null);
            try std.testing.expect(service.disposePanelInstance(a.id, .user));
            try std.testing.expect(provider.requests[0].disposed);
            try std.testing.expect(!provider.requests[0].reply());
            try std.testing.expect(provider.requests[1].pending != null);
            registration.dispose();
            try std.testing.expect(provider.requests[1].disposed);
            try std.testing.expect(!provider.requests[1].reply());
            try std.testing.expectEqual(second, b.getContribution(Suggest).?);
        }
    };
}
