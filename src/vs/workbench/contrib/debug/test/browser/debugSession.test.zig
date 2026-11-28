// Port boundary regression for DebugSession and RawDebugSession
// (src/vs/workbench/contrib/debug/test/browser/debugSession.test.ts).
const std = @import("std");
const DebugSession = @import("../../browser/debugSession.zig").DebugSession;
const DebugService = @import("../../browser/debugService.zig").DebugService;
const Value = std.json.Value;
const a = std.testing.allocator;

const Capture = struct {
    commands: std.ArrayList([]const u8) = .empty,
    started: usize = 0,
    terminated: usize = 0,
    custom_events: usize = 0,

    fn deinit(self: *Capture) void {
        for (self.commands.items) |command| a.free(command);
        self.commands.deinit(a);
    }

    fn transport(self: *Capture) DebugSession.Transport {
        return .{ .context = self, .send = send, .started = start, .terminated = end, .custom_event = custom };
    }

    fn send(context: *anyopaque, handle: u32, value: Value) !void {
        const self: *Capture = @ptrCast(@alignCast(context));
        try std.testing.expectEqual(@as(u32, 1), handle);
        const command = try a.dupe(u8, value.object.get("command").?.string);
        errdefer a.free(command);
        try self.commands.append(a, command);
    }

    fn start(context: *anyopaque, _: *DebugSession) !void {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.started += 1;
    }

    fn end(context: *anyopaque, _: *DebugSession) !void {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.terminated += 1;
    }

    fn custom(context: *anyopaque, _: *DebugSession, _: Value) !void {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.custom_events += 1;
    }
};

test "no-debug launch waits for launch response and completes adapter lifecycle" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const io = std.testing.io;
    var service = DebugService.init(a, io);
    defer service.deinit();
    var capture: Capture = .{};
    defer capture.deinit();
    const transport = capture.transport();
    const session = try service.create(try parse(temp, "{\"type\":\"fixture\",\"name\":\"Run fixture\",\"request\":\"launch\",\"noDebug\":true}"), .null, .null);
    try session.initialize(transport);
    try std.testing.expectEqualStrings("initialize", capture.commands.items[0]);
    try session.accept(io, transport, try parse(temp, "{\"type\":\"response\",\"request_seq\":1,\"success\":true,\"body\":{\"supportsConfigurationDoneRequest\":true}}"));
    try std.testing.expectEqualStrings("launch", capture.commands.items[1]);
    try session.accept(io, transport, try parse(temp, "{\"type\":\"event\",\"event\":\"initialized\"}"));
    try std.testing.expectEqualStrings("configurationDone", capture.commands.items[2]);
    try std.testing.expect(!session.start_complete.isSet());
    try session.accept(io, transport, try parse(temp, "{\"type\":\"response\",\"request_seq\":2,\"success\":true}"));
    try std.testing.expect(session.start_complete.isSet() and session.start_success);
    try std.testing.expectEqual(@as(usize, 1), capture.started);
    try session.accept(io, transport, try parse(temp, "{\"type\":\"event\",\"event\":\"fixture.custom\"}"));
    try std.testing.expectEqual(@as(usize, 1), capture.custom_events);
    try session.accept(io, transport, try parse(temp, "{\"type\":\"event\",\"event\":\"terminated\"}"));
    try std.testing.expectEqualStrings("disconnect", capture.commands.items[3]);
    try session.accept(io, transport, try parse(temp, "{\"type\":\"response\",\"request_seq\":4,\"success\":true}"));
    try std.testing.expectEqual(@as(usize, 1), capture.terminated);
    session.starting = false;
    service.collect(session);
    try std.testing.expectEqual(@as(usize, 0), service.sessions.count());
}

test "adapter initialization failure settles the launch exactly once" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const io = std.testing.io;
    var service = DebugService.init(a, io);
    defer service.deinit();
    var capture: Capture = .{};
    defer capture.deinit();
    const transport = capture.transport();
    const session = try service.create(try parse(temp, "{\"type\":\"fixture\",\"name\":\"Failed fixture\",\"request\":\"launch\",\"noDebug\":true}"), .null, .null);
    try session.initialize(transport);
    try session.accept(io, transport, try parse(temp, "{\"type\":\"response\",\"request_seq\":1,\"success\":false}"));
    session.end(io, transport);
    try std.testing.expect(session.start_complete.isSet() and !session.start_success);
    try std.testing.expectEqual(@as(usize, 0), capture.started);
    try std.testing.expectEqual(@as(usize, 1), capture.terminated);
}

fn parse(allocator: std.mem.Allocator, source: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, allocator, source, .{});
}
