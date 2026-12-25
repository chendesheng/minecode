// Port tests for `src/vs/workbench/api/browser/mainThreadConsole.ts` and
// `src/vs/workbench/api/browser/mainThreadTelemetry.ts`.
const std = @import("std");
const MainThreadConsole = @import("../../browser/mainThreadConsole.zig").MainThreadConsole;
const MainThreadTelemetry = @import("../../browser/mainThreadTelemetry.zig").MainThreadTelemetry;
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");

test "MainThreadConsole: accepts $logExtensionHostMessage without error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entry = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"type\":\"log\",\"severity\":\"info\",\"arguments\":\"[\\\"hello\\\"]\"}", .{});
    const reply = MainThreadConsole.invoke("$logExtensionHostMessage", &.{.{ .json = entry }}, a);
    try std.testing.expect(reply == .empty);
}

test "MainThreadTelemetry: initializes level to NONE and accepts $publicLog/$publicLog2" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Spy = struct {
        level: i64 = -1,
        supports: bool = true,
        fn initLevel(ctx: *anyopaque, level: i64, supports: bool) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.level = level;
            self.supports = supports;
        }
    };
    var spy = Spy{};
    var actor = MainThreadTelemetry.init(.{ .context = &spy, .initialize_level = Spy.initLevel });
    try actor.attach();
    try std.testing.expectEqual(@as(i64, 0), spy.level);
    try std.testing.expect(!spy.supports);

    try std.testing.expect(MainThreadTelemetry.invoke("$publicLog", &.{.{ .json = .{ .string = "evt" } }}, a) == .empty);
    try std.testing.expect(MainThreadTelemetry.invoke("$publicLog2", &.{.{ .json = .{ .string = "evt2" } }}, a) == .empty);
}
