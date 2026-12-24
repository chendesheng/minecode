// Regression for `src/vs/workbench/api/browser/mainThreadDebugService.ts`:
// `$startDebugging` must launch real debug configurations instead of dropping
// anything that is not marked noDebug.
const std = @import("std");
const rpc = @import("../../../services/extensions/common/rpcProtocol.zig");
const actor_mod = @import("../../browser/mainThreadDebugService.zig");
const MainThreadDebugService = actor_mod.MainThreadDebugService;
const DebugService = @import("../../../contrib/debug/browser/debugService.zig").DebugService;
const windowDispatch = @import("../../../../base/common/windowDispatch.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const ReplyProbe = struct {
    arena: Allocator,
    payload: ?[]u8 = null,

    fn send(context: *anyopaque, payload: []const u8) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.payload = self.arena.dupe(u8, payload) catch return;
    }
};

const LaunchHarness = struct {
    actor: *MainThreadDebugService,
    window: *windowDispatch.Queue,
    arena: Allocator,
    launched_config: ?Value = null,
    started: usize = 0,

    fn host(self: *@This()) MainThreadDebugService.Host {
        return .{ .context = self, .request = request, .notify = notify, .activate = activate };
    }

    fn activate(_: *anyopaque, _: Allocator, _: []const u8) anyerror!void {}

    fn request(_: *anyopaque, _: Allocator, _: []const u8, _: []const rpc.Arg, _: bool) anyerror!Value {
        return .null;
    }

    fn notify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void {
        const self: *LaunchHarness = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, method, "$acceptDebugSessionStarted")) {
            self.started += 1;
            return;
        }
        if (!std.mem.eql(u8, method, "$sendDAMessage") or args.len < 2 or args[1] != .json or args[1].json != .object) return;
        const message = args[1].json;
        const message_type = message.object.get("type") orelse return;
        if (message_type != .string or !std.mem.eql(u8, message_type.string, "request")) return;
        const command = message.object.get("command") orelse return;
        if (command != .string) return;
        if (std.mem.eql(u8, command.string, "launch")) self.launched_config = message.object.get("arguments") orelse .null;

        var response: std.json.ObjectMap = .empty;
        try response.put(self.arena, "type", .{ .string = "response" });
        try response.put(self.arena, "request_seq", message.object.get("seq") orelse return);
        try response.put(self.arena, "success", .{ .bool = true });
        if (std.mem.eql(u8, command.string, "initialize")) {
            var body: std.json.ObjectMap = .empty;
            try body.put(self.arena, "supportsConfigurationDoneRequest", .{ .bool = false });
            try response.put(self.arena, "body", .{ .object = body });
        }
        // The adapter answers on the main thread; drive the real session state
        // machine synchronously so `launch` waits on the same start event a
        // real debug adapter would set.
        const handle = args[0].json;
        var response_args = [_]rpc.Arg{ .{ .json = handle }, .{ .json = .{ .object = response } } };
        _ = try self.actor.invoke("$acceptDAMessage", &response_args, self.arena);
    }
};

fn runLaunch(
    harness: *LaunchHarness,
    allocator: Allocator,
    arena: Allocator,
    config_json: []const u8,
    options_json: []const u8,
) !bool {
    const config = try std.json.parseFromSliceLeaky(Value, arena, config_json, .{});
    const options = try std.json.parseFromSliceLeaky(Value, arena, options_json, .{});
    var args = [_]rpc.Arg{ .undefined, .{ .json = config }, .{ .json = options } };
    const pending = try harness.actor.invoke("$startDebugging", &args, arena);
    try std.testing.expect(pending == .deferred);

    var probe: ReplyProbe = .{ .arena = arena };
    var client = rpc.RpcProtocol.init(allocator, harness.window.io, .{ .context = &probe, .send_fn = ReplyProbe.send });
    defer client.deinit();
    pending.deferred.start(pending.deferred.context, &client, 71);
    for (0..2000) |_| {
        _ = harness.window.dispatch(0);
        if (probe.payload != null) break;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    const payload = probe.payload orelse return error.StartDebuggingTimedOut;
    try std.testing.expectEqual(@as(u8, @backingInt(rpc.MessageType.reply_ok_json)), payload[0]);
    const length = std.mem.readInt(u32, payload[5..][0..4], .big);
    try std.testing.expect(payload.len >= 9 + length);
    const value = try std.json.parseFromSliceLeaky(Value, arena, payload[9 .. 9 + length], .{});
    try std.testing.expect(value == .bool);
    return value.bool;
}

test "MainThreadDebugService: startDebugging accepts real debug configs and preserves noDebug" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scheduler = try @import("ui").WorkerIo.init(allocator, std.testing.io, .{});
    defer scheduler.deinit();
    var window = windowDispatch.Queue.initWithWorkerIo(&scheduler);
    var service = DebugService.init(allocator, window.io);
    defer service.deinit();
    var harness: LaunchHarness = .{ .actor = undefined, .window = &window, .arena = arena };
    var actor: MainThreadDebugService = .{
        .allocator = allocator,
        .window = &window,
        .service = &service,
        .host = harness.host(),
    };
    defer actor.deinit();
    harness.actor = &actor;

    // Previously any configuration without noDebug was rejected and StartRequest
    // forced noDebug=true. A plain launch must remain a launch with its options.
    try std.testing.expect(try runLaunch(
        &harness,
        allocator,
        arena,
        "{\"type\":\"fixture\",\"name\":\"Launch fixture\",\"request\":\"launch\",\"program\":\"/tmp/fixture\"}",
        "{\"noDebug\":false}",
    ));
    try std.testing.expectEqual(@as(usize, 1), harness.started);
    try std.testing.expect(harness.launched_config != null);
    try std.testing.expectEqualStrings("/tmp/fixture", harness.launched_config.?.object.get("program").?.string);
    const launched_no_debug = harness.launched_config.?.object.get("noDebug");
    try std.testing.expect(launched_no_debug == null or launched_no_debug.? != .bool or !launched_no_debug.?.bool);

    // A configuration that explicitly requests noDebug keeps it, while
    // options.noDebug=true is applied like upstream `createSession`.
    harness.launched_config = null;
    try std.testing.expect(try runLaunch(
        &harness,
        allocator,
        arena,
        "{\"type\":\"fixture\",\"name\":\"No-debug fixture\",\"request\":\"launch\",\"noDebug\":false}",
        "{}",
    ));
    try std.testing.expectEqual(@as(bool, false), harness.launched_config.?.object.get("noDebug").?.bool);

    harness.launched_config = null;
    try std.testing.expect(try runLaunch(
        &harness,
        allocator,
        arena,
        "{\"type\":\"fixture\",\"name\":\"Run fixture\",\"request\":\"launch\"}",
        "{\"noDebug\":true}",
    ));
    try std.testing.expectEqual(@as(bool, true), harness.launched_config.?.object.get("noDebug").?.bool);
}
