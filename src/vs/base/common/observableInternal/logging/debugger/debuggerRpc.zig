// Port of the host-specific half of
// `src/vs/base/common/observableInternal/logging/debugger/debuggerRpc.ts`.
//
// Upstream registers a callback on `globalThis.$$debugValueEditor_debugChannels`
// so the VS Code Debug Value Editor extension can attach a debug channel. Zig
// has no equivalent global object or cross-process extension hook. The port
// therefore exposes an explicit `DebugChannelRegistry` that the host owns and
// passes to the debugger integration; there is no process-wide global.
//
// The transport-independent request/notification behavior lives in `rpc.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("rpc.zig");

/// Explicit replacement for the JavaScript `globalThis` channel registry.
pub const DebugChannelRegistry = struct {
    allocator: Allocator,
    channels: std.StringArrayHashMapUnmanaged(ChannelEntry) = .{},

    pub const ChannelEntry = struct {
        context: *anyopaque,
        /// Returns the handler side for a newly attached debug host.
        attach: *const fn (context: *anyopaque) rpc.Side,
    };

    pub fn init(allocator: Allocator) DebugChannelRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *DebugChannelRegistry) void {
        self.channels.deinit(self.allocator);
    }

    pub fn register(self: *DebugChannelRegistry, channel_id: []const u8, entry: ChannelEntry) !void {
        try self.channels.put(self.allocator, channel_id, entry);
    }

    pub fn attach(self: *DebugChannelRegistry, channel_id: []const u8) ?rpc.Side {
        const entry = self.channels.get(channel_id) orelse return null;
        return entry.attach(entry.context);
    }
};

test "DebugChannelRegistry attaches an explicit channel" {
    const Probe = struct {
        fn attach(_: *anyopaque) rpc.Side {
            return .{};
        }
    };
    var registry = DebugChannelRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.register("observable", .{ .context = undefined, .attach = Probe.attach });
    const side = registry.attach("observable");
    try std.testing.expect(side != null);
    try std.testing.expect(registry.attach("missing") == null);
}
