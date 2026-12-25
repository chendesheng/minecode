// Port of the local process terminal portions of
// src/vs/workbench/api/browser/mainThreadTerminalService.ts.
// Main-thread RPC observes genuine TerminalService / TerminalInstance events.
// The native process backend owns I/O; this actor never polls model state.
const std = @import("std");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const terminal = @import("../../../platform/terminal/common/terminal.zig");
const pty = @import("../../../platform/terminal/node/pty.zig");
const service_mod = @import("../../contrib/terminal/browser/terminalService.zig");
const TerminalInstance = service_mod.TerminalInstance;
const TerminalService = service_mod.TerminalService;
const environment = @import("../../contrib/terminal/common/environmentVariableService.zig");
const extension_proxy = @import("../../contrib/terminal/browser/terminalProcessExtHostProxy.zig");
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;
const std_uri = @import("../../../base/common/stdUri.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Host = struct {
    context: *anyopaque,
    notify: *const fn (*anyopaque, []const u8, []const rpc.Arg) anyerror!void,
    show: *const fn (*anyopaque, usize, bool) anyerror!void,
    hide: *const fn (*anyopaque, usize) void,
    dispose: *const fn (*anyopaque, usize) anyerror!void,
    changed: *const fn (*anyopaque) void,
};

pub const MainThreadTerminalService = struct {
    allocator: Allocator,
    service: *TerminalService,
    host: Host,
    terminals: std.AutoHashMapUnmanaged(usize, *Tracked) = .empty,
    ext_ids: std.StringHashMapUnmanaged(usize) = .empty,
    create_listener: ?Subscription = null,
    active_listener: ?Subscription = null,
    process_support_registered: bool = false,
    data_events: bool = false,

    pub fn attach(self: *MainThreadTerminalService) !void {
        if (self.create_listener != null) return;
        self.create_listener = try self.service.on_did_create_instance.listenDisposable(self, created);
        self.active_listener = try self.service.group.on_did_change_active_instance.listenDisposable(self, activeChanged);
        // Preserve full serialized scope/options, not just the process merge
        // projection, when restoring collections in a restarted Node host.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var collections = std.json.Array.init(a);
        for (self.service.environment_collections.collections.keys(), self.service.environment_collections.collections.values()) |id, collection| {
            const map = try std.json.parseFromSliceLeaky(Value, a, collection.serialized, .{});
            var entry = std.json.Array.init(a);
            try entry.append(.{ .string = id });
            try entry.append(map);
            try collections.append(.{ .array = entry });
        }
        if (collections.items.len > 0) try self.host.notify(self.host.context, "$initEnvironmentVariableCollections", &.{.{ .json = .{ .array = collections } }});
        // Upstream sends initial state once when the host connects; future
        // changes are delivered by the instance and group events.
        for (0..self.service.instanceCount()) |index| try self.track(self.service.instanceAt(index).?);
        if (self.service.active()) |instance| try activeChanged(instance, self);
    }

    pub fn extensionPtyHost(self: *MainThreadTerminalService) extension_proxy.Host {
        return .{ .context = self, .request = customPtyRequest };
    }

    fn customPtyRequest(context: *anyopaque, id: usize, request: extension_proxy.Request) !void {
        const self: *MainThreadTerminalService = @ptrCast(@alignCast(context));
        const terminal_id: rpc.Arg = .{ .json = .{ .integer = @intCast(id) } };
        switch (request) {
            .start => |dimensions| {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const a = arena.allocator();
                var dto: std.json.ObjectMap = .empty;
                try dto.put(a, "columns", .{ .integer = dimensions.cols });
                try dto.put(a, "rows", .{ .integer = dimensions.rows });
                try self.host.notify(self.host.context, "$startExtensionTerminal", &.{ terminal_id, .{ .json = .{ .object = dto } } });
            },
            .input => |data| try self.host.notify(self.host.context, "$acceptProcessInput", &.{ terminal_id, .{ .json = .{ .string = data } } }),
            .shutdown => |immediate| try self.host.notify(self.host.context, "$acceptProcessShutdown", &.{ terminal_id, .{ .json = .{ .bool = immediate } } }),
        }
    }

    pub fn deinit(self: *MainThreadTerminalService) void {
        self.service.profile_service.detach();
        // An extension process cannot outlive its Node host. Dispose it
        // before releasing the callback context; native terminals survive.
        while (true) {
            var custom: ?*TerminalInstance = null;
            var instances = self.terminals.valueIterator();
            while (instances.next()) |entry| {
                if (entry.*.instance.extension_process != null) {
                    custom = entry.*.instance;
                    break;
                }
            }
            const instance = custom orelse break;
            const id = instance.id;
            self.host.dispose(self.host.context, id) catch {};
            if (self.terminals.get(id)) |tracked| {
                // A failing native view disposal must not leave a callback
                // to the freed extension host.
                tracked.instance.extension_process = null;
            }
        }
        if (self.create_listener) |listener| listener.dispose();
        if (self.active_listener) |listener| listener.dispose();
        var iterator = self.terminals.valueIterator();
        while (iterator.next()) |entry| entry.*.destroy();
        self.terminals.deinit(self.allocator);
        self.ext_ids.deinit(self.allocator);
    }

    fn created(instance: *TerminalInstance, self: *MainThreadTerminalService) !void {
        try self.track(instance);
    }

    fn activeChanged(instance: ?*TerminalInstance, self: *MainThreadTerminalService) !void {
        try self.host.notify(self.host.context, "$acceptActiveTerminalChanged", &.{.{ .json = if (instance) |value| .{ .integer = @intCast(value.id) } else .null }});
    }

    fn track(self: *MainThreadTerminalService, instance: *TerminalInstance) !void {
        if (self.terminals.contains(instance.id)) return;
        const tracked = try self.allocator.create(Tracked);
        tracked.* = .{ .owner = self, .instance = instance };
        errdefer tracked.destroy();
        try self.terminals.ensureUnusedCapacity(self.allocator, 1);
        if (instance.ext_host_id != null) try self.ext_ids.ensureUnusedCapacity(self.allocator, 1);
        if (instance.onDidDispose) |*event| tracked.listeners[0] = try event.listenDisposable(tracked, Tracked.closed);
        if (self.data_events) {
            if (instance.onData) |*event| tracked.listeners[1] = try event.listenDisposable(tracked, Tracked.data);
        }
        if (instance.onDidChangeTitle) |*event| tracked.listeners[2] = try event.listenSignal(tracked, Tracked.title);
        if (instance.onDidChangeDimensions) |*event| tracked.listeners[3] = try event.listenSignal(tracked, Tracked.dimensions);
        if (instance.onDidInputData) |*event| tracked.listeners[4] = try event.listenSignal(tracked, Tracked.interaction);
        self.terminals.putAssumeCapacityNoClobber(instance.id, tracked);
        if (instance.ext_host_id) |id| self.ext_ids.putAssumeCapacity(id, instance.id);
        // A send failure cannot release a listener while the instance still
        // owns it: keep the tracked registration until detach/teardown.
        tracked.opened() catch |err| std.log.warn("Terminal open notification failed: {s}", .{@errorName(err)});
        instance.startExtensionProcess() catch |err| std.log.warn("Extension terminal launch failed: {s}", .{@errorName(err)});
    }

    pub fn invoke(self: *MainThreadTerminalService, method: []const u8, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        if (eq(method, "$registerCompletionProvider") or eq(method, "$unregisterCompletionProvider")) {
            return .empty;
        }
        if (eq(method, "$registerProfileProvider")) {
            const id = string(arg(args, 0)) orelse return error.InvalidArguments;
            const extension_id = string(arg(args, 1)) orelse return error.InvalidArguments;
            try self.service.profile_service.registerProvider(extension_id, id);
            return .empty;
        }
        if (eq(method, "$unregisterProfileProvider")) {
            self.service.profile_service.unregisterProvider(string(arg(args, 0)) orelse return error.InvalidArguments);
            return .empty;
        }
        if (eq(method, "$registerProcessSupport")) {
            self.process_support_registered = boolean(arg(args, 0)) orelse false;
            return .empty;
        }
        if (eq(method, "$startSendingDataEvents")) {
            if (!self.data_events) {
                self.data_events = true;
                var iterator = self.terminals.valueIterator();
                while (iterator.next()) |entry| {
                    const tracked = entry.*;
                    if (tracked.listeners[1] == null) {
                        if (tracked.instance.onData) |*event| {
                            tracked.listeners[1] = try event.listenDisposable(tracked, Tracked.data);
                        }
                    }
                }
            }
            return .empty;
        }
        if (eq(method, "$stopSendingDataEvents")) {
            self.data_events = false;
            var iterator = self.terminals.valueIterator();
            while (iterator.next()) |entry| {
                const tracked = entry.*;
                if (tracked.listeners[1]) |listener| {
                    listener.dispose();
                    tracked.listeners[1] = null;
                }
                tracked.tail_len = 0;
            }
            return .empty;
        }
        if (eq(method, "$setEnvironmentVariableCollection")) {
            try self.setCollection(args, arena);
            return .empty;
        }
        if (eq(method, "$createTerminal")) {
            const id = string(arg(args, 0)) orelse return error.InvalidArguments;
            if (self.ext_ids.contains(id)) return error.TerminalAlreadyExists;
            if (!pty.is_supported) return .{ .err = .{ .name = "Unsupported", .message = "Native PTY process support is unavailable on this platform" } };
            const config = arg(args, 1);
            const location = field(config, "location");
            if (integer(location) == 2 or field(location, "viewColumn") != .null) return .{ .err = .{ .name = "Unsupported", .message = "Extension terminal editor placement is not yet supported" } };
            const command_args = field(config, "shellArgs");
            var shell_args: ?[]const []const u8 = null;
            if (command_args == .array) {
                const values = try arena.alloc([]const u8, command_args.array.items.len);
                for (command_args.array.items, values) |value, *target| target.* = string(value) orelse return error.InvalidArguments;
                shell_args = values;
            } else if (command_args == .string and !terminal.is_windows) return error.UnsupportedShellArgs;
            const cwd_value = field(config, "cwd");
            const cwd = string(cwd_value) orelse if (cwd_value == .object) try std_uri.fsPath(try std.Uri.parse(try std_uri.encodedResourceFromJson(arena, cwd_value)), arena) else null;
            const env_value = field(config, "env");
            var env: std.ArrayList(terminal.EnvVar) = .empty;
            if (env_value == .object) {
                for (env_value.object.keys(), env_value.object.values()) |key, value| {
                    if (value != .string and value != .null) continue;
                    try env.append(arena, .{ .key = key, .value = string(value) });
                }
            }
            const parent = if (field(location, "parentTerminal") != .null) self.resolve(field(location, "parentTerminal")) else if (boolean(field(location, "splitActiveTerminal")) orelse false) self.service.active() else null;
            _ = try self.service.createExtensionTerminal(.{
                .ext_host_id = id,
                .extension_pty = if (boolean(field(config, "isExtensionCustomPtyTerminal")) orelse false) self.extensionPtyHost() else null,
                .name = string(field(config, "name")),
                .shell = string(field(config, "shellPath")),
                .args = shell_args,
                .raw_args = string(command_args),
                .cwd = cwd,
                .env = env.items,
                .strict_env = boolean(field(config, "strictEnv")) orelse false,
                .hidden_from_user = boolean(field(config, "hideFromUser")) orelse false,
                .initial_text = string(field(config, "initialText")),
                .split_parent = if (parent) |value| value.id else null,
            });
            self.host.changed(self.host.context);
            return .empty;
        }
        if (eq(method, "$sendProcessData") or eq(method, "$sendProcessReady") or eq(method, "$sendProcessExit") or eq(method, "$sendProcessProperty")) {
            const instance = self.resolve(arg(args, 0)) orelse return .empty;
            if (instance.extension_process == null) return .empty;
            if (eq(method, "$sendProcessData")) {
                instance.acceptExtensionData(string(arg(args, 1)) orelse return error.InvalidArguments);
            } else if (eq(method, "$sendProcessReady")) {
                const pid = integer(arg(args, 1)) orelse return error.InvalidArguments;
                instance.acceptExtensionReady(pid, string(arg(args, 2)) orelse "");
                if (self.terminals.get(instance.id)) |tracked| try tracked.notify("$acceptTerminalProcessId", &.{if (pid >= 0) .{ .json = .{ .integer = pid } } else .undefined});
            } else if (eq(method, "$sendProcessExit")) {
                const code = if (integer(arg(args, 1))) |value| std.math.cast(i32, value) else null;
                instance.acceptExtensionExit(code);
            } else {
                const property = arg(args, 1);
                const kind = string(field(property, "type")) orelse return error.InvalidArguments;
                if (eq(kind, "title")) try instance.rename(string(field(property, "value")) orelse return error.InvalidArguments);
                if (eq(kind, "cwd") or eq(kind, "initialCwd")) instance.acceptExtensionCwd(string(field(property, "value")) orelse "", eq(kind, "initialCwd"));
            }
            self.host.changed(self.host.context);
            return .empty;
        }
        if (eq(method, "$show") or eq(method, "$hide") or eq(method, "$dispose") or eq(method, "$sendText")) {
            const instance = self.resolve(arg(args, 0)) orelse return .empty;
            if (eq(method, "$show")) {
                try self.host.show(self.host.context, instance.id, boolean(arg(args, 1)) orelse false);
            } else if (eq(method, "$hide")) {
                if (self.service.active() == instance) self.host.hide(self.host.context, instance.id);
            } else if (eq(method, "$dispose")) {
                try self.host.dispose(self.host.context, instance.id);
            } else {
                const text = string(arg(args, 1)) orelse return error.InvalidArguments;
                try instance.sendText(text, boolean(arg(args, 2)) orelse true);
            }
            self.host.changed(self.host.context);
            return .empty;
        }
        return .{ .err = .{ .name = "Unsupported", .message = method } };
    }

    fn resolve(self: *MainThreadTerminalService, value: Value) ?*TerminalInstance {
        if (integer(value)) |id| {
            if (id < 0) return null;
            return self.service.getInstanceFromId(@intCast(id));
        }
        if (string(value)) |id| {
            return self.service.getInstanceFromId(self.ext_ids.get(id) orelse return null);
        }
        return null;
    }

    fn setCollection(self: *MainThreadTerminalService, args: []const rpc.Arg, arena: Allocator) !void {
        const id = string(arg(args, 0)) orelse return error.InvalidArguments;
        const persistent = boolean(arg(args, 1)) orelse false;
        const value = arg(args, 2);
        if (value == .null) {
            self.service.environment_collections.delete(id);
            return;
        }
        if (value != .array) return error.InvalidArguments;
        var mutators: std.ArrayList(environment.Mutator) = .empty;
        for (value.array.items) |entry| {
            if (entry != .array or entry.array.items.len != 2) continue;
            const key = string(entry.array.items[0]) orelse continue;
            const dto = entry.array.items[1];
            const variable = string(field(dto, "variable")) orelse continue;
            const text = string(field(dto, "value")) orelse continue;
            const kind = integer(field(dto, "type")) orelse continue;
            if (kind < 1 or kind > 3) continue;
            const scope = field(field(dto, "scope"), "workspaceFolder");
            const index = integer(field(scope, "index"));
            const options = field(dto, "options");
            try mutators.append(arena, .{
                .key = key,
                .variable = variable,
                .value = text,
                .kind = @fromBackingInt(@intCast(kind)),
                .workspace_index = if (index) |i| std.math.cast(usize, i) else null,
                .apply_at_process_creation = boolean(field(options, "applyAtProcessCreation")) orelse true,
                .apply_at_shell_integration = boolean(field(options, "applyAtShellIntegration")) orelse false,
            });
        }
        const serialized = try std.json.Stringify.valueAlloc(arena, value, .{});
        try self.service.environment_collections.set(id, persistent, mutators.items, serialized);
    }

    const Tracked = struct {
        owner: *MainThreadTerminalService,
        instance: *TerminalInstance,
        listeners: [5]?Subscription = @splat(null),
        tail: [4]u8 = undefined,
        tail_len: usize = 0,

        fn destroy(self: *Tracked) void {
            for (self.listeners) |listener| if (listener) |value| value.dispose();
            self.owner.allocator.destroy(self);
        }

        fn notify(self: *Tracked, method: []const u8, args: []const rpc.Arg) !void {
            if (args.len + 1 <= 8) {
                var items: [8]rpc.Arg = undefined;
                items[0] = .{ .json = .{ .integer = @intCast(self.instance.id) } };
                @memcpy(items[1 .. args.len + 1], args);
                try self.owner.host.notify(self.owner.host.context, method, items[0 .. args.len + 1]);
                return;
            }
            var items: std.ArrayList(rpc.Arg) = .empty;
            defer items.deinit(self.owner.allocator);
            try items.ensureTotalCapacity(self.owner.allocator, args.len + 1);
            items.appendAssumeCapacity(.{ .json = .{ .integer = @intCast(self.instance.id) } });
            items.appendSliceAssumeCapacity(args);
            try self.owner.host.notify(self.owner.host.context, method, items.items);
        }

        fn opened(self: *Tracked) !void {
            var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const instance = self.instance;
            var config: std.json.ObjectMap = .empty;
            if (instance.static_title) |name| try config.put(a, "name", .{ .string = name });
            try config.put(a, "executable", .{ .string = instance.shell_path });
            var args = std.json.Array.init(a);
            for (instance.shell_args) |value| try args.append(.{ .string = value });
            try config.put(a, "args", if (instance.raw_shell_args) |raw| .{ .string = raw } else .{ .array = args });
            if (instance.initial_cwd) |cwd| try config.put(a, "cwd", .{ .string = cwd });
            var env: std.json.ObjectMap = .empty;
            for (instance.creation_env) |entry| try env.put(a, entry.key, if (entry.value) |value| .{ .string = value } else .null);
            try config.put(a, "env", .{ .object = env });
            try config.put(a, "hideFromUser", .{ .bool = instance.hidden_from_user });
            try self.notify("$acceptTerminalOpened", &.{ if (instance.ext_host_id) |id| .{ .json = .{ .string = id } } else .undefined, .{ .json = .{ .string = instance.displayTitle() } }, .{ .json = .{ .object = config } } });
            if (instance.processId()) |pid| try self.notify("$acceptTerminalProcessId", &.{.{ .json = .{ .integer = pid } }});
            if (instance.shell_type) |shell| try self.notify("$acceptTerminalShellType", &.{.{ .json = .{ .string = @tagName(shell) } }});
            try dimensions(self);
        }

        fn closed(instance: *TerminalInstance, self: *Tracked) !void {
            const owner = self.owner;
            defer {
                if (instance.ext_host_id) |id| _ = owner.ext_ids.remove(id);
                _ = owner.terminals.remove(instance.id);
                self.destroy();
            }
            try self.notify("$acceptTerminalClosed", &.{
                if (instance.exit) |result| if (result.code) |code| .{ .json = .{ .integer = code } } else .undefined else .undefined,
                .{ .json = .{ .integer = @backingInt(instance.exit_reason) } },
            });
        }

        fn title(self: *Tracked) !void {
            try self.notify("$acceptTerminalTitleChange", &.{.{ .json = .{ .string = self.instance.displayTitle() } }});
        }

        fn dimensions(self: *Tracked) !void {
            const cols: rpc.Arg = .{ .json = .{ .integer = self.instance.cols } };
            const rows: rpc.Arg = .{ .json = .{ .integer = self.instance.rows } };
            try self.notify("$acceptTerminalDimensions", &.{ cols, rows });
            try self.notify("$acceptTerminalMaximumDimensions", &.{ cols, rows });
        }

        fn interaction(self: *Tracked) !void {
            try self.notify("$acceptTerminalInteraction", &.{});
        }

        fn data(bytes: []const u8, self: *Tracked) !void {
            if (!self.owner.data_events or bytes.len == 0) return;
            // Fast path: when there is no carry-over UTF-8 fragment and the
            // incoming chunk is valid UTF-8, avoid all intermediate buffers.
            if (self.tail_len == 0 and std.unicode.utf8ValidateSlice(bytes)) {
                try self.notify("$acceptTerminalProcessData", &.{.{ .json = .{ .string = bytes } }});
                return;
            }
            // PTY reads may divide UTF-8 characters. Retain the unfinished
            // prefix until the next I/O event, like Node's StringDecoder.
            var input: std.ArrayList(u8) = .empty;
            defer input.deinit(self.owner.allocator);
            try input.ensureTotalCapacity(self.owner.allocator, self.tail_len + bytes.len);
            input.appendSliceAssumeCapacity(self.tail[0..self.tail_len]);
            input.appendSliceAssumeCapacity(bytes);
            self.tail_len = 0;
            var output: std.ArrayList(u8) = .empty;
            defer output.deinit(self.owner.allocator);
            try output.ensureTotalCapacity(self.owner.allocator, input.items.len);
            var i: usize = 0;
            while (i < input.items.len) {
                const len = std.unicode.utf8ByteSequenceLength(input.items[i]) catch {
                    try output.appendSlice(self.owner.allocator, "�");
                    i += 1;
                    continue;
                };
                if (i + len > input.items.len) {
                    self.tail_len = input.items.len - i;
                    @memcpy(self.tail[0..self.tail_len], input.items[i..]);
                    break;
                }
                const chunk = input.items[i..][0..len];
                _ = std.unicode.utf8Decode(chunk) catch {
                    try output.appendSlice(self.owner.allocator, "�");
                    i += 1;
                    continue;
                };
                try output.appendSlice(self.owner.allocator, chunk);
                i += len;
            }
            if (output.items.len > 0) try self.notify("$acceptTerminalProcessData", &.{.{ .json = .{ .string = output.items } }});
        }
    };
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn arg(args: []const rpc.Arg, i: usize) Value {
    return if (i < args.len and args[i] == .json) args[i].json else .null;
}
fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn string(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}
fn integer(value: Value) ?i64 {
    return if (value == .integer) value.integer else null;
}
fn boolean(value: Value) ?bool {
    return if (value == .bool) value.bool else null;
}
