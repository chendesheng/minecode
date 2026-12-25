// Port of `src/vs/workbench/api/browser/mainThreadUrls.ts`.
// Registers extension URI handlers and constructs application callback URIs
// (`minecode://<extension-id>/...`) for OAuth and external redirect flows.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const std_uri = @import("../../../base/common/stdUri.zig");

pub const MainThreadUrls = struct {
    pub const Host = struct {
        context: *anyopaque,
        handle_external_uri: *const fn (*anyopaque, u32, std.json.Value) anyerror!void,
    };

    allocator: Allocator,
    host: ?Host = null,
    scheme: []const u8 = "minecode",
    handlers: std.AutoHashMapUnmanaged(u32, []u8) = .empty,

    pub fn init(allocator: Allocator, host: ?Host) MainThreadUrls {
        return .{ .allocator = allocator, .host = host };
    }

    pub fn deinit(self: *MainThreadUrls) void {
        var it = self.handlers.valueIterator();
        while (it.next()) |ext_id| self.allocator.free(ext_id.*);
        self.handlers.deinit(self.allocator);
    }

    /// Dispatches an incoming external callback URI whose authority matches a
    /// registered extension URI handler. Returns true if a handler matched.
    pub fn dispatchExternalUri(self: *MainThreadUrls, uri: std.Uri) !bool {
        const authority = if (uri.host) |host| switch (host) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        } else return false;
        var it = self.handlers.iterator();
        while (it.next()) |entry| {
            if (!std.ascii.eqlIgnoreCase(entry.value_ptr.*, authority)) continue;
            const host = self.host orelse return false;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const json_uri = try std_uri.jsonComponents(arena.allocator(), uri);
            try host.handle_external_uri(host.context, entry.key_ptr.*, json_uri);
            return true;
        }
        return false;
    }

    pub fn invoke(self: *MainThreadUrls, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$registerUriHandler")) {
            if (args.len < 2 or args[0] != .json or args[0].json != .integer or args[1] != .json) return error.InvalidArguments;
            const handle = std.math.cast(u32, args[0].json.integer) orelse return error.InvalidArguments;
            const ext_id = extractExtensionId(args[1].json) orelse return error.InvalidArguments;
            const owned = try self.allocator.dupe(u8, ext_id);
            errdefer self.allocator.free(owned);
            const gop = try self.handlers.getOrPut(self.allocator, handle);
            if (gop.found_existing) self.allocator.free(gop.value_ptr.*);
            gop.value_ptr.* = owned;
            return .empty;
        }
        if (std.mem.eql(u8, method, "$unregisterUriHandler")) {
            if (args.len == 0 or args[0] != .json or args[0].json != .integer) return error.InvalidArguments;
            const handle = std.math.cast(u32, args[0].json.integer) orelse return error.InvalidArguments;
            if (self.handlers.fetchRemove(handle)) |entry| self.allocator.free(entry.value);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$createAppUri")) {
            if (args.len == 0 or args[0] != .json or args[0].json != .object) return error.InvalidArguments;
            var components = try rpc.cloneJsonValue(arena, args[0].json);
            try components.object.put(arena, "scheme", .{ .string = self.scheme });
            try components.object.put(arena, "$mid", .{ .integer = 1 });
            return .{ .json = components };
        }
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadUrls.nid, method, arena);
    }
};

fn extractExtensionId(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        .object => |obj| blk: {
            const v = obj.get("value") orelse break :blk null;
            break :blk if (v == .string) v.string else null;
        },
        else => null,
    };
}
