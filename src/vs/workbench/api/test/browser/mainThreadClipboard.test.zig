// Port tests for `src/vs/workbench/api/browser/mainThreadClipboard.ts`.
const std = @import("std");
const MainThreadClipboard = @import("../../browser/mainThreadClipboard.zig").MainThreadClipboard;
const ClipboardService = @import("../../../../platform/clipboard/browser/clipboardService.zig").ClipboardService;
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");

test "MainThreadClipboard: $writeText and $readText round-trip via IClipboardService" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var service = ClipboardService.init(allocator);
    defer service.deinit();

    var actor = MainThreadClipboard.init(service.interface());
    try std.testing.expect((try actor.invoke("$writeText", &.{.{ .json = .{ .string = "hello clipboard" } }}, a)) == .empty);

    const reply = try actor.invoke("$readText", &.{}, a);
    try std.testing.expect(reply == .json);
    try std.testing.expectEqualStrings("hello clipboard", reply.json.string);
}
