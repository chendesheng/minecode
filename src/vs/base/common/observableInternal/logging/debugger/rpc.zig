// Port of `src/vs/base/common/observableInternal/logging/debugger/rpc.ts`.
//
// Adaptation: JavaScript uses proxy objects so `connection.api.requests.foo()`
// is dispatched by property name. Zig has no proxies, so the transport is
// exposed as explicit `notify(name, args)` / `request(name, args)` methods and
// the receiving side registers named callbacks. The wire messages stay the
// upstream `[method, args]` shape using `std.json.Value`; a result/error
// envelope is returned for requests. There is no thenable concept, so the
// upstream "API proxies are not thenable" case becomes a direct dispatch test.
const std = @import("std");
const Allocator = std.mem.Allocator;
const json = std.json;

pub const Value = json.Value;

pub const RpcError = error{
    UnknownNotification,
    UnknownRequest,
    InvalidMessage,
    RequestFailed,
};

pub const RpcRequestResult = union(enum) {
    result: Value,
    err: Value,
};

pub const IChannel = struct {
    context: *anyopaque,
    sendNotification: *const fn (context: *anyopaque, data: Value) void,
    sendRequest: *const fn (context: *anyopaque, data: Value) anyerror!RpcRequestResult,

    pub fn notify(self: IChannel, data: Value) void {
        self.sendNotification(self.context, data);
    }

    pub fn request(self: IChannel, data: Value) !RpcRequestResult {
        return self.sendRequest(self.context, data);
    }
};

pub const NotificationHandler = struct {
    name: []const u8,
    context: *anyopaque,
    callback: *const fn (context: *anyopaque, args: []const Value) anyerror!void,
};

pub const RequestHandler = struct {
    name: []const u8,
    context: *anyopaque,
    callback: *const fn (context: *anyopaque, args: []const Value) anyerror!Value,
};

pub const Side = struct {
    notifications: []const NotificationHandler = &.{},
    requests: []const RequestHandler = &.{},
};

/// A typed connection over an `IChannel`. The connection owns an arena used
/// only for the lifetime of one outgoing message; the channel must copy a
/// notification before returning if it queues it.
pub const SimpleTypedRpcConnection = struct {
    allocator: Allocator,
    channel: IChannel,
    handler: Side,
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: Allocator, channel: IChannel, handler: Side) SimpleTypedRpcConnection {
        return .{
            .allocator = allocator,
            .channel = channel,
            .handler = handler,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *SimpleTypedRpcConnection) void {
        self.arena.deinit();
    }

    pub fn createHost(
        allocator: Allocator,
        channel: IChannel,
        handler: Side,
    ) SimpleTypedRpcConnection {
        return init(allocator, channel, handler);
    }

    pub fn createClient(
        allocator: Allocator,
        channel: IChannel,
        handler: Side,
    ) SimpleTypedRpcConnection {
        return init(allocator, channel, handler);
    }

    /// Sends a `[method, args]` notification.
    pub fn notify(self: *SimpleTypedRpcConnection, method: []const u8, args: []const Value) !void {
        _ = self.arena.reset(.retain_capacity);
        const data = try self.makeMessage(method, args);
        self.channel.notify(data);
    }

    /// Sends a `[method, args]` request and unwraps the result/error envelope.
    pub fn request(self: *SimpleTypedRpcConnection, method: []const u8, args: []const Value) !Value {
        _ = self.arena.reset(.retain_capacity);
        const data = try self.makeMessage(method, args);
        const result = try self.channel.request(data);
        return switch (result) {
            .result => |value| value,
            .err => |value| blk: {
                _ = value;
                break :blk RpcError.RequestFailed;
            },
        };
    }

    pub fn handleNotification(self: *SimpleTypedRpcConnection, data: Value) !void {
        const message = try self.parseMessage(data);
        for (self.handler.notifications) |handler| {
            if (std.mem.eql(u8, handler.name, message.method)) {
                try handler.callback(handler.context, message.args);
                return;
            }
        }
        return RpcError.UnknownNotification;
    }

    pub fn handleRequest(self: *SimpleTypedRpcConnection, data: Value) RpcRequestResult {
        const message = self.parseMessage(data) catch {
            return .{ .err = .{ .string = "InvalidMessage" } };
        };
        for (self.handler.requests) |handler| {
            if (std.mem.eql(u8, handler.name, message.method)) {
                const value = handler.callback(handler.context, message.args) catch |err| {
                    return .{ .err = .{ .string = @errorName(err) } };
                };
                return .{ .result = value };
            }
        }
        return .{ .err = .{ .string = "UnknownRequest" } };
    }

    const ParsedMessage = struct {
        method: []const u8,
        args: []const Value,
    };

    fn parseMessage(_: *SimpleTypedRpcConnection, data: Value) !ParsedMessage {
        if (data != .array) return RpcError.InvalidMessage;
        const array = data.array;
        if (array.items.len != 2) return RpcError.InvalidMessage;
        const method_value = array.items[0];
        const args_value = array.items[1];
        if (method_value != .string) return RpcError.InvalidMessage;
        if (args_value != .array) return RpcError.InvalidMessage;
        return .{ .method = method_value.string, .args = args_value.array.items };
    }

    fn makeMessage(self: *SimpleTypedRpcConnection, method: []const u8, args: []const Value) !Value {
        const arena_allocator = self.arena.allocator();
        var message = json.Array.init(arena_allocator);
        try message.append(.{ .string = method });
        var args_array = json.Array.init(arena_allocator);
        try args_array.appendSlice(args);
        try message.append(.{ .array = args_array });
        return .{ .array = message };
    }
};

test "SimpleTypedRpcConnection dispatches notifications and request errors" {
    const Probe = struct {
        notifications: usize = 0,
        fn onNotification(context: *anyopaque, args: []const Value) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.notifications += 1;
            try std.testing.expectEqual(@as(usize, 1), args.len);
        }
        fn onRequest(_: *anyopaque, _: []const Value) anyerror!Value {
            return error.Boom;
        }
    };
    var probe = Probe{};
    const handlers = [_]NotificationHandler{.{
        .name = "notify",
        .context = &probe,
        .callback = Probe.onNotification,
    }};
    const requests = [_]RequestHandler{.{
        .name = "fail",
        .context = &probe,
        .callback = Probe.onRequest,
    }};

    const ChannelImpl = struct {
        connection: ?*SimpleTypedRpcConnection = null,
        fn sendNotification(context: *anyopaque, data: Value) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.connection.?.handleNotification(data) catch {};
        }
        fn sendRequest(context: *anyopaque, data: Value) anyerror!RpcRequestResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.connection.?.handleRequest(data);
        }
    };
    var channel_impl = ChannelImpl{};
    const channel = IChannel{
        .context = &channel_impl,
        .sendNotification = ChannelImpl.sendNotification,
        .sendRequest = ChannelImpl.sendRequest,
    };
    var connection = SimpleTypedRpcConnection.init(
        std.testing.allocator,
        channel,
        .{ .notifications = &handlers, .requests = &requests },
    );
    defer connection.deinit();
    channel_impl.connection = &connection;

    try connection.notify("notify", &.{.{ .integer = 1 }});
    try std.testing.expectEqual(@as(usize, 1), probe.notifications);
    try std.testing.expectError(RpcError.RequestFailed, connection.request("fail", &.{}));
    try std.testing.expectError(RpcError.InvalidMessage, connection.handleNotification(.{ .string = "bad" }));
    var unknown_message = std.json.Array.init(std.testing.allocator);
    defer unknown_message.deinit();
    try unknown_message.append(.{ .string = "unknown" });
    var unknown_args = std.json.Array.init(std.testing.allocator);
    defer unknown_args.deinit();
    try unknown_message.append(.{ .array = unknown_args });
    try std.testing.expectError(RpcError.UnknownNotification, connection.handleNotification(.{ .array = unknown_message }));
    // The nested args array owns its item buffer; release it with its own
    // deinit after the dispatch (the message array does not own it).
    unknown_message.items[1].array.deinit();
}
