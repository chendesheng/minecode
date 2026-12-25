// Port of `src/vs/workbench/api/browser/mainThreadSecretState.ts`.
// Maps extension IDs to `"extension:<id>"` scopes in `SecretStorageService`
// and forwards `onDidChangeSecret` notifications to `ExtHostSecretState`.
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
    host: ?*manager.HostManager = null,
    listener: ?usize = null,

    pub fn attach(self: *SecretState, host: *manager.HostManager) !void {
        self.host = host;
        const store = self.secrets orelse return;
        if (self.listener == null) {
            self.listener = try store.onDidChangeSecret.listen(self, onSecretChanged);
        }
    }

    pub fn deinit(self: *SecretState) void {
        if (self.listener) |id| {
            if (self.secrets) |store| store.onDidChangeSecret.unlisten(id);
            self.listener = null;
        }
        self.host = null;
        self.secrets = null;
    }

    fn onSecretChanged(change: secrets.Change, self: *SecretState) !void {
        const host = self.host orelse return;
        const prefix = "extension:";
        if (!std.mem.startsWith(u8, change.scope, prefix)) return;
        const ext = change.scope[prefix.len..];
        var arena = std.heap.ArenaAllocator.init(host.allocator);
        defer arena.deinit();
        var event: std.json.ObjectMap = .empty;
        try event.put(arena.allocator(), "extensionId", .{ .string = ext });
        try event.put(arena.allocator(), "key", .{ .string = change.key });
        try host.notify(proxy(protocol.ExtHostContext.ExtHostSecretState), "$onDidChangePassword", &.{.{ .json = .{ .object = event } }});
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
        } else return ext_host_proxy.unsupportedActorReply(protocol.MainThreadSecretState.nid, method, arena);
        // When `attach` subscribed to `onDidChangeSecret`, `store.set`/`remove`
        // already notified the host. Only notify directly if unattached.
        if (self.listener == null) {
            var event: std.json.ObjectMap = .empty;
            try event.put(arena, "extensionId", .{ .string = ext });
            try event.put(arena, "key", .{ .string = key });
            try host.notify(proxy(protocol.ExtHostContext.ExtHostSecretState), "$onDidChangePassword", &.{.{ .json = .{ .object = event } }});
        }
        return .empty;
    }

    fn string(args: []const rpc.Arg, i: usize) ?[]const u8 {
        if (i >= args.len or args[i] != .json or args[i].json != .string) return null;
        return args[i].json.string;
    }
};
