// Port of `src/vs/workbench/services/extensions/common/rpcProtocol.ts`.
//
// Zig has no promises or dynamic property lookup, so the JavaScript-shaped
// layer is adapted at two boundaries:
//  * local calls take a reply callback instead of returning a promise;
//  * a local actor is a struct with an `invoke` function instead of an object
//    whose methods are looked up by name.
//
// Everything on the wire is the upstream format. The
// observable ordering is preserved: a request handler runs, then the
// acknowledgement is sent, then the reply.
const std = @import("std");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const Allocator = std.mem.Allocator;
const cancellation = @import("../../../../base/common/cancellation.zig");
const proxyIdentifier = @import("proxyIdentifier.zig");

pub const MessageType = enum(u8) {
    request_json_args = 1,
    request_json_args_with_cancellation = 2,
    request_mixed_args = 3,
    request_mixed_args_with_cancellation = 4,
    acknowledged = 5,
    cancel = 6,
    reply_ok_empty = 7,
    reply_ok_vs_buffer = 8,
    reply_ok_json = 9,
    reply_ok_json_with_buffers = 10,
    reply_err_error = 11,
    reply_err_empty = 12,
};

pub const ResponsiveState = enum { responsive, unresponsive };

pub const ResponsiveCallback = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque, ResponsiveState) void,
};

pub const ActivityCallback = struct {
    context: *anyopaque,
    callback: *const fn (*anyopaque) void,
};

pub const max_frame_size: usize = 64 * 1024 * 1024;
const unresponsive_time_ms: i64 = 3 * 1000;

pub const JsonWithBuffers = struct {
    value: std.json.Value,
    buffers: []const []const u8,

    pub fn resolve(self: JsonWithBuffers, reference: std.json.Value) ?[]const u8 {
        const index = bufferReference(reference) orelse return null;
        if (index < 0) return null;
        const i = std.math.cast(usize, index) orelse return null;
        return if (i < self.buffers.len) self.buffers[i] else null;
    }
};

pub const Arg = union(enum) {
    json: std.json.Value,
    json_buffers: JsonWithBuffers,
    buffer: []const u8,
    undefined,

    pub fn jsonValue(self: Arg) ?std.json.Value {
        return switch (self) {
            .json => |value| value,
            .json_buffers => |value| value.value,
            else => null,
        };
    }

    pub fn clone(self: Arg, a: Allocator) !Arg {
        return switch (self) {
            .json => |value| .{ .json = try cloneJsonValue(a, value) },
            .json_buffers => |value| blk: {
                const buffers = try a.alloc([]const u8, value.buffers.len);
                for (value.buffers, buffers) |source, *target| target.* = try a.dupe(u8, source);
                break :blk .{ .json_buffers = .{ .value = try cloneJsonValue(a, value.value), .buffers = buffers } };
            },
            .buffer => |bytes| .{ .buffer = try a.dupe(u8, bytes) },
            .undefined => .undefined,
        };
    }
};

pub const HandlerError = struct {
    name: []const u8,
    message: []const u8,
    stack: []const u8 = "",
    no_telemetry: bool = false,
};

pub const DeferredReply = struct {
    context: *anyopaque,
    start: *const fn (*anyopaque, *RpcProtocol, u32) void,
};

pub const HandlerReply = union(enum) {
    deferred: DeferredReply,
    json: std.json.Value,
    json_buffers: JsonWithBuffers,
    empty,
    buffer: []const u8,
    err: HandlerError,
};

pub const UnsupportedReplyHook = *const fn (nid: u8, method: []const u8, arena: Allocator) HandlerReply;

/// Fallback used by standalone RPC tests that do not wire the API layer.
fn defaultUnsupportedReply(nid: u8, method: []const u8, arena: Allocator) HandlerReply {
    _ = nid;
    return .{ .err = .{
        .name = "Unsupported",
        .message = std.fmt.allocPrint(arena, "{s} is not implemented", .{method}) catch "Extension host RPC is not implemented",
    } };
}

pub const Reply = union(enum) {
    json: std.json.Value,
    json_buffers: JsonWithBuffers,
    empty,
    buffer: []const u8,
    err: HandlerError,

    pub fn jsonValue(self: Reply) ?std.json.Value {
        return switch (self) {
            .json => |value| value,
            .json_buffers => |value| value.value,
            else => null,
        };
    }
};

pub const ReplyCallback = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque, reply: Reply) void,

    pub fn call(self: ReplyCallback, reply: Reply) void {
        self.callback(self.context, reply);
    }
};

pub const ActorHandler = struct {
    context: *anyopaque,
    invoke: *const fn (
        context: *anyopaque,
        method: []const u8,
        args: []const Arg,
        token: ?cancellation.CancellationToken,
        arena: Allocator,
    ) anyerror!HandlerReply,

    pub fn interface(self: *ActorHandler) ActorHandler {
        return self.*;
    }
};

pub const SendFn = *const fn (context: *anyopaque, payload: []const u8) void;

pub const Transport = struct {
    context: *anyopaque,
    send_fn: SendFn,

    pub fn send(self: Transport, payload: []const u8) void {
        self.send_fn(self.context, payload);
    }
};

const CancelContext = struct {
    protocol: *RpcProtocol,
    id: u32,
    fn onCancel(self: *@This()) void {
        self.protocol.sendControl(.cancel, self.id);
    }
};

const PendingReply = struct {
    callback: ReplyCallback,
    cancel_listener: ?@import("../../../../base/common/lifecycle.zig").IDisposable = null,
    cancel_context: ?*CancelContext = null,
    late_reply_release: ?ReplyCallback = null,
};

const CancelHandler = struct {
    source: cancellation.CancellationTokenSource,
    canceling: bool = false,
    finished: bool = false,

    fn finish(self: *CancelHandler, allocator: Allocator) void {
        // A cancellation listener may complete its RPC synchronously. Keep
        // the source alive until MutableToken.cancel has returned.
        if (self.canceling) {
            self.finished = true;
            return;
        }
        self.source.deinit();
        allocator.destroy(self);
    }

    fn cancel(self: *CancelHandler, allocator: Allocator) void {
        if (self.canceling) return;
        self.canceling = true;
        self.source.cancel();
        self.canceling = false;
        if (self.finished) self.finish(allocator);
    }
};

pub const RpcProtocol = struct {
    io: std.Io,
    allocator: Allocator,
    transport: Transport,
    actors: [172]?ActorHandler = @splat(null),
    pending: std.AutoHashMap(u32, PendingReply),
    canceled_releases: std.AutoHashMap(u32, ReplyCallback),
    cancel_handlers: std.AutoHashMap(u32, *CancelHandler),
    /// API-owned protocol fallback; services never import the generated table.
    unsupported_reply: UnsupportedReplyHook = defaultUnsupportedReply,
    last_message_id: u32 = 0,
    disposed: bool = false,
    unacknowledged_count: u32 = 0,
    unresponsive_deadline: i64 = 0,
    responsive_state: ResponsiveState = .responsive,
    on_responsive_change: ?ResponsiveCallback = null,
    on_request_sent: ?ActivityCallback = null,

    pub fn init(allocator: Allocator, io: std.Io, transport: Transport) RpcProtocol {
        return .{
            .allocator = allocator,
            .transport = transport,
            .io = io,
            .pending = std.AutoHashMap(u32, PendingReply).init(allocator),
            .canceled_releases = std.AutoHashMap(u32, ReplyCallback).init(allocator),
            .cancel_handlers = std.AutoHashMap(u32, *CancelHandler).init(allocator),
        };
    }

    pub fn deinit(self: *RpcProtocol) void {
        self.dispose();
        self.pending.deinit();
        self.canceled_releases.deinit();
        self.cancel_handlers.deinit();
    }

    pub fn set(self: *RpcProtocol, identifier: proxyIdentifier.ProxyIdentifier, handler: ActorHandler) void {
        std.debug.assert(identifier.nid != 0 and identifier.nid <= 171);
        self.actors[identifier.nid] = handler;
    }

    pub fn assertRegistered(self: *RpcProtocol, identifiers: []const proxyIdentifier.ProxyIdentifier) !void {
        for (identifiers) |identifier| {
            if (self.actors[identifier.nid] == null) {
                return error.MissingProxyInstance;
            }
        }
    }

    pub fn dispose(self: *RpcProtocol) void {
        if (self.disposed) return;
        self.disposed = true;
        var iterator = self.pending.iterator();
        while (iterator.next()) |entry| {
            var pending = entry.value_ptr.*;
            if (pending.cancel_listener) |listener| listener.dispose();
            if (pending.cancel_context) |context| self.allocator.destroy(context);
            pending.callback.call(.{ .err = canceledError() });
        }
        self.pending.clearRetainingCapacity();
        var releases = self.canceled_releases.iterator();
        while (releases.next()) |entry| {
            entry.value_ptr.call(.{ .err = canceledError() });
        }
        self.canceled_releases.clearRetainingCapacity();
        var cancels = self.cancel_handlers.iterator();
        while (cancels.next()) |entry| {
            entry.value_ptr.*.finish(self.allocator);
        }
        self.cancel_handlers.clearRetainingCapacity();
    }

    /// Sends a request to the peer. `callback` runs on the thread that calls
    /// `receive`; the JSON values it receives are only valid during the call.
    pub fn call(
        self: *RpcProtocol,
        identifier: proxyIdentifier.ProxyIdentifier,
        method: []const u8,
        args: []const Arg,
        token: ?cancellation.CancellationToken,
        callback: ReplyCallback,
    ) !u32 {
        if (self.disposed) return error.Canceled;
        if (token) |tok| {
            if (tok.isCancellationRequested()) return error.Canceled;
        }
        if (method.len > 255) return error.MethodNameTooLong;

        var needs_mixed = false;
        for (args) |arg| {
            switch (arg) {
                .buffer, .undefined, .json_buffers => needs_mixed = true,
                .json => {},
            }
        }
        if (needs_mixed and args.len > 255) return error.TooManyArguments;

        const id = self.nextRequestId();
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();

        const message_type: MessageType = if (needs_mixed)
            (if (token == null) .request_mixed_args else .request_mixed_args_with_cancellation)
        else if (token == null)
            .request_json_args
        else
            .request_json_args_with_cancellation;
        try writeHeaderWriter(&writer, message_type, id);
        try writer.writer.writeByte(identifier.nid);
        try writeShortStringWriter(&writer, method);
        try writeRequestArgumentsWriter(&writer, args, needs_mixed);

        var listener: ?@import("../../../../base/common/lifecycle.zig").IDisposable = null;
        var cancel_context: ?*CancelContext = null;
        errdefer if (listener) |l| l.dispose();
        errdefer if (cancel_context) |context| self.allocator.destroy(context);

        if (token) |tok| {
            // Skip allocating a listener when `token` is `CancellationToken.None`
            // (no backing MutableToken); the wire header still carries the
            // cancellation flag so the remote side supplies a CancellationToken.
            if (tok.state != null) {
                const context = try self.allocator.create(CancelContext);
                context.* = .{ .protocol = self, .id = id };
                cancel_context = context;
                listener = tok.onCancellationRequested(cancellation.CancellationListener.from(CancelContext, context, CancelContext.onCancel)) catch |err| {
                    self.allocator.destroy(context);
                    cancel_context = null;
                    return err;
                };
            }
        }

        try self.pending.put(id, .{ .callback = callback, .cancel_listener = listener, .cancel_context = cancel_context });

        self.onWillSendRequest();
        self.transport.send(writer.written());
        return id;
    }

    /// Cancels a pending request and drops its callback. Late replies are
    /// ignored by `receiveReply`.
    pub fn cancel(self: *RpcProtocol, request_id: u32) void {
        self.cancelWithWire(request_id, true);
    }

    /// Drops a pending request without sending a redundant wire cancel frame
    /// (used when a `CancellationToken` listener already sent `.cancel`).
    pub fn dropPending(self: *RpcProtocol, request_id: u32) void {
        self.cancelWithWire(request_id, false);
    }

    /// Attaches an optional cleanup callback to a pending request. If the
    /// request is cancelled locally before its reply arrives, a late reply
    /// will invoke `release` so cache-bearing RPCs can still release remote
    /// extension-host caches (`$release*`).
    pub fn setLateReplyRelease(self: *RpcProtocol, request_id: u32, release: ReplyCallback) void {
        if (self.pending.getPtr(request_id)) |entry| {
            entry.late_reply_release = release;
        }
    }

    fn cancelWithWire(self: *RpcProtocol, request_id: u32, send_wire: bool) void {
        if (self.pending.fetchRemove(request_id)) |entry| {
            if (entry.value.cancel_listener) |listener| listener.dispose();
            if (entry.value.cancel_context) |context| self.allocator.destroy(context);
            if (entry.value.late_reply_release) |release| {
                if (!self.disposed) self.canceled_releases.put(request_id, release) catch {};
            }
        }
        if (send_wire and !self.disposed) self.sendControl(.cancel, request_id);
    }

    /// Sends a notification-shaped call. The upstream protocol still assigns
    /// a request id and expects an empty reply; the callback is ignored.
    pub fn notify(self: *RpcProtocol, identifier: proxyIdentifier.ProxyIdentifier, method: []const u8, args: []const Arg) !void {
        _ = try self.call(identifier, method, args, null, .{
            .context = undefined,
            .callback = struct {
                fn cb(_: *anyopaque, _: Reply) void {}
            }.cb,
        });
    }

    fn nextRequestId(self: *RpcProtocol) u32 {
        self.last_message_id +%= 1;
        if (self.last_message_id == 0) self.last_message_id = 1;
        return self.last_message_id;
    }

    fn sendControl(self: *RpcProtocol, message_type: MessageType, request_id: u32) void {
        if (self.disposed) return;
        var bytes: [5]u8 = undefined;
        bytes[0] = @backingInt(message_type);
        std.mem.writeInt(u32, bytes[1..5], request_id, .big);
        self.transport.send(&bytes);
    }

    fn writeHeaderWriter(writer: *std.Io.Writer.Allocating, message_type: MessageType, request_id: u32) !void {
        var bytes: [5]u8 = undefined;
        bytes[0] = @backingInt(message_type);
        std.mem.writeInt(u32, bytes[1..5], request_id, .big);
        try writer.writer.writeAll(&bytes);
    }

    fn writeRequestArgumentsWriter(writer: *std.Io.Writer.Allocating, args: []const Arg, mixed: bool) !void {
        if (!mixed) {
            const len_pos = writer.written().len;
            try writer.writer.writeAll(&.{ 0, 0, 0, 0 });
            const json_start = writer.written().len;
            try writer.writer.writeByte('[');
            for (args, 0..) |arg, i| {
                if (i != 0) try writer.writer.writeByte(',');
                try std.json.Stringify.value(arg.json, .{}, &writer.writer);
            }
            try writer.writer.writeByte(']');
            const json_len = std.math.cast(u32, writer.written().len - json_start) orelse return error.StringTooLong;
            std.mem.writeInt(u32, writer.written()[len_pos..][0..4], json_len, .big);
            return;
        }
        try writer.writer.writeByte(@intCast(args.len));
        for (args) |arg| {
            switch (arg) {
                .json => |value| {
                    try writer.writer.writeByte(1);
                    try writeLongJsonWriter(writer, value);
                },
                .buffer => |bytes| {
                    try writer.writer.writeByte(2);
                    try writeBufferWriter(writer, bytes);
                },
                .json_buffers => |value| {
                    try writer.writer.writeByte(3);
                    try writeU32Writer(writer, std.math.cast(u32, value.buffers.len) orelse return error.InvalidMessage);
                    try writeLongJsonWriter(writer, value.value);
                    for (value.buffers) |bytes| try writeBufferWriter(writer, bytes);
                },
                .undefined => try writer.writer.writeByte(4),
            }
        }
    }

    pub fn receive(self: *RpcProtocol, payload: []const u8) void {
        if (self.disposed or payload.len < 5) return;
        const message_type: MessageType = std.enums.fromInt(MessageType, payload[0]) orelse return;
        const request_id = std.mem.readInt(u32, payload[1..5], .big);
        switch (message_type) {
            .request_json_args, .request_json_args_with_cancellation => {
                self.receiveRequest(payload, request_id, message_type == .request_json_args_with_cancellation);
            },
            .request_mixed_args, .request_mixed_args_with_cancellation => {
                self.receiveRequest(payload, request_id, message_type == .request_mixed_args_with_cancellation);
            },
            .acknowledged => self.onDidReceiveAcknowledge(),
            .cancel => self.receiveCancel(request_id),
            .reply_ok_empty => self.receiveReply(request_id, .empty),
            .reply_ok_vs_buffer => {
                var offset: usize = 5;
                const bytes = readBuffer(payload, &offset) orelse {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                self.receiveReply(request_id, .{ .buffer = bytes });
            },
            .reply_ok_json => {
                var offset: usize = 5;
                const json = readLongString(payload, &offset) orelse {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                self.receiveReply(request_id, .{ .json = value });
            },
            .reply_ok_json_with_buffers => {
                var offset: usize = 5;
                if (offset + 4 > payload.len) {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                }
                const buffer_count = std.mem.readInt(u32, payload[offset..][0..4], .big);
                offset += 4;
                const json = readLongString(payload, &offset) orelse {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var value = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                stripUndefinedReferences(&value);
                const buffers = a.alloc([]const u8, buffer_count) catch {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                for (buffers) |*bytes| {
                    bytes.* = readBuffer(payload, &offset) orelse {
                        self.receiveReply(request_id, .{ .err = decodeError() });
                        return;
                    };
                }
                if (buffer_count == 0) {
                    self.receiveReply(request_id, .{ .json = value });
                } else {
                    self.receiveReply(request_id, .{ .json_buffers = .{ .value = value, .buffers = buffers } });
                }
            },
            .reply_err_error => {
                var offset: usize = 5;
                const json = readLongString(payload, &offset) orelse {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch {
                    self.receiveReply(request_id, .{ .err = decodeError() });
                    return;
                };
                self.receiveReply(request_id, .{ .err = errorFromJson(value) });
            },
            .reply_err_empty => self.receiveReply(request_id, .{ .err = canceledError() }),
        }
    }

    fn receiveRequest(self: *RpcProtocol, payload: []const u8, request_id: u32, with_cancellation: bool) void {
        if (self.cancel_handlers.contains(request_id)) return;
        var offset: usize = 5;
        if (offset >= payload.len) {
            self.sendControl(.acknowledged, request_id);
            self.sendReply(request_id, .{ .err = decodeError() });
            return;
        }
        const nid = payload[offset];
        offset += 1;
        const method = readShortString(payload, &offset) orelse {
            self.sendControl(.acknowledged, request_id);
            self.sendReply(request_id, .{ .err = decodeError() });
            return;
        };

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const args = decodeRequestArgs(payload, &offset, arena.allocator(), payload[0] == @backingInt(MessageType.request_mixed_args) or payload[0] == @backingInt(MessageType.request_mixed_args_with_cancellation)) catch |err| {
            self.sendControl(.acknowledged, request_id);
            self.sendReply(request_id, .{ .err = .{ .name = @errorName(err), .message = "Failed to decode RPC request arguments" } });
            return;
        };

        const token = if (with_cancellation) self.createCancelHandler(request_id) catch null else null;

        var reply: HandlerReply = .empty;
        const actor = if (nid < self.actors.len) self.actors[nid] else null;
        if (actor == null) {
            reply = self.unsupported_reply(nid, method, arena.allocator());
        } else {
            reply = actor.?.invoke(actor.?.context, method, args, token, arena.allocator()) catch |err| .{ .err = .{
                .name = @errorName(err),
                .message = @errorName(err),
            } };
        }

        self.sendControl(.acknowledged, request_id);
        if (reply == .deferred) {
            reply.deferred.start(reply.deferred.context, self, request_id);
        } else self.sendReply(request_id, reply);
    }

    fn createCancelHandler(self: *RpcProtocol, request_id: u32) !cancellation.CancellationToken {
        const handler = try self.allocator.create(CancelHandler);
        errdefer self.allocator.destroy(handler);
        handler.* = .{ .source = try cancellation.CancellationTokenSource.init(self.allocator) };
        errdefer handler.source.deinit();
        const token = try handler.source.token();
        try self.cancel_handlers.putNoClobber(request_id, handler);
        return token;
    }

    fn finishReceivedRequest(self: *RpcProtocol, request_id: u32) void {
        const entry = self.cancel_handlers.fetchRemove(request_id) orelse return;
        entry.value.finish(self.allocator);
    }

    fn decodeRequestArgs(payload: []const u8, offset: *usize, arena: Allocator, mixed: bool) ![]const Arg {
        var args: std.ArrayList(Arg) = .empty;
        if (!mixed) {
            const json = readLongString(payload, offset) orelse return error.InvalidMessage;
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
            switch (value) {
                .array => |array| {
                    try args.ensureTotalCapacity(arena, array.items.len);
                    for (array.items) |item| args.appendAssumeCapacity(.{ .json = item });
                },
                else => return error.InvalidMessage,
            }
            return args.toOwnedSlice(arena);
        }

        if (offset.* >= payload.len) return error.InvalidMessage;
        const count = payload[offset.*];
        offset.* += 1;
        var index: usize = 0;
        while (index < count) : (index += 1) {
            if (offset.* >= payload.len) return error.InvalidMessage;
            const arg_type = payload[offset.*];
            offset.* += 1;
            switch (arg_type) {
                1 => {
                    const json = readLongString(payload, offset) orelse return error.InvalidMessage;
                    try args.append(arena, .{ .json = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) });
                },
                2 => {
                    const bytes = readBuffer(payload, offset) orelse return error.InvalidMessage;
                    try args.append(arena, .{ .buffer = bytes });
                },
                3 => {
                    // Retain the side table for binary-valued members; the
                    // reference objects are resolved by the typed actor.
                    if (offset.* + 4 > payload.len) return error.InvalidMessage;
                    const buffer_count = std.mem.readInt(u32, payload[offset.*..][0..4], .big);
                    offset.* += 4;
                    const json = readLongString(payload, offset) orelse return error.InvalidMessage;
                    var value = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
                    stripUndefinedReferences(&value);
                    const buffers = try arena.alloc([]const u8, buffer_count);
                    for (buffers) |*bytes| bytes.* = readBuffer(payload, offset) orelse return error.InvalidMessage;
                    try args.append(arena, if (buffer_count == 0) .{ .json = value } else .{ .json_buffers = .{ .value = value, .buffers = buffers } });
                },
                4 => try args.append(arena, .undefined),
                else => return error.InvalidMessage,
            }
        }
        return args.toOwnedSlice(arena);
    }

    pub fn sendReply(self: *RpcProtocol, request_id: u32, reply: HandlerReply) void {
        if (self.disposed) return;
        // Like the upstream promise handlers, release cancellation state only
        // when the invocation settles, including deferred replies.
        defer self.finishReceivedRequest(request_id);
        switch (reply) {
            .deferred => unreachable,
            .empty => {
                self.sendControl(.reply_ok_empty, request_id);
                return;
            },
            .err => |handler_error| {
                if (handler_error.name.len == 0 and handler_error.message.len == 0) {
                    self.sendControl(.reply_err_empty, request_id);
                    return;
                }
            },
            else => {},
        }
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        switch (reply) {
            .deferred, .empty => unreachable,
            .buffer => |bytes| {
                writeHeaderWriter(&writer, .reply_ok_vs_buffer, request_id) catch return;
                writeBufferWriter(&writer, bytes) catch return;
            },
            .json => |value| {
                writeHeaderWriter(&writer, .reply_ok_json, request_id) catch return;
                writeLongJsonWriter(&writer, value) catch return;
            },
            .json_buffers => |value| {
                writeHeaderWriter(&writer, .reply_ok_json_with_buffers, request_id) catch return;
                const count = std.math.cast(u32, value.buffers.len) orelse return;
                writeU32Writer(&writer, count) catch return;
                writeLongJsonWriter(&writer, value.value) catch return;
                for (value.buffers) |bytes| writeBufferWriter(&writer, bytes) catch return;
            },
            .err => |handler_error| {
                writeHeaderWriter(&writer, .reply_err_error, request_id) catch return;
                var error_arena = std.heap.ArenaAllocator.init(self.allocator);
                defer error_arena.deinit();
                var error_object: std.json.ObjectMap = .empty;
                error_object.put(error_arena.allocator(), "$isError", .{ .bool = true }) catch return;
                error_object.put(error_arena.allocator(), "name", .{ .string = handler_error.name }) catch return;
                error_object.put(error_arena.allocator(), "message", .{ .string = handler_error.message }) catch return;
                error_object.put(error_arena.allocator(), "stack", .{ .string = handler_error.stack }) catch return;
                error_object.put(error_arena.allocator(), "noTelemetry", .{ .bool = handler_error.no_telemetry }) catch return;
                writeLongJsonWriter(&writer, .{ .object = error_object }) catch return;
            },
        }
        self.transport.send(writer.written());
    }

    fn receiveReply(self: *RpcProtocol, request_id: u32, reply: Reply) void {
        if (self.pending.fetchRemove(request_id)) |entry| {
            if (entry.value.cancel_listener) |listener| listener.dispose();
            if (entry.value.cancel_context) |context| self.allocator.destroy(context);
            entry.value.callback.call(reply);
            return;
        }
        if (self.canceled_releases.fetchRemove(request_id)) |release| {
            release.value.call(reply);
        }
    }

    fn receiveCancel(self: *RpcProtocol, request_id: u32) void {
        // Cancellation is a signal, not completion. The actor may still be
        // using its token until it produces the reply.
        const handler = self.cancel_handlers.get(request_id) orelse return;
        handler.cancel(self.allocator);
    }

    fn onWillSendRequest(self: *RpcProtocol) void {
        if (self.unacknowledged_count == 0) {
            self.unresponsive_deadline = time_compat.milliTimestamp(self.io) + unresponsive_time_ms;
            if (self.on_request_sent) |hook| hook.callback(hook.context);
        }
        self.unacknowledged_count += 1;
    }

    fn onDidReceiveAcknowledge(self: *RpcProtocol) void {
        self.unresponsive_deadline = time_compat.milliTimestamp(self.io) + unresponsive_time_ms;
        if (self.unacknowledged_count > 0) self.unacknowledged_count -= 1;
        self.setResponsiveState(.responsive);
    }

    fn setResponsiveState(self: *RpcProtocol, next: ResponsiveState) void {
        if (self.responsive_state == next) return;
        self.responsive_state = next;
        if (self.on_responsive_change) |hook| hook.callback(hook.context, next);
    }

    /// Advisory check, matching the upstream one-second scheduler. It never
    /// fails or cancels a request by itself. Returns true while unacknowledged
    /// requests are still within the grace window and another check should be
    /// scheduled.
    pub fn checkUnresponsive(self: *RpcProtocol, now_ms: i64) bool {
        if (self.unacknowledged_count == 0) return false;
        if (now_ms > self.unresponsive_deadline) {
            self.setResponsiveState(.unresponsive);
            return false;
        }
        return true;
    }
};

fn canceledError() HandlerError {
    return .{ .name = "Canceled", .message = "Canceled" };
}

fn decodeError() HandlerError {
    return .{ .name = "Error", .message = "Failed to decode RPC message" };
}

fn errorFromJson(value: std.json.Value) HandlerError {
    return switch (value) {
        .string => |message| .{ .name = "Error", .message = message },
        .object => |object| .{
            .name = if (object.get("name")) |item| if (item == .string) item.string else "Error" else "Error",
            .message = if (object.get("message")) |item| if (item == .string) item.string else "" else "",
            .stack = if (object.get("stack")) |item| if (item == .string) item.string else "" else "",
            .no_telemetry = if (object.get("noTelemetry")) |item| item == .bool and item.bool else false,
        },
        else => canceledError(),
    };
}

fn bufferReference(value: std.json.Value) ?i64 {
    if (value != .object) return null;
    const ref = value.object.get("$$ref$$") orelse return null;
    return if (ref == .integer) ref.integer else null;
}

// JSON revivers remove a property whose buffer reference is -1 (undefined).
// Preserve this behavior without converting real binary buffers into text.
fn stripUndefinedReferences(value: *std.json.Value) void {
    if (bufferReference(value.*) == -1) {
        value.* = .null;
        return;
    }
    switch (value.*) {
        .object => |*object| {
            var index: usize = 0;
            while (index < object.count()) {
                const entry = &object.values()[index];
                if (bufferReference(entry.*) == -1) {
                    _ = object.swapRemove(object.keys()[index]);
                } else {
                    stripUndefinedReferences(entry);
                    index += 1;
                }
            }
        },
        .array => |*array| {
            for (array.items) |*entry| stripUndefinedReferences(entry);
        },
        else => {},
    }
}

pub fn cloneJsonValue(allocator: Allocator, value: std.json.Value) !std.json.Value {
    return switch (value) {
        .null => .null,
        .bool => |v| .{ .bool = v },
        .integer => |v| .{ .integer = v },
        .float => |v| .{ .float = v },
        .number_string => |v| .{ .number_string = try allocator.dupe(u8, v) },
        .string => |v| .{ .string = try allocator.dupe(u8, v) },
        .array => |array| blk: {
            var result = std.json.Array.init(allocator);
            errdefer {
                for (result.items) |item| freeJsonValue(allocator, item);
                result.deinit();
            }
            try result.ensureTotalCapacity(array.items.len);
            for (array.items) |item| result.appendAssumeCapacity(try cloneJsonValue(allocator, item));
            break :blk .{ .array = result };
        },
        .object => |object| blk: {
            var out: std.json.ObjectMap = .empty;
            errdefer {
                var iter = out.iterator();
                while (iter.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    freeJsonValue(allocator, entry.value_ptr.*);
                }
                out.deinit(allocator);
            }
            try out.ensureTotalCapacity(allocator, @intCast(object.count()));
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                const cloned = try cloneJsonValue(allocator, entry.value_ptr.*);
                out.putAssumeCapacity(key, cloned);
            }
            break :blk .{ .object = out };
        },
    };
}

pub fn freeJsonValue(allocator: Allocator, value: std.json.Value) void {
    switch (value) {
        .null, .bool, .integer, .float => {},
        .number_string => |v| allocator.free(v),
        .string => |v| allocator.free(v),
        .array => |array| {
            for (array.items) |item| freeJsonValue(allocator, item);
            var owned = array;
            owned.deinit();
        },
        .object => |object| {
            var owned = object;
            var iterator = owned.iterator();
            while (iterator.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                freeJsonValue(allocator, entry.value_ptr.*);
            }
            owned.deinit(allocator);
        },
    }
}

fn writeU32Writer(writer: *std.Io.Writer.Allocating, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .big);
    try writer.writer.writeAll(&bytes);
}

fn writeShortStringWriter(writer: *std.Io.Writer.Allocating, text: []const u8) !void {
    if (text.len > 255) return error.MethodNameTooLong;
    try writer.writer.writeByte(@intCast(text.len));
    try writer.writer.writeAll(text);
}

fn writeBufferWriter(writer: *std.Io.Writer.Allocating, bytes: []const u8) !void {
    if (bytes.len > std.math.maxInt(u32)) return error.BufferTooLong;
    try writeU32Writer(writer, @intCast(bytes.len));
    try writer.writer.writeAll(bytes);
}

fn writeLongJsonWriter(writer: *std.Io.Writer.Allocating, value: std.json.Value) !void {
    const len_pos = writer.written().len;
    try writer.writer.writeAll(&.{ 0, 0, 0, 0 });
    const json_start = writer.written().len;
    try std.json.Stringify.value(value, .{}, &writer.writer);
    const json_len = std.math.cast(u32, writer.written().len - json_start) orelse return error.StringTooLong;
    std.mem.writeInt(u32, writer.written()[len_pos..][0..4], json_len, .big);
}

fn writeU32(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .big);
    try out.appendSlice(list_allocator, &bytes);
}

fn writeLongString(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    if (text.len > std.math.maxInt(u32)) return error.StringTooLong;
    try writeU32(list_allocator, out, @intCast(text.len));
    try out.appendSlice(list_allocator, text);
}

fn writeBuffer(list_allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    if (bytes.len > std.math.maxInt(u32)) return error.BufferTooLong;
    try writeU32(list_allocator, out, @intCast(bytes.len));
    try out.appendSlice(list_allocator, bytes);
}

fn readShortString(payload: []const u8, offset: *usize) ?[]const u8 {
    if (offset.* >= payload.len) return null;
    const length = payload[offset.*];
    offset.* += 1;
    if (offset.* + length > payload.len) return null;
    const result = payload[offset.* .. offset.* + length];
    offset.* += length;
    return result;
}

fn readLongString(payload: []const u8, offset: *usize) ?[]const u8 {
    if (offset.* + 4 > payload.len) return null;
    const length = std.mem.readInt(u32, payload[offset.*..][0..4], .big);
    offset.* += 4;
    if (length > payload.len - offset.*) return null;
    const result = payload[offset.* .. offset.* + length];
    offset.* += length;
    return result;
}

fn readBuffer(payload: []const u8, offset: *usize) ?[]const u8 {
    return readLongString(payload, offset);
}

test "RPC retains SerializableObjectWithBuffers side table and restores undefined members" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wire: std.ArrayList(u8) = .empty;
    // One mixed argument, one side-table entry, with a nested binary ref.
    try wire.appendSlice(a, &.{ 1, 3 });
    try writeU32(a, &wire, 1);
    try writeLongString(a, &wire, "{\"data\":{\"$$ref$$\":0},\"missing\":{\"$$ref$$\":-1}}");
    const bytes = [_]u8{ 0, 0xff, 0x0d, 0x0a };
    try writeBuffer(a, &wire, &bytes);
    var offset: usize = 0;
    const decoded = try RpcProtocol.decodeRequestArgs(wire.items, &offset, a, true);
    try std.testing.expectEqual(wire.items.len, offset);
    try std.testing.expectEqual(@as(usize, 1), decoded.len);
    const argument = decoded[0].json_buffers;
    try std.testing.expect(!argument.value.object.contains("missing"));
    try std.testing.expectEqualSlices(u8, &bytes, argument.resolve(argument.value.object.get("data").?).?);
    const owned = try decoded[0].clone(a);
    try std.testing.expectEqualSlices(u8, &bytes, owned.json_buffers.resolve(owned.json_buffers.value.object.get("data").?).?);
}
