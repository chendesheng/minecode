// Port of `src/vs/workbench/api/browser/mainThreadConsole.ts`.
// Terminal adaptation: forwards extension-host console entries to std.log
// (errors/warnings at warn level, other severities at debug level) instead of
// a browser DevTools console.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");

pub const MainThreadConsole = struct {
    pub fn invoke(method: []const u8, args: []const rpc.Arg, arena: Allocator) rpc.HandlerReply {
        if (!std.mem.eql(u8, method, "$logExtensionHostMessage")) {
            return ext_host_proxy.unsupportedActorReply(protocol.MainThreadConsole.nid, method, arena);
        }
        if (args.len == 0 or args[0] != .json or args[0].json != .object) return .empty;
        const entry = args[0].json.object;
        const severity = if (entry.get("severity")) |v| (if (v == .string) v.string else "log") else "log";
        const arguments = if (entry.get("arguments")) |v| (if (v == .string) v.string else "") else "";
        if (std.mem.eql(u8, severity, "error")) {
            std.log.warn("[Extension Host] {s}", .{arguments});
        } else if (std.mem.eql(u8, severity, "warn")) {
            std.log.warn("[Extension Host] {s}", .{arguments});
        } else {
            std.log.debug("[Extension Host] ({s}) {s}", .{ severity, arguments });
        }
        return .empty;
    }
};
