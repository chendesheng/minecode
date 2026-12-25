// Port of the terminal subset of
// `src/vs/workbench/api/browser/mainThreadExtensionService.ts`.
//
// Activation-start bookkeeping prevents removing an extension once its code
// has started; activation timing feeds runtime status. Performance marks and
// browser-URI translation remain no-ops/identity.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const ActivationTimes = @import("../../services/extensions/common/extensions.zig").ActivationTimes;
const protocol = @import("../common/extHost.protocol.zig");

pub const Host = struct {
    context: *anyopaque,
    on_will_activate: *const fn (context: *anyopaque, identifier: []const u8) anyerror!void,
    on_did_activate: *const fn (context: *anyopaque, identifier: []const u8, times: ActivationTimes) anyerror!void,
    as_browser_uri: *const fn (context: *anyopaque, uri: std.json.Value) std.json.Value,
    get_extension: ?*const fn (context: *anyopaque, identifier: []const u8, arena: Allocator) anyerror!?std.json.Value = null,
    activate_extension: ?*const fn (context: *anyopaque, identifier: std.json.Value, reason: std.json.Value) anyerror!void = null,
};

pub const MainThreadExtensionService = struct {
    host: Host,

    pub fn invoke(self: *MainThreadExtensionService, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$onWillActivateExtension")) {
            const identifier = valueArg(args, 0) orelse return error.InvalidArguments;
            if (identifier != .object) return error.InvalidArguments;
            const value = identifier.object.get("value") orelse return error.InvalidArguments;
            if (value != .string) return error.InvalidArguments;
            try self.host.on_will_activate(self.host.context, value.string);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$onDidActivateExtension")) {
            const identifier = identifierArg(args) orelse return error.InvalidArguments;
            const reason = valueArg(args, 4) orelse return error.InvalidArguments;
            if (reason != .object) return error.InvalidArguments;
            const startup = reason.object.get("startup") orelse return error.InvalidArguments;
            const activation_event = reason.object.get("activationEvent") orelse return error.InvalidArguments;
            if (startup != .bool or activation_event != .string) return error.InvalidArguments;
            try self.host.on_did_activate(self.host.context, identifier, .{
                .code_loading_time = numberArg(args, 1) orelse return error.InvalidArguments,
                .activate_call_time = numberArg(args, 2) orelse return error.InvalidArguments,
                .activate_resolved_time = numberArg(args, 3) orelse return error.InvalidArguments,
                .startup = startup.bool,
                .activation_event = activation_event.string,
            });
            return .empty;
        }
        if (std.mem.eql(u8, method, "$asBrowserUri")) {
            const uri = valueArg(args, 0) orelse return error.InvalidArguments;
            return .{ .json = self.host.as_browser_uri(self.host.context, uri) };
        }
        if (std.mem.eql(u8, method, "$getExtension")) {
            const id_value = valueArg(args, 0) orelse return .empty;
            const id = if (id_value == .string) id_value.string else if (id_value == .object) blk: {
                const v = id_value.object.get("value") orelse return .empty;
                break :blk if (v == .string) v.string else return .empty;
            } else return .empty;
            if (self.host.get_extension) |lookup| {
                if (try lookup(self.host.context, id, arena)) |desc| return .{ .json = desc };
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$activateExtension")) {
            const id_value = valueArg(args, 0) orelse return error.InvalidArguments;
            const reason = valueArg(args, 1) orelse std.json.Value.null;
            if (self.host.activate_extension) |activate| {
                try activate(self.host.context, id_value, reason);
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$onExtensionActivationError") or std.mem.eql(u8, method, "$onExtensionRuntimeError")) {
            const identifier = identifierArg(args) orelse return error.InvalidArguments;
            const data = valueArg(args, 1) orelse return error.InvalidArguments;
            const message = if (data == .object) data.object.get("message") orelse .null else data;
            std.log.warn("{s}: {s}: {s}", .{ identifier, method, if (message == .string) message.string else "unknown extension error" });
            return .empty;
        }
        // Performance marks are intentionally not collected by the terminal.
        if (std.mem.eql(u8, method, "$setPerformanceMarks")) return .empty;
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadExtensionService.nid, method, arena);
    }
};

fn valueArg(args: []const rpc.Arg, index: usize) ?std.json.Value {
    if (index >= args.len or args[index] != .json) return null;
    return args[index].json;
}

fn identifierArg(args: []const rpc.Arg) ?[]const u8 {
    const identifier = valueArg(args, 0) orelse return null;
    if (identifier != .object) return null;
    const value = identifier.object.get("value") orelse return null;
    return if (value == .string) value.string else null;
}

fn numberArg(args: []const rpc.Arg, index: usize) ?f64 {
    return switch (valueArg(args, index) orelse return null) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => null,
    };
}
