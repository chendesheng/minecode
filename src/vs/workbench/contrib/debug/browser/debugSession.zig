// Port of src/vs/workbench/contrib/debug/browser/debugSession.ts and its
// RawDebugSession protocol boundary. The no-debug launch lifecycle is portable;
// interactive debugging, breakpoint editing and debugger views are not included.
const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const json = struct {
    fn field(value: Value, key: []const u8) Value {
        return if (value == .object) value.object.get(key) orelse .null else .null;
    }
    fn string(value: Value, key: []const u8) ?[]const u8 {
        const entry = field(value, key);
        return if (entry == .string) entry.string else null;
    }
    fn integer(value: Value, key: []const u8) ?i64 {
        const entry = field(value, key);
        return if (entry == .integer) entry.integer else null;
    }
    fn boolean(value: Value, key: []const u8) ?bool {
        const entry = field(value, key);
        return if (entry == .bool) entry.bool else null;
    }
    fn clone(a: Allocator, value: Value) !Value {
        return switch (value) {
            .string => |text| .{ .string = try a.dupe(u8, text) },
            .number_string => |text| .{ .number_string = try a.dupe(u8, text) },
            .object => |object| blk: {
                var result: std.json.ObjectMap = .empty;
                for (object.keys(), object.values()) |key, entry| try result.put(a, try a.dupe(u8, key), try clone(a, entry));
                break :blk .{ .object = result };
            },
            .array => |array| blk: {
                var result = std.json.Array.init(a);
                for (array.items) |entry| try result.append(try clone(a, entry));
                break :blk .{ .array = result };
            },
            else => value,
        };
    }
};

pub const DebugSession = struct {
    arena: std.heap.ArenaAllocator,
    handle: u32,
    id: []const u8,
    configuration: Value,
    folder: Value,
    parent: Value,
    name: []const u8,
    phase: Phase = .initializing,
    next_seq: i64 = 1,
    initialize_seq: i64 = 0,
    launch_seq: i64 = 0,
    configuration_seq: i64 = 0,
    disconnect_seq: i64 = 0,
    supports_configuration_done: bool = false,
    initialized: bool = false,
    start_complete: std.Io.Event = .unset,
    start_success: bool = false,
    starting: bool = true,

    pub const Phase = enum { initializing, launching, running, stopping, ended };
    pub const Transport = struct {
        context: *anyopaque,
        send: *const fn (*anyopaque, u32, Value) anyerror!void,
        started: *const fn (*anyopaque, *DebugSession) anyerror!void,
        terminated: *const fn (*anyopaque, *DebugSession) anyerror!void,
        custom_event: *const fn (*anyopaque, *DebugSession, Value) anyerror!void,
    };

    pub fn create(allocator: Allocator, handle: u32, id: []const u8, configuration: Value, folder: Value, parent: Value) !*DebugSession {
        const self = try allocator.create(DebugSession);
        errdefer allocator.destroy(self);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const config = try json.clone(a, configuration);
        self.* = .{
            .arena = undefined,
            .handle = handle,
            .id = try a.dupe(u8, id),
            .configuration = config,
            .folder = try json.clone(a, folder),
            .parent = try json.clone(a, parent),
            .name = json.string(config, "name") orelse return error.MissingDebugName,
        };
        try self.configuration.object.put(a, "__sessionId", .{ .string = self.id });
        self.arena = arena;
        return self;
    }

    pub fn destroy(self: *DebugSession, allocator: Allocator) void {
        self.arena.deinit();
        allocator.destroy(self);
    }

    pub fn dto(self: *DebugSession, a: Allocator) !Value {
        var result: std.json.ObjectMap = .empty;
        try result.put(a, "id", .{ .string = self.id });
        try result.put(a, "type", json.field(self.configuration, "type"));
        try result.put(a, "name", .{ .string = self.name });
        try result.put(a, "configuration", self.configuration);
        if (self.folder != .null) try result.put(a, "folderUri", self.folder);
        if (self.parent != .null) try result.put(a, "parent", self.parent);
        return .{ .object = result };
    }

    fn request(self: *DebugSession, transport: Transport, command: []const u8, arguments: Value, sequence: *i64) !void {
        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var message: std.json.ObjectMap = .empty;
        sequence.* = self.next_seq;
        self.next_seq += 1;
        try message.put(a, "seq", .{ .integer = sequence.* });
        try message.put(a, "type", .{ .string = "request" });
        try message.put(a, "command", .{ .string = command });
        try message.put(a, "arguments", arguments);
        try transport.send(transport.context, self.handle, .{ .object = message });
    }

    pub fn initialize(self: *DebugSession, transport: Transport) !void {
        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var arguments: std.json.ObjectMap = .empty;
        try arguments.put(a, "clientID", .{ .string = "vscode" });
        try arguments.put(a, "clientName", .{ .string = "Minecode" });
        try arguments.put(a, "adapterID", json.field(self.configuration, "type"));
        try arguments.put(a, "pathFormat", .{ .string = "path" });
        try arguments.put(a, "linesStartAt1", .{ .bool = true });
        try arguments.put(a, "columnsStartAt1", .{ .bool = true });
        try arguments.put(a, "locale", .{ .string = "en" });
        try arguments.put(a, "supportsRunInTerminalRequest", .{ .bool = true });
        try self.request(transport, "initialize", .{ .object = arguments }, &self.initialize_seq);
    }

    pub fn respond(self: *DebugSession, transport: Transport, request_message: Value, success: bool, body: Value, error_message: ?[]const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var message: std.json.ObjectMap = .empty;
        try message.put(a, "seq", .{ .integer = self.next_seq });
        self.next_seq += 1;
        try message.put(a, "type", .{ .string = "response" });
        try message.put(a, "command", json.field(request_message, "command"));
        try message.put(a, "request_seq", json.field(request_message, "seq"));
        try message.put(a, "success", .{ .bool = success });
        if (body != .null) try message.put(a, "body", body);
        if (error_message) |err| try message.put(a, "message", .{ .string = err });
        try transport.send(transport.context, self.handle, .{ .object = message });
    }

    fn configurationDone(self: *DebugSession, transport: Transport) !void {
        if (self.supports_configuration_done and self.configuration_seq == 0) {
            try self.request(transport, "configurationDone", .{ .object = .empty }, &self.configuration_seq);
        }
    }

    pub fn disconnect(self: *DebugSession, transport: Transport) !void {
        if (self.phase == .ended or self.phase == .stopping) return;
        self.phase = .stopping;
        try self.request(transport, "disconnect", .{ .object = .empty }, &self.disconnect_seq);
    }

    pub fn end(self: *DebugSession, io: std.Io, transport: Transport) void {
        if (self.phase == .ended) return;
        self.phase = .ended;
        self.start_complete.set(io);
        transport.terminated(transport.context, self) catch {};
    }

    pub fn accept(self: *DebugSession, io: std.Io, transport: Transport, message: Value) !void {
        if (self.phase == .ended) return;
        const kind = json.string(message, "type") orelse return error.InvalidDebugMessage;
        if (eq(kind, "response")) {
            const sequence = json.integer(message, "request_seq") orelse return error.InvalidDebugMessage;
            const success = json.boolean(message, "success") orelse false;
            if (sequence == self.initialize_seq and sequence != 0) {
                if (!success) return self.end(io, transport);
                self.supports_configuration_done = json.boolean(json.field(message, "body"), "supportsConfigurationDoneRequest") orelse false;
                self.phase = .launching;
                try self.request(transport, json.string(self.configuration, "request") orelse "launch", self.configuration, &self.launch_seq);
                if (self.initialized) try self.configurationDone(transport);
            } else if (sequence == self.launch_seq and sequence != 0) {
                if (!success) return self.end(io, transport);
                if (self.phase != .stopping) self.phase = .running;
                self.start_success = true;
                try transport.started(transport.context, self);
                self.start_complete.set(io);
            } else if (sequence == self.configuration_seq and sequence != 0 and !success) {
                try self.disconnect(transport);
            } else if (sequence == self.disconnect_seq and sequence != 0) {
                self.end(io, transport);
            }
        } else if (eq(kind, "event")) {
            const event = json.string(message, "event") orelse return error.InvalidDebugMessage;
            if (eq(event, "initialized")) {
                self.initialized = true;
                if (self.phase != .initializing) try self.configurationDone(transport);
            } else if (eq(event, "terminated")) {
                try self.disconnect(transport);
            } else if (!eq(event, "output") and !eq(event, "exited") and !eq(event, "process") and !eq(event, "thread") and !eq(event, "stopped") and !eq(event, "continued") and !eq(event, "breakpoint") and !eq(event, "capabilities")) {
                try transport.custom_event(transport.context, self, message);
            }
        }
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
