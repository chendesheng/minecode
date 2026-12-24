// Port of src/vs/workbench/api/browser/mainThreadDebugService.ts.
// Main-thread bridge for extension-host debug adapters and providers used by
// debug launches/attaches and test runners. Interactive debug UI is not ported.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const DebugService = @import("../../contrib/debug/browser/debugService.zig").DebugService;
const DebugSession = @import("../../contrib/debug/browser/debugSession.zig").DebugSession;
const Window = @import("../../../base/common/windowDispatch.zig").Queue;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const MainThreadDebugService = struct {
    allocator: Allocator,
    window: *Window,
    service: *DebugService,
    host: Host,
    providers: std.AutoArrayHashMapUnmanaged(i64, Provider) = .empty,
    factories: std.AutoHashMapUnmanaged(i64, []const u8) = .empty,
    debug_types: std.StringHashMapUnmanaged(void) = .empty,
    group: std.Io.Group = .init,
    focused: ?u32 = null,

    pub const Host = struct {
        context: *anyopaque,
        request: *const fn (*anyopaque, Allocator, []const u8, []const rpc.Arg, bool) anyerror!Value,
        notify: *const fn (*anyopaque, []const u8, []const rpc.Arg) anyerror!void,
        activate: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
    };

    const Provider = struct { kind: []const u8, resolve: bool, resolve_substituted: bool };

    pub fn deinit(self: *MainThreadDebugService) void {
        self.group.cancel(self.window.io);
        self.service.clear();
        for (self.providers.values()) |provider| self.allocator.free(provider.kind);
        self.providers.deinit(self.allocator);
        var factories = self.factories.valueIterator();
        while (factories.next()) |kind| self.allocator.free(kind.*);
        self.factories.deinit(self.allocator);
        var types = self.debug_types.keyIterator();
        while (types.next()) |kind| self.allocator.free(kind.*);
        self.debug_types.deinit(self.allocator);
    }

    fn transport(self: *MainThreadDebugService) DebugSession.Transport {
        return .{ .context = self, .send = send, .started = started, .terminated = terminated, .custom_event = customEvent };
    }

    fn send(context: *anyopaque, handle: u32, message: Value) !void {
        const self: *MainThreadDebugService = @ptrCast(@alignCast(context));
        try self.host.notify(self.host.context, "$sendDAMessage", &.{ integerArg(handle), .{ .json = message } });
    }

    fn sendSession(self: *MainThreadDebugService, method: []const u8, session: *DebugSession, extra: ?Value) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const dto = try session.dto(arena.allocator());
        if (extra) |value| {
            try self.host.notify(self.host.context, method, &.{ .{ .json = dto }, .{ .json = value } });
        } else try self.host.notify(self.host.context, method, &.{.{ .json = dto }});
    }

    fn started(context: *anyopaque, session: *DebugSession) !void {
        const self: *MainThreadDebugService = @ptrCast(@alignCast(context));
        if (self.focused == null) {
            self.focused = session.handle;
            try self.sendSession("$acceptDebugSessionActiveChanged", session, null);
        }
        try self.sendSession("$acceptDebugSessionStarted", session, null);
    }

    fn terminated(context: *anyopaque, session: *DebugSession) !void {
        const self: *MainThreadDebugService = @ptrCast(@alignCast(context));
        try self.sendSession("$acceptDebugSessionTerminated", session, null);
        if (self.focused == session.handle) {
            self.focused = null;
            try self.host.notify(self.host.context, "$acceptDebugSessionActiveChanged", &.{.undefined});
        }
        // Stop is an asynchronous extension-host operation. Use the RPC
        // notification path so the end event can be delivered immediately.
        try self.host.notify(self.host.context, "$stopDASession", &.{integerArg(session.handle)});
    }

    fn customEvent(context: *anyopaque, session: *DebugSession, message: Value) !void {
        const self: *MainThreadDebugService = @ptrCast(@alignCast(context));
        try self.sendSession("$acceptDebugSessionCustomEvent", session, message);
    }

    pub fn invoke(self: *MainThreadDebugService, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (eq(method, "$startDebugging")) {
            const config = arg(args, 1);
            const options = arg(args, 2);
            // The debug service has no launch.json configuration manager yet,
            // so only an explicit configuration object can be started.
            if (config != .object) return .{ .json = .{ .bool = false } };
            const work = try self.allocator.create(StartRequest);
            errdefer self.allocator.destroy(work);
            work.* = .{ .owner = self, .arena = .init(self.allocator), .folder = undefined, .config = undefined, .options = undefined };
            errdefer work.arena.deinit();
            const a = work.arena.allocator();
            work.folder = try rpc.cloneJsonValue(a, arg(args, 0));
            work.config = try rpc.cloneJsonValue(a, config);
            work.options = try rpc.cloneJsonValue(a, options);
            return .{ .deferred = .{ .context = work, .start = StartRequest.start } };
        } else if (eq(method, "$registerDebugTypes")) {
            const kinds = arg(args, 0);
            if (kinds != .array) return error.InvalidArguments;
            for (kinds.array.items) |kind| {
                if (kind != .string or self.debug_types.contains(kind.string)) continue;
                const copy = try self.allocator.dupe(u8, kind.string);
                errdefer self.allocator.free(copy);
                try self.debug_types.put(self.allocator, copy, {});
            }
        } else if (eq(method, "$registerDebugConfigurationProvider")) {
            const handle = try number(arg(args, 5));
            const kind = try text(arg(args, 0));
            const copy = try self.allocator.dupe(u8, kind);
            errdefer self.allocator.free(copy);
            const previous = try self.providers.fetchPut(self.allocator, handle, .{ .kind = copy, .resolve = arg(args, 3) == .bool and arg(args, 3).bool, .resolve_substituted = arg(args, 4) == .bool and arg(args, 4).bool });
            if (previous) |entry| self.allocator.free(entry.value.kind);
        } else if (eq(method, "$unregisterDebugConfigurationProvider")) {
            if (self.providers.fetchOrderedRemove(try number(arg(args, 0)))) |entry| self.allocator.free(entry.value.kind);
        } else if (eq(method, "$registerDebugAdapterDescriptorFactory")) {
            const handle = try number(arg(args, 1));
            const copy = try self.allocator.dupe(u8, try text(arg(args, 0)));
            errdefer self.allocator.free(copy);
            if (try self.factories.fetchPut(self.allocator, handle, copy)) |entry| self.allocator.free(entry.value);
        } else if (eq(method, "$unregisterDebugAdapterDescriptorFactory")) {
            if (self.factories.fetchRemove(try number(arg(args, 0)))) |entry| self.allocator.free(entry.value);
        } else if (eq(method, "$sessionCached")) {
            // Sending the full DTO is valid even if the extension host has
            // cached it; session identity remains the same.
        } else if (eq(method, "$acceptDAMessage") or eq(method, "$acceptDAError") or eq(method, "$acceptDAExit")) {
            const handle = std.math.cast(u32, try number(arg(args, 0))) orelse return error.InvalidArguments;
            if (self.service.get(handle)) |session| {
                if (eq(method, "$acceptDAMessage")) {
                    const message = arg(args, 1);
                    const kind = string(message, "type") orelse "";
                    const result = if (eq(kind, "request")) self.reverseRequest(session, message) else session.accept(self.window.io, self.transport(), message);
                    result catch |err| {
                        std.log.scoped(.debug_service).warn("Adapter message failed: {s}", .{@errorName(err)});
                        session.end(self.window.io, self.transport());
                    };
                } else {
                    if (eq(method, "$acceptDAError")) std.log.scoped(.debug_service).warn("Debug adapter error: {s}", .{text(arg(args, 2)) catch ""});
                    session.end(self.window.io, self.transport());
                }
                self.service.collect(session);
            }
        } else if (eq(method, "$stopDebugging")) {
            const id = arg(args, 0);
            if (id == .string) {
                if (self.service.getById(id.string)) |session| try session.disconnect(self.transport());
            } else {
                var sessions = self.service.sessions.valueIterator();
                while (sessions.next()) |session| try session.*.disconnect(self.transport());
            }
        } else if (eq(method, "$setDebugSessionName")) {
            if (self.service.getById(try text(arg(args, 0)))) |session| {
                session.name = try session.arena.allocator().dupe(u8, try text(arg(args, 1)));
                try self.sendSession("$acceptDebugSessionNameChanged", session, .{ .string = session.name });
            }
        } else return ext_host_proxy.unsupportedActorReply(14, method, arena);
        return .empty;
    }

    fn reverseRequest(self: *MainThreadDebugService, session: *DebugSession, message: Value) !void {
        const command = string(message, "command") orelse return error.InvalidDebugMessage;
        if (!eq(command, "runInTerminal")) return session.respond(self.transport(), message, false, .null, "Unsupported reverse debug adapter request");
        const request = try self.allocator.create(TerminalRequest);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .arena = .init(self.allocator), .handle = session.handle, .message = undefined };
        errdefer request.arena.deinit();
        request.message = try rpc.cloneJsonValue(request.arena.allocator(), message);
        try self.group.concurrent(self.window.io, TerminalRequest.run, .{request});
    }

    const TerminalRequest = struct {
        owner: *MainThreadDebugService,
        arena: std.heap.ArenaAllocator,
        handle: u32,
        message: Value,

        fn run(self: *TerminalRequest) void {
            const actor = self.owner;
            defer actor.allocator.destroy(self);
            defer self.arena.deinit();
            const session = actor.service.get(self.handle) orelse return;
            const a = self.arena.allocator();
            const id = a.dupe(u8, session.id) catch return;
            const result = actor.host.request(actor.host.context, a, "$runInTerminal", &.{ .{ .json = field(self.message, "arguments") }, .{ .json = .{ .string = id } } }, false) catch |err| {
                if (actor.service.get(self.handle)) |live| live.respond(actor.transport(), self.message, false, .null, @errorName(err)) catch {};
                return;
            };
            if (actor.service.get(self.handle)) |live| {
                var body: std.json.ObjectMap = .empty;
                if (result == .integer) body.put(a, "processId", result) catch return;
                live.respond(actor.transport(), self.message, true, .{ .object = body }, null) catch {};
            }
        }
    };

    const StartRequest = struct {
        owner: *MainThreadDebugService,
        arena: std.heap.ArenaAllocator,
        folder: Value,
        config: Value,
        options: Value,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *StartRequest = @ptrCast(@alignCast(context));
            self.owner.group.concurrent(self.owner.window.io, run, .{ self, channel, id }) catch |err| {
                channel.sendReply(id, .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
                self.destroy();
            };
        }

        fn destroy(self: *StartRequest) void {
            const allocator = self.owner.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }

        fn run(self: *StartRequest, channel: *rpc.RpcProtocol, id: u32) void {
            defer self.destroy();
            const result = self.launch() catch |err| blk: {
                std.log.scoped(.debug_service).warn("Debug launch failed: {s}", .{@errorName(err)});
                break :blk false;
            };
            channel.sendReply(id, .{ .json = .{ .bool = result } });
        }

        fn launch(self: *StartRequest) !bool {
            const actor = self.owner;
            const a = self.arena.allocator();
            const kind = string(self.config, "type") orelse return error.MissingDebugType;
            // Upstream `DebugService.createSession`: options.noDebug only ever
            // sets the flag; the resolved configuration keeps its original
            // launch/attach request, noDebug value and adapter options.
            const options_no_debug = field(self.options, "noDebug");
            if (options_no_debug == .bool and options_no_debug.bool) {
                try self.config.object.put(a, "noDebug", .{ .bool = true });
            } else if (options_no_debug == .null) {
                if (string(self.options, "parentSessionID")) |parent_id| {
                    if (actor.service.getById(parent_id)) |parent| {
                        if (boolean(parent.configuration, "noDebug")) try self.config.object.put(a, "noDebug", .{ .bool = true });
                    }
                }
            }
            try actor.host.activate(actor.host.context, a, "onDebug");
            try actor.host.activate(actor.host.context, a, try std.fmt.allocPrint(a, "onDebugResolve:{s}", .{kind}));
            const provider_handles = try a.dupe(i64, actor.providers.keys());
            const folder: rpc.Arg = if (self.folder == .null) .undefined else .{ .json = self.folder };
            for ([_]bool{ false, true }) |substituted| {
                if (substituted) {
                    const result = try actor.host.request(actor.host.context, a, "$substituteVariables", &.{ folder, .{ .json = self.config } }, false);
                    if (result == .object) self.config = result;
                }
                for (provider_handles) |handle| {
                    const provider = actor.providers.get(handle) orelse continue;
                    if (!eq(provider.kind, kind) and !eq(provider.kind, "*")) continue;
                    if (if (substituted) !provider.resolve_substituted else !provider.resolve) continue;
                    const result = try actor.host.request(actor.host.context, a, if (substituted) "$resolveDebugConfigurationWithSubstitutedVariables" else "$resolveDebugConfiguration", &.{ .{ .json = .{ .integer = handle } }, folder, .{ .json = self.config } }, true);
                    if (result != .object) return false;
                    self.config = result;
                }
            }
            const session = try actor.service.create(self.config, self.folder, field(self.options, "parentSessionID"));
            defer {
                session.starting = false;
                actor.service.collect(session);
            }
            errdefer session.end(actor.window.io, actor.transport());
            _ = try actor.host.request(actor.host.context, a, "$startDASession", &.{ integerArg(session.handle), .{ .json = try session.dto(a) } }, false);
            if (session.phase == .ended) return false;
            try session.initialize(actor.transport());
            try session.start_complete.waitTimeout(actor.window.io, .{ .deadline = std.Io.Clock.Timestamp.fromNow(actor.window.io, .{ .clock = .awake, .raw = .fromMilliseconds(60_000) }) });
            return session.start_success;
        }
    };
};

fn arg(args: []const rpc.Arg, index: usize) Value {
    return if (index < args.len) args[index].jsonValue() orelse .null else .null;
}
fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn string(value: Value, key: []const u8) ?[]const u8 {
    return text(field(value, key)) catch null;
}
fn boolean(value: Value, key: []const u8) bool {
    const entry = field(value, key);
    return entry == .bool and entry.bool;
}
fn text(value: Value) ![]const u8 {
    return if (value == .string) value.string else error.InvalidArguments;
}
fn number(value: Value) !i64 {
    return if (value == .integer) value.integer else error.InvalidArguments;
}
fn integerArg(number_value: u32) rpc.Arg {
    return .{ .json = .{ .integer = number_value } };
}
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
