// Port of `src/vs/workbench/api/browser/mainThreadTelemetry.ts`.
// Terminal adaptation: Minecode has no telemetry backend (`supportsTelemetry`
// is false), so telemetry is initialized to `TelemetryLevel.NONE` (0) and
// incoming `$publicLog` / `$publicLog2` notifications are accepted as no-ops.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");

pub const MainThreadTelemetry = struct {
    pub const Host = struct {
        context: *anyopaque,
        initialize_level: *const fn (*anyopaque, i64, bool) anyerror!void,
    };

    host: ?Host = null,

    pub fn init(host: ?Host) MainThreadTelemetry {
        return .{ .host = host };
    }

    pub fn attach(self: *MainThreadTelemetry) !void {
        const host = self.host orelse return;
        // TelemetryLevel.NONE = 0, supportsTelemetry = false.
        try host.initialize_level(host.context, 0, false);
    }

    pub fn invoke(method: []const u8, args: []const rpc.Arg, arena: Allocator) rpc.HandlerReply {
        _ = args;
        if (std.mem.eql(u8, method, "$publicLog") or std.mem.eql(u8, method, "$publicLog2")) {
            return .empty;
        }
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadTelemetry.nid, method, arena);
    }
};
