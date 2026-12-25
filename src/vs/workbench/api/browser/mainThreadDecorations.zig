// Port of `src/vs/workbench/api/browser/mainThreadDecorations.ts`.
// Terminal adaptation: `DecorationsService` queries providers synchronously on
// render, so each registered extension provider keeps a per-URI cache backed by
// asynchronous `$provideDecorations` RPC requests and invalidates on
// `$onDidChange`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const decorations = @import("../../services/decorations/common/decorations.zig");
const DecorationsService = @import("../../services/decorations/browser/decorationsService.zig").DecorationsService;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;

pub const HostProxy = struct {
    context: *anyopaque,
    request: *const fn (*anyopaque, []const u8, []const rpc.Arg, rpc.ReplyCallback) anyerror!IDisposable,
};

pub const MainThreadDecorations = struct {
    allocator: Allocator,
    service: ?*DecorationsService,
    proxy: HostProxy,
    providers: std.AutoHashMapUnmanaged(u32, *Provider) = .empty,

    const CachedEntry = struct {
        color: ?[]u8 = null,
        tooltip: ?[]u8 = null,
        has_data: bool = false,

        fn deinit(self: *CachedEntry, allocator: Allocator) void {
            if (self.color) |c| allocator.free(c);
            if (self.tooltip) |t| allocator.free(t);
        }

        fn toData(self: *const CachedEntry) ?decorations.IDecorationData {
            if (!self.has_data) return null;
            return .{ .color = self.color, .tooltip = self.tooltip };
        }
    };

    const PendingRequest = struct {
        provider: *Provider,
        request_id: u32,
        key: []u8,
        uri_str: []u8,
        rpc_handle: IDisposable = .none,

        fn onReply(context: *anyopaque, reply: rpc.Reply) void {
            const self: *PendingRequest = @ptrCast(@alignCast(context));
            const provider = self.provider;
            provider.removePending(self);
            defer {
                provider.owner.allocator.free(self.key);
                provider.owner.allocator.free(self.uri_str);
                provider.owner.allocator.destroy(self);
            }
            if (reply != .json or reply.json != .object) return;
            var id_buf: [16]u8 = undefined;
            const id_key = std.fmt.bufPrint(&id_buf, "{d}", .{self.request_id}) catch return;
            const raw = reply.json.object.get(id_key) orelse return;
            // Upstream DecorationData tuple: [bubble, tooltip, letter, themeColor]
            var entry = CachedEntry{};
            if (raw == .array and raw.array.items.len >= 1) {
                if (raw.array.items.len > 1 and raw.array.items[1] == .string) {
                    entry.tooltip = provider.owner.allocator.dupe(u8, raw.array.items[1].string) catch null;
                }
                if (raw.array.items.len > 3 and raw.array.items[3] == .object) {
                    if (raw.array.items[3].object.get("id")) |id_val| if (id_val == .string) {
                        entry.color = provider.owner.allocator.dupe(u8, id_val.string) catch null;
                    };
                }
                entry.has_data = entry.color != null or entry.tooltip != null;
            }
            const gop = provider.cache.getOrPut(provider.owner.allocator, self.key) catch {
                entry.deinit(provider.owner.allocator);
                return;
            };
            if (gop.found_existing) {
                gop.value_ptr.deinit(provider.owner.allocator);
            } else {
                gop.key_ptr.* = provider.owner.allocator.dupe(u8, self.key) catch {
                    _ = provider.cache.remove(self.key);
                    entry.deinit(provider.owner.allocator);
                    return;
                };
            }
            gop.value_ptr.* = entry;
            if (std.Uri.parse(self.uri_str)) |uri| {
                provider.on_did_change.fire(uri) catch {};
            } else |_| {}
        }
    };

    const Provider = struct {
        owner: *MainThreadDecorations,
        handle: u32,
        next_request_id: u32 = 0,
        on_did_change: Emitter(std.Uri),
        registration: IDisposable = .none,
        cache: std.StringHashMapUnmanaged(CachedEntry) = .empty,
        in_flight: std.StringHashMapUnmanaged(void) = .empty,
        pending: std.ArrayList(*PendingRequest) = .empty,

        fn removePending(self: *Provider, target: *PendingRequest) void {
            if (self.in_flight.fetchRemove(target.key)) |entry| {
                self.owner.allocator.free(entry.key);
            }
            for (self.pending.items, 0..) |item, idx| {
                if (item == target) {
                    _ = self.pending.swapRemove(idx);
                    return;
                }
            }
        }

        fn provideDecorations(context: *anyopaque, resource: std.Uri) ?decorations.IDecorationData {
            const self: *Provider = @ptrCast(@alignCast(context));
            const a = self.owner.allocator;
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const key = std_uri.resourceKey(scratch.allocator(), resource) catch return null;
            if (self.cache.getPtr(key)) |cached| {
                return cached.toData();
            }
            if (!self.in_flight.contains(key)) {
                self.enqueue(resource, key) catch {};
            }
            return null;
        }

        fn enqueue(self: *Provider, resource: std.Uri, key: []const u8) !void {
            const a = self.owner.allocator;
            const owned_key = try a.dupe(u8, key);
            errdefer a.free(owned_key);
            const in_flight_key = try a.dupe(u8, key);
            errdefer a.free(in_flight_key);
            const uri_str = try std_uri.encodedResource(a, resource);
            errdefer a.free(uri_str);

            self.next_request_id +%= 1;
            if (self.next_request_id == 0) self.next_request_id = 1;
            const req_id = self.next_request_id;

            const req = try a.create(PendingRequest);
            errdefer a.destroy(req);
            req.* = .{ .provider = self, .request_id = req_id, .key = owned_key, .uri_str = uri_str };

            try self.in_flight.put(a, in_flight_key, {});
            errdefer if (self.in_flight.fetchRemove(key)) |entry| a.free(entry.key);
            try self.pending.append(a, req);
            errdefer _ = self.pending.pop();

            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var item: std.json.ObjectMap = .empty;
            try item.put(arena.allocator(), "id", .{ .integer = req_id });
            try item.put(arena.allocator(), "uri", try std_uri.jsonComponents(arena.allocator(), resource));
            var requests = std.json.Array.init(arena.allocator());
            try requests.append(.{ .object = item });

            req.rpc_handle = try self.owner.proxy.request(
                self.owner.proxy.context,
                "$provideDecorations",
                &.{ .{ .json = .{ .integer = self.handle } }, .{ .json = .{ .array = requests } } },
                .{ .context = req, .callback = PendingRequest.onReply },
            );
        }

        fn clearCache(self: *Provider) void {
            var it = self.cache.iterator();
            while (it.next()) |entry| {
                self.owner.allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(self.owner.allocator);
            }
            self.cache.clearRetainingCapacity();
        }

        fn destroy(self: *Provider) void {
            const a = self.owner.allocator;
            self.registration.dispose();
            while (self.pending.pop()) |req| {
                req.rpc_handle.dispose();
                a.free(req.key);
                a.free(req.uri_str);
                a.destroy(req);
            }
            self.pending.deinit(a);
            var flight_it = self.in_flight.keyIterator();
            while (flight_it.next()) |k| a.free(k.*);
            self.in_flight.deinit(a);
            self.clearCache();
            self.cache.deinit(a);
            self.on_did_change.deinit();
            a.destroy(self);
        }
    };

    pub fn init(allocator: Allocator, service: ?*DecorationsService, proxy: HostProxy) MainThreadDecorations {
        return .{ .allocator = allocator, .service = service, .proxy = proxy };
    }

    pub fn deinit(self: *MainThreadDecorations) void {
        var it = self.providers.valueIterator();
        while (it.next()) |provider| provider.*.destroy();
        self.providers.deinit(self.allocator);
    }

    pub fn invoke(self: *MainThreadDecorations, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (args.len == 0 or args[0] != .json or args[0].json != .integer) return error.InvalidArguments;
        const handle = std.math.cast(u32, args[0].json.integer) orelse return error.InvalidArguments;
        if (std.mem.eql(u8, method, "$registerDecorationProvider")) {
            if (self.providers.fetchRemove(handle)) |old| old.value.destroy();
            const provider = try self.allocator.create(Provider);
            errdefer self.allocator.destroy(provider);
            provider.* = .{
                .owner = self,
                .handle = handle,
                .on_did_change = Emitter(std.Uri).init(self.allocator),
            };
            errdefer provider.on_did_change.deinit();
            if (self.service) |service| {
                provider.registration = try service.registerDecorationsProvider(.{
                    .context = provider,
                    .on_did_change = &provider.on_did_change,
                    .provide_decorations = Provider.provideDecorations,
                });
            }
            errdefer provider.registration.dispose();
            try self.providers.put(self.allocator, handle, provider);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$onDidChange")) {
            const provider = self.providers.get(handle) orelse return .empty;
            if (args.len > 1 and args[1] == .json and args[1].json == .array and args[1].json.array.items.len > 0) {
                for (args[1].json.array.items) |raw_uri| {
                    const encoded = std_uri.encodedResourceFromJson(arena, raw_uri) catch continue;
                    const uri = std.Uri.parse(encoded) catch continue;
                    const key = std_uri.resourceKey(arena, uri) catch continue;
                    if (provider.cache.fetchRemove(key)) |removed| {
                        self.allocator.free(removed.key);
                        var val = removed.value;
                        val.deinit(self.allocator);
                    }
                    provider.on_did_change.fire(uri) catch {};
                }
            } else {
                provider.clearCache();
                if (self.service) |service| service.on_did_change_decorations.fire(null) catch {};
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$unregisterDecorationProvider")) {
            if (self.providers.fetchRemove(handle)) |entry| entry.value.destroy();
            return .empty;
        }
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadDecorations.nid, method, arena);
    }
};
