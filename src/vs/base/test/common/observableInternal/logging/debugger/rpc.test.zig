// Port of `src/vs/base/test/common/observableInternal/logging/debugger/rpc.test.ts`.
//
// Adaptation: upstream asserts that the JavaScript proxy `api.requests` is not
// thenable. Zig has no proxy, so the RPC surface is explicit and the portable
// behavior under test is request/notification dispatch plus error envelopes.
const std = @import("std");
const rpc = @import("../../../../../common/observableInternal/logging/debugger/rpc.zig");

const Value = rpc.Value;

test "SimpleTypedRpcConnection dispatches requests and notifications explicitly" {
    const Probe = struct {
        notifications: usize = 0,

        fn onNotification(context: *anyopaque, args: []const Value) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.notifications += 1;
            try std.testing.expectEqual(@as(usize, 1), args.len);
        }

        fn onRequest(_: *anyopaque, args: []const Value) anyerror!Value {
            if (args.len > 0 and args[0] == .integer) {
                return .{ .integer = args[0].integer * 2 };
            }
            return error.Boom;
        }
    };
    var probe = Probe{};
    const notification_handlers = [_]rpc.NotificationHandler{.{
        .name = "notify",
        .context = &probe,
        .callback = Probe.onNotification,
    }};
    const request_handlers = [_]rpc.RequestHandler{
        .{
            .name = "double",
            .context = &probe,
            .callback = Probe.onRequest,
        },
        .{
            .name = "fail",
            .context = &probe,
            .callback = Probe.onRequest,
        },
    };

    const ChannelImpl = struct {
        connection: ?*rpc.SimpleTypedRpcConnection = null,

        fn sendNotification(context: *anyopaque, data: Value) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.connection.?.handleNotification(data) catch {};
        }

        fn sendRequest(context: *anyopaque, data: Value) anyerror!rpc.RpcRequestResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.connection.?.handleRequest(data);
        }
    };
    var channel_impl = ChannelImpl{};
    const channel = rpc.IChannel{
        .context = &channel_impl,
        .sendNotification = ChannelImpl.sendNotification,
        .sendRequest = ChannelImpl.sendRequest,
    };

    var host = rpc.SimpleTypedRpcConnection.createHost(
        std.testing.allocator,
        channel,
        .{
            .notifications = &notification_handlers,
            .requests = &request_handlers,
        },
    );
    defer host.deinit();
    var client = rpc.SimpleTypedRpcConnection.createClient(
        std.testing.allocator,
        channel,
        .{},
    );
    defer client.deinit();
    channel_impl.connection = &host;

    try client.notify("notify", &.{.{ .integer = 1 }});
    try std.testing.expectEqual(@as(usize, 1), probe.notifications);

    const doubled = try client.request("double", &.{.{ .integer = 21 }});
    try std.testing.expectEqual(@as(i64, 42), doubled.integer);

    try std.testing.expectError(rpc.RpcError.RequestFailed, client.request("fail", &.{}));
    try std.testing.expectError(
        rpc.RpcError.InvalidMessage,
        host.handleNotification(.{ .string = "bad" }),
    );
    var unknown_message = std.json.Array.init(std.testing.allocator);
    defer unknown_message.deinit();
    try unknown_message.append(.{ .string = "unknown" });
    var unknown_args = std.json.Array.init(std.testing.allocator);
    defer unknown_args.deinit();
    try unknown_message.append(.{ .array = unknown_args });
    try std.testing.expectError(
        rpc.RpcError.UnknownNotification,
        host.handleNotification(.{ .array = unknown_message }),
    );
}
