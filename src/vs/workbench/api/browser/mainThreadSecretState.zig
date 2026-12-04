// Bridge for extension `context.secrets` over the platform secret store.
// The previous session-only map lived here; persistence now belongs to
// `vs/platform/secrets`, so this file only maps extension ids to a scope and
// notifies the extension host.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const protocol = @import("../common/extHost.protocol.zig");
const proxy = ext_host_proxy.identifierFromEnum;
const secrets = @import("../../../platform/secrets/common/secrets.zig");
const A = std.mem.Allocator;

pub const SecretState = struct {
    secrets: ?*secrets.SecretStorageService = null,

    pub fn deinit(self: *SecretState) void {
        self.secrets = null;
    }

    pub fn invoke(self: *SecretState, host: *manager.HostManager, method: []const u8, args: []const rpc.Arg, arena: A) !rpc.HandlerReply {
        const store = self.secrets orelse return error.SecretStorageUnavailable;
        const ext = string(args, 0) orelse return error.InvalidArguments;
        const scope = try std.mem.concat(arena, u8, &.{ "extension:", ext });
        if (std.mem.eql(u8, method, "$getKeys")) {
            var keys = std.json.Array.init(arena);
            for (try store.keys(arena, scope)) |key| try keys.append(.{ .string = key });
            return .{ .json = .{ .array = keys } };
        }
        const key = string(args, 1) orelse return error.InvalidArguments;
        if (std.mem.eql(u8, method, "$getPassword")) {
            return if (store.get(scope, key)) |value| .{ .json = .{ .string = value } } else .empty;
        }
        if (std.mem.eql(u8, method, "$setPassword")) {
            const value = string(args, 2) orelse return error.InvalidArguments;
            try store.set(scope, key, value);
        } else if (std.mem.eql(u8, method, "$deletePassword")) {
            try store.remove(scope, key);
        } else return error.UnsupportedSecretStateOperation;
        var event: std.json.ObjectMap = .empty;
        try event.put(arena, "extensionId", .{ .string = ext });
        try event.put(arena, "key", .{ .string = key });
        try host.notify(proxy(protocol.ExtHostContext.ExtHostSecretState), "$onDidChangePassword", &.{.{ .json = .{ .object = event } }});
        return .empty;
    }

    fn string(args: []const rpc.Arg, i: usize) ?[]const u8 {
        if (i >= args.len or args[i] != .json or args[i].json != .string) return null;
        return args[i].json.string;
    }
};
