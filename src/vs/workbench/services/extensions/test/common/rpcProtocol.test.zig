// Port of the core request/reply cases of
// `src/vs/workbench/services/extensions/test/common/rpcProtocol.test.ts`.
const std = @import("std");
const ext_host_proxy = @import("../../../../api/common/extHostProxy.zig");
const rpc = @import("../../common/rpcProtocol.zig");
const proxyIdentifier = @import("../../common/proxyIdentifier.zig");

const Capture = struct {
    allocator: std.mem.Allocator,
    frames: std.ArrayList([]u8),

    fn init(allocator: std.mem.Allocator) Capture {
        return .{ .allocator = allocator, .frames = .empty };
    }

    fn deinit(self: *Capture) void {
        for (self.frames.items) |frame| self.allocator.free(frame);
        self.frames.deinit(self.allocator);
    }

    fn transport(self: *Capture) rpc.Transport {
        return .{ .context = self, .send_fn = send };
    }

    fn send(context: *anyopaque, payload: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context));
        const copy = self.allocator.alloc(u8, payload.len + 4) catch return;
        std.mem.writeInt(u32, copy[0..4], @intCast(payload.len), .big);
        @memcpy(copy[4..], payload);
        self.frames.append(self.allocator, copy) catch self.allocator.free(copy);
    }
};

const CommandActor = struct {
    allocator: std.mem.Allocator,
    called: usize = 0,
    last_method: []const u8 = "",

    fn handler(self: *CommandActor) rpc.ActorHandler {
        return .{ .context = self, .invoke = invoke };
    }

    fn deinit(self: *CommandActor) void {
        if (self.last_method.len > 0) self.allocator.free(self.last_method);
    }

    fn invoke(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../../../base/common/cancellation.zig").CancellationToken, arena: std.mem.Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        _ = arena;
        const self: *CommandActor = @ptrCast(@alignCast(context));
        self.called += 1;
        if (self.last_method.len > 0) self.allocator.free(self.last_method);
        self.last_method = try self.allocator.dupe(u8, method);
        try std.testing.expectEqual(@as(usize, 3), args.len);
        try std.testing.expectEqualStrings("my.command", args[0].json.string);
        return .{ .json = .{ .string = "result" } };
    }
};

fn emptyJsonArray(allocator: std.mem.Allocator) std.json.Value {
    return .{ .array = std.json.Array.init(allocator) };
}

test "golden request frame for MainThreadCommands.$executeCommand" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    var empty = emptyJsonArray(std.testing.allocator);
    defer empty.array.deinit();
    const args = [_]rpc.Arg{
        .{ .json = .{ .string = "my.command" } },
        .{ .json = empty },
        .{ .json = .{ .bool = false } },
    };
    _ = try protocol.call(.{ .nid = 10, .sid = "MainThreadCommands" }, "$executeCommand", &args, null, .{
        .context = undefined,
        .callback = struct {
            fn cb(_: *anyopaque, _: rpc.Reply) void {}
        }.cb,
    });

    try std.testing.expectEqual(@as(usize, 1), capture.frames.items.len);
    const expected = "\x00\x00\x00\x31\x01\x00\x00\x00\x01\x0a\x0f$executeCommand\x00\x00\x00\x17[\"my.command\",[],false]";
    try std.testing.expectEqualSlices(u8, expected, capture.frames.items[0]);
}

test "receiver invokes the actor, then acknowledges, then replies" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    var actor = CommandActor{ .allocator = std.testing.allocator };
    defer actor.deinit();
    protocol.set(.{ .nid = 10, .sid = "MainThreadCommands" }, actor.handler());

    var empty = emptyJsonArray(std.testing.allocator);
    defer empty.array.deinit();
    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(std.testing.allocator);
    try request.append(std.testing.allocator, @backingInt(rpc.MessageType.request_json_args));
    try appendU32(&request, 7);
    try request.append(std.testing.allocator, 10);
    try request.append(std.testing.allocator, 15);
    try request.appendSlice(std.testing.allocator, "$executeCommand");
    const json = "[\"my.command\",[],false]";
    try appendU32(&request, @intCast(json.len));
    try request.appendSlice(std.testing.allocator, json);

    protocol.receive(request.items);
    try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
    try std.testing.expectEqual(@as(u8, @backingInt(rpc.MessageType.acknowledged)), capture.frames.items[0][4]);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, capture.frames.items[0][5..9], .big));
    try std.testing.expectEqual(@as(u8, @backingInt(rpc.MessageType.reply_ok_json)), capture.frames.items[1][4]);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, capture.frames.items[1][5..9], .big));
    const length = std.mem.readInt(u32, capture.frames.items[1][9..13], .big);
    try std.testing.expectEqualStrings("\"result\"", capture.frames.items[1][13 .. 13 + length]);
    try std.testing.expectEqual(@as(usize, 1), actor.called);
    try std.testing.expectEqualStrings("$executeCommand", actor.last_method);
}

test "unknown actor produces an error reply" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(std.testing.allocator);
    try request.append(std.testing.allocator, @backingInt(rpc.MessageType.request_json_args));
    try appendU32(&request, 3);
    try request.append(std.testing.allocator, 99);
    try request.append(std.testing.allocator, 9);
    try request.appendSlice(std.testing.allocator, "$whatever");
    const json = "[]";
    try appendU32(&request, json.len);
    try request.appendSlice(std.testing.allocator, json);

    protocol.receive(request.items);
    try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
    try std.testing.expectEqual(@as(u8, @backingInt(rpc.MessageType.reply_err_error)), capture.frames.items[1][4]);
}

test "dispose rejects pending replies as canceled" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    var called: usize = 0;
    const Context = struct {
        called: *usize,
        fn callback(context: *anyopaque, reply: rpc.Reply) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.called.* += 1;
            switch (reply) {
                .err => |err| std.testing.expectEqualStrings("Canceled", err.name) catch {},
                else => {},
            }
        }
    };
    var context = Context{ .called = &called };
    const args = [_]rpc.Arg{.{ .json = .{ .integer = 1 } }};
    const id = try protocol.call(.{ .nid = 10, .sid = "MainThreadCommands" }, "$getCommands", &args, null, .{ .context = &context, .callback = Context.callback });
    try std.testing.expect(id > 0);
    protocol.dispose();
    try std.testing.expectEqual(@as(usize, 1), called);
}

fn appendU32(out: *std.ArrayList(u8), value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .big);
    try out.appendSlice(std.testing.allocator, &bytes);
}

const cancellation = @import("../../../../../base/common/cancellation.zig");

const CancelableActor = struct {
    token: ?cancellation.CancellationToken = null,
    protocol: ?*rpc.RpcProtocol = null,
    id: u32 = 0,
    deferred: bool = false,
    reply_on_cancel: bool = false,
    cancellations: usize = 0,

    fn invoke(context: *anyopaque, _: []const u8, _: []const rpc.Arg, token: ?cancellation.CancellationToken, _: std.mem.Allocator) anyerror!rpc.HandlerReply {
        const self: *CancelableActor = @ptrCast(@alignCast(context));
        self.token = token orelse return error.MissingCancellationToken;
        if (!self.deferred) return .empty;
        _ = try self.token.?.onCancellationRequested(cancellation.CancellationListener.from(CancelableActor, self, canceled));
        return .{ .deferred = .{ .context = self, .start = start } };
    }

    fn start(context: *anyopaque, protocol: *rpc.RpcProtocol, id: u32) void {
        const self: *CancelableActor = @ptrCast(@alignCast(context));
        self.protocol = protocol;
        self.id = id;
    }

    fn canceled(self: *CancelableActor) void {
        self.cancellations += 1;
        if (self.reply_on_cancel) self.protocol.?.sendReply(self.id, .empty);
    }
};

const cancelable_request = "\x02\x00\x00\x00\x07\x0a\x05$wait\x00\x00\x00\x02[]";
const cancel_request = "\x06\x00\x00\x00\x07";

test "RPC receiver releases the cancellation source of an immediate reply" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();
    var actor = CancelableActor{};
    protocol.set(.{ .nid = 10, .sid = "MainThreadCommands" }, .{ .context = &actor, .invoke = CancelableActor.invoke });
    protocol.receive(cancelable_request);
    try std.testing.expect(actor.token != null);
    try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
    try std.testing.expectEqual(@as(usize, 0), protocol.cancel_handlers.count());
}

test "RPC receiver retains deferred cancellation state until reply" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();
    var actor = CancelableActor{ .deferred = true };
    protocol.set(.{ .nid = 10, .sid = "MainThreadCommands" }, .{ .context = &actor, .invoke = CancelableActor.invoke });
    protocol.receive(cancelable_request);
    try std.testing.expectEqual(@as(usize, 1), capture.frames.items.len);
    try std.testing.expectEqual(@as(usize, 1), protocol.cancel_handlers.count());
    try std.testing.expect(!actor.token.?.isCancellationRequested());
    protocol.receive(cancel_request);
    protocol.receive(cancel_request);
    try std.testing.expect(actor.token.?.isCancellationRequested());
    try std.testing.expectEqual(@as(usize, 1), actor.cancellations);
    try std.testing.expectEqual(@as(usize, 1), protocol.cancel_handlers.count());
    protocol.sendReply(actor.id, .empty);
    try std.testing.expectEqual(@as(usize, 0), protocol.cancel_handlers.count());
    try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
}

test "RPC cancellation callback can complete the deferred reply synchronously" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();
    var actor = CancelableActor{ .deferred = true, .reply_on_cancel = true };
    protocol.set(.{ .nid = 10, .sid = "MainThreadCommands" }, .{ .context = &actor, .invoke = CancelableActor.invoke });
    protocol.receive(cancelable_request);
    protocol.receive(cancel_request);
    try std.testing.expectEqual(@as(usize, 1), actor.cancellations);
    try std.testing.expectEqual(@as(usize, 0), protocol.cancel_handlers.count());
    try std.testing.expectEqual(@as(usize, 2), capture.frames.items.len);
}

test "RPC disposal releases a deferred invocation that never replied" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();
    var actor = CancelableActor{ .deferred = true };
    protocol.set(.{ .nid = 10, .sid = "MainThreadCommands" }, .{ .context = &actor, .invoke = CancelableActor.invoke });
    protocol.receive(cancelable_request);
    try std.testing.expectEqual(@as(usize, 1), protocol.cancel_handlers.count());
    protocol.dispose();
    try std.testing.expectEqual(@as(usize, 0), protocol.cancel_handlers.count());
}

test "unimplemented named actors distinguish requests from notifications" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const protocol = @import("../../../../api/common/extHost.protocol.zig");
    const request = ext_host_proxy.unsupportedActorReply(protocol.MainThreadQuickOpen.nid, "$show", arena.allocator());
    try std.testing.expectEqualStrings("Unsupported", request.err.name);
    try std.testing.expectEqualStrings("MainThreadQuickOpen.$show is not implemented", request.err.message);
    try std.testing.expect(ext_host_proxy.unsupportedActorReply(protocol.MainThreadWorkspace.nid, "$registerCanonicalUriProvider", arena.allocator()) == .empty);
}

test "cloneJsonValue does not leak cloned arrays on non-arena allocators" {
    const allocator = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"a\":[1,\"two\",[3,4]],\"b\":true}", .{});
    defer parsed.deinit();
    const cloned = try rpc.cloneJsonValue(allocator, parsed.value);
    defer rpc.freeJsonValue(allocator, cloned);
    try std.testing.expectEqual(@as(usize, 3), cloned.object.get("a").?.array.items.len);
    try std.testing.expectEqualStrings("two", cloned.object.get("a").?.array.items[1].string);
}

test "reply_ok_json_with_buffers retains side-table buffers and strips undefined refs" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    const State = struct {
        saw_buffers: bool = false,
        saw_missing: bool = true,
        bytes: [4]u8 = undefined,
        fn callback(context: *anyopaque, reply: rpc.Reply) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (reply) {
                .json_buffers => |jb| {
                    self.saw_missing = jb.value.object.contains("missing");
                    if (jb.resolve(jb.value.object.get("bin").?)) |buf| {
                        if (buf.len == 4) {
                            @memcpy(&self.bytes, buf);
                            self.saw_buffers = true;
                        }
                    }
                },
                else => {},
            }
        }
    };
    var state = State{};
    const id = try protocol.call(.{ .nid = 10, .sid = "MainThreadCommands" }, "$get", &.{}, null, .{ .context = &state, .callback = State.callback });

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(std.testing.allocator);
    try frame.append(std.testing.allocator, @backingInt(rpc.MessageType.reply_ok_json_with_buffers));
    try appendU32(&frame, id);
    try appendU32(&frame, 1);
    const json = "{\"bin\":{\"$$ref$$\":0},\"missing\":{\"$$ref$$\":-1}}";
    try appendU32(&frame, @intCast(json.len));
    try frame.appendSlice(std.testing.allocator, json);
    try appendU32(&frame, 4);
    try frame.appendSlice(std.testing.allocator, &.{ 0xde, 0xad, 0xbe, 0xef });

    protocol.receive(frame.items);
    try std.testing.expect(state.saw_buffers);
    try std.testing.expect(!state.saw_missing);
    try std.testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, &state.bytes);
}

test "malformed RPC reply fails pending caller instead of hanging" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    const State = struct {
        failed: bool = false,
        fn callback(context: *anyopaque, reply: rpc.Reply) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.failed = (reply == .err);
        }
    };
    var state = State{};
    const id = try protocol.call(.{ .nid = 10, .sid = "MainThreadCommands" }, "$get", &.{}, null, .{ .context = &state, .callback = State.callback });

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(std.testing.allocator);
    try frame.append(std.testing.allocator, @backingInt(rpc.MessageType.reply_ok_json));
    try appendU32(&frame, id);
    try appendU32(&frame, 3);
    try frame.appendSlice(std.testing.allocator, "{bad"); // truncated/invalid JSON

    protocol.receive(frame.items);
    try std.testing.expect(state.failed);
    try std.testing.expectEqual(@as(usize, 0), protocol.pending.count());
}

test "RpcProtocol fires responsive state transitions on timeout and acknowledge" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    const Spy = struct {
        requests_notified: usize = 0,
        transitions: std.ArrayList(rpc.ResponsiveState) = .empty,
        allocator: std.mem.Allocator,

        fn onSent(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.requests_notified += 1;
        }
        fn onResponsive(ctx: *anyopaque, state: rpc.ResponsiveState) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.transitions.append(self.allocator, state) catch {};
        }
    };
    var spy = Spy{ .allocator = std.testing.allocator };
    defer spy.transitions.deinit(std.testing.allocator);
    protocol.on_request_sent = .{ .context = &spy, .callback = Spy.onSent };
    protocol.on_responsive_change = .{ .context = &spy, .callback = Spy.onResponsive };

    const noop = struct {
        fn cb(_: *anyopaque, _: rpc.Reply) void {}
    }.cb;
    const id = try protocol.call(.{ .nid = 10, .sid = "MainThreadCommands" }, "$ping", &.{}, null, .{ .context = &spy, .callback = noop });
    try std.testing.expectEqual(@as(usize, 1), spy.requests_notified);
    try std.testing.expect(protocol.checkUnresponsive(protocol.unresponsive_deadline));
    try std.testing.expectEqual(@as(usize, 0), spy.transitions.items.len);

    // Passing the deadline transitions to unresponsive once.
    try std.testing.expect(!protocol.checkUnresponsive(protocol.unresponsive_deadline + 1));
    try std.testing.expectEqual(@as(usize, 1), spy.transitions.items.len);
    try std.testing.expectEqual(rpc.ResponsiveState.unresponsive, spy.transitions.items[0]);

    // Receiving an acknowledge frame transitions back to responsive.
    var ack: [5]u8 = undefined;
    ack[0] = @backingInt(rpc.MessageType.acknowledged);
    std.mem.writeInt(u32, ack[1..5], id, .big);
    protocol.receive(&ack);
    try std.testing.expectEqual(@as(usize, 2), spy.transitions.items.len);
    try std.testing.expectEqual(rpc.ResponsiveState.responsive, spy.transitions.items[1]);
}

test "RpcProtocol invokes late-reply release callback after local cancel" {
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var protocol = rpc.RpcProtocol.init(std.testing.allocator, std.testing.io, capture.transport());
    defer protocol.deinit();

    const State = struct {
        normal_called: bool = false,
        released_cache_id: i64 = -1,
        fn normal(ctx: *anyopaque, _: rpc.Reply) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).normal_called = true;
        }
        fn release(ctx: *anyopaque, reply: rpc.Reply) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (reply == .json and reply.json == .object) {
                if (reply.json.object.get("cacheId")) |cid| if (cid == .integer) {
                    self.released_cache_id = cid.integer;
                };
            }
        }
    };
    var state = State{};
    const id = try protocol.call(.{ .nid = 106, .sid = "ExtHostLanguageFeatures" }, "$provideCodeLenses", &.{}, null, .{ .context = &state, .callback = State.normal });
    protocol.setLateReplyRelease(id, .{ .context = &state, .callback = State.release });
    protocol.cancel(id);

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(std.testing.allocator);
    try frame.append(std.testing.allocator, @backingInt(rpc.MessageType.reply_ok_json));
    try appendU32(&frame, id);
    const json = "{\"cacheId\":99,\"lenses\":[]}";
    try appendU32(&frame, @intCast(json.len));
    try frame.appendSlice(std.testing.allocator, json);

    protocol.receive(frame.items);
    try std.testing.expect(!state.normal_called);
    try std.testing.expectEqual(@as(i64, 99), state.released_cache_id);
}
