// Port of `src/vs/workbench/api/browser/mainThreadCommands.ts`.
//
// Terminal adaptation: extension commands are registered with the host's
// `ExtHostCommands` actor already; this actor tracks the registered ids for
// activation, reports them from `$getCommands`, fires `onCommand:` activation
// and forwards `$executeCommand` to the terminal command dispatcher. Reviving
// marshalled arguments is a no-op in the terminal JSON path.
const std = @import("std");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");

const menus_extension_point = @import("../../services/actions/common/menusExtensionPoint.zig");
const Window = @import("../../../base/common/windowDispatch.zig").Queue;
const proxyIdentifier = @import("../../services/extensions/common/proxyIdentifier.zig");
const keys = @import("../../../platform/contextkey/common/contextkey.zig");
const CommandRegistry = @import("../../browser/commands.zig").CommandRegistry;
const extension_points = @import("../../services/extensions/common/extensionsRegistry.zig");
const Disposable = @import("../../../base/common/lifecycle.zig").IDisposable;

const Completion = @import("../../../platform/commands/common/commands.zig").Completion;

const ContributedCommand = struct {
    owner: *MainThreadCommands,
    host: *manager.HostManager,
    id: []const u8,
    arena: std.heap.ArenaAllocator,

    fn run(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.host.executeContributedCommand(self.id, &.{});
    }

    fn runAsync(context: *anyopaque, args: []const std.json.Value, completion: Completion) !void {
        const self: *ContributedCommand = @ptrCast(@alignCast(context));
        try MainThreadCommands.executeAsync(self.owner, self.id, args, completion);
    }

    fn runWithArgument(context: *anyopaque, argument: @import("../../../platform/commands/common/commands.zig").CommandArgument) !void {
        const self: *ContributedCommand = @ptrCast(@alignCast(context));
        const value = argument.as(std.json.Value) orelse return error.InvalidArgument;
        if (value.* != .array) return error.InvalidArgument;
        try self.host.executeContributedCommand(self.id, value.array.items);
    }
};

pub const CommandHost = struct {
    context: *anyopaque,
    /// Executes a terminal/workbench command. Returns null for a void command.
    execute: *const fn (
        context: *anyopaque,
        id: []const u8,
        args: std.json.Value,
        arena: Allocator,
    ) anyerror!?std.json.Value,
};

pub const MainThreadCommands = struct {
    allocator: Allocator,
    host: *manager.HostManager,
    command_host: CommandHost,
    registry: *CommandRegistry,
    extensions: []const manager.ExtensionDescription,
    registrations: std.StringHashMap(?*ContributedCommand),
    declarations: ?menus_extension_point.CommandsExtensionPoint = null,
    point_handlers: [2]Disposable = .{ .none, .none },
    point_descriptions: ?[]const manager.ExtensionDescription = null,
    window: ?*Window = null,
    activations: std.Io.Group = .init,

    pub fn init(
        allocator: Allocator,
        host: *manager.HostManager,
        command_host: CommandHost,
        registry: *CommandRegistry,
        extensions: []const manager.ExtensionDescription,
        context_keys: ?*keys.ContextKeyService,
    ) !MainThreadCommands {
        if (context_keys) |service| registry.context_keys = service.interface();
        return .{
            .allocator = allocator,
            .host = host,
            .command_host = command_host,
            .registry = registry,
            .extensions = extensions,
            .registrations = .init(allocator),
        };
    }

    pub fn deinit(self: *MainThreadCommands) void {
        for (self.point_handlers) |handler| handler.dispose();
        if (self.window) |window| self.activations.cancel(window.io);
        if (self.declarations) |*declarations| declarations.deinit();
        var iterator = self.registrations.iterator();
        while (iterator.next()) |entry| {
            self.disposeCommand(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.registrations.deinit();
    }

    /// The manifest contributes commands before the executable host has
    /// activated. Runtime registrations below remain a separate lifecycle.
    pub fn attachDeclarations(self: *MainThreadCommands, window: ?*Window) !void {
        self.window = window;
        self.declarations = .init(self.allocator, self.registry, .{ .context = self, .execute = executeDeclared, .execute_async = executeAsync });
        errdefer {
            self.declarations.?.deinit();
            self.declarations = null;
        }
    }

    pub fn syncDeclarations(self: *MainThreadCommands, extensions: []const manager.ExtensionDescription) !void {
        self.extensions = extensions;
        if (self.declarations) |*declarations| try declarations.reconcile(extensions);
    }

    pub fn registerExtensionPoints(self: *MainThreadCommands, registry: *extension_points.ExtensionsRegistry) !void {
        // The existing terminal CommandsExtensionPoint consumes command and
        // commandPalette menu metadata together. Both upstream point
        // notifications reconcile that same owned declaration registry.
        for ([_][]const u8{ "commands", "menus" }, &self.point_handlers) |name, *registration| {
            const point = registry.getExtensionPoint(name) orelse try registry.registerExtensionPoint(name);
            registration.* = try point.setHandler(.{ .context = self, .handle = extensionPointChanged });
        }
    }

    fn extensionPointChanged(context: *anyopaque, _: []const extension_points.ExtensionPointUser, _: extension_points.ExtensionPointUserDelta) !void {
        const self: *MainThreadCommands = @ptrCast(@alignCast(context));
        if (self.declarations) |*declarations| try declarations.reconcile(self.point_descriptions orelse self.extensions);
    }

    fn executeDeclared(context: *anyopaque, id: []const u8, values: []const std.json.Value) !void {
        const self: *MainThreadCommands = @ptrCast(@alignCast(context));
        if (self.registrations.contains(id)) return self.host.executeContributedCommand(id, values);
        const window = self.window orelse return error.ExtensionHostUnavailable;
        const request = try ActivationRequest.create(self, id, values, false);
        errdefer request.destroy();
        try self.activations.concurrent(window.io, ActivationRequest.run, .{ request, null, 0 });
    }

    // A sequence needs the actual extension reply, including for commands
    // already activated. Reuse the activation fiber and its cancellation.
    fn executeAsync(context: *anyopaque, id: []const u8, args: []const std.json.Value, completion: Completion) !void {
        const self: *MainThreadCommands = @ptrCast(@alignCast(context));
        const window = self.window orelse return error.ExtensionHostUnavailable;
        const request = try ActivationRequest.create(self, id, args, false);
        errdefer request.destroy();
        request.completion = completion;
        try self.activations.concurrent(window.io, ActivationRequest.run, .{ request, null, 0 });
    }

    const ActivationRequest = struct {
        completion: ?Completion = null,
        owner: *MainThreadCommands,
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        args: []std.json.Value,
        retry_after_activation: bool,

        fn create(owner: *MainThreadCommands, id: []const u8, values: []const std.json.Value, retry: bool) !*ActivationRequest {
            const request = try owner.allocator.create(ActivationRequest);
            errdefer owner.allocator.destroy(request);
            request.* = .{ .owner = owner, .arena = .init(owner.allocator), .id = undefined, .args = undefined, .retry_after_activation = retry };
            errdefer request.arena.deinit();
            const a = request.arena.allocator();
            request.id = try a.dupe(u8, id);
            request.args = try a.alloc(std.json.Value, values.len);
            for (values, request.args) |value, *target| target.* = try rpc.cloneJsonValue(a, value);
            return request;
        }

        fn destroy(self: *ActivationRequest) void {
            const allocator = self.owner.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *ActivationRequest = @ptrCast(@alignCast(context));
            self.owner.activations.concurrent(self.owner.window.?.io, run, .{ self, channel, id }) catch |err| {
                channel.sendReply(id, .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
                self.destroy();
            };
        }

        fn run(self: *ActivationRequest, channel: ?*rpc.RpcProtocol, request_id: u32) void {
            defer self.destroy();
            const value = self.activateAndExecute() catch |err| {
                if (self.completion) |done| return done.finish(done.context, err);
                if (channel) |reply_channel| {
                    const message = if (err == error.RetryContributedCommand) "$executeCommand:retry" else @errorName(err);
                    reply_channel.sendReply(request_id, .{ .err = .{ .name = "Error", .message = message } });
                } else if (err != error.Canceled) std.log.scoped(.extension_commands).warn("Command {s} failed: {s}", .{ self.id, @errorName(err) });
                return;
            };
            if (self.completion) |done| return done.finish(done.context, null);
            if (channel) |reply_channel| reply_channel.sendReply(request_id, .{ .json = value });
        }

        fn activateAndExecute(self: *ActivationRequest) !std.json.Value {
            const actor = self.owner;
            const a = self.arena.allocator();
            if (!actor.registrations.contains(self.id)) {
                const event = try std.fmt.allocPrint(a, "onCommand:{s}", .{self.id});
                const extension_service = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService);
                _ = try actor.host.requestAwait(actor.window.?, a, extension_service, "$activateByEvent", &.{ .{ .json = .{ .string = event } }, .{ .json = .{ .integer = 0 } } }, null, std.math.maxInt(u32));
            }
            // Upstream ExtHostCommands retries locally after activating a
            // command with arguments; this preserves original JS objects.
            if (self.retry_after_activation) return error.RetryContributedCommand;
            const call_args = try a.alloc(rpc.Arg, self.args.len + 1);
            call_args[0] = .{ .json = .{ .string = self.id } };
            for (self.args, call_args[1..]) |value, *arg| arg.* = .{ .json = value };
            return actor.host.requestAwait(actor.window.?, a, ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", call_args, null, std.math.maxInt(u32));
        }
    };

    fn disposeCommand(self: *MainThreadCommands, value: ?*ContributedCommand) void {
        const cmd = value orelse return;
        if (self.registry.get(cmd.id)) |info| {
            if (info.context == @as(*anyopaque, @ptrCast(cmd))) self.registry.unregister(cmd.id);
        }
        cmd.arena.deinit();
        self.allocator.destroy(cmd);
    }

    fn registerRuntime(self: *MainThreadCommands, id: []const u8) !?*ContributedCommand {
        if (self.registry.get(id) != null) return null;
        // Commands registered at runtime without a declaration (for example
        // converted CodeLens commands) still execute but have no palette row.
        const binding = try self.allocator.create(ContributedCommand);
        errdefer self.allocator.destroy(binding);
        binding.* = .{ .owner = self, .host = self.host, .id = id, .arena = .init(self.allocator) };
        errdefer binding.arena.deinit();
        try self.registry.registerCommand(.{ .id = id, .context = binding, .run = ContributedCommand.run, .run_with_argument = ContributedCommand.runWithArgument, .run_async = ContributedCommand.runAsync }, .{ .id = id, .title = id }, .{ .show_in_palette = false });
        return binding;
    }

    pub fn invoke(
        self: *MainThreadCommands,
        method: []const u8,
        args: []const rpc.Arg,
        arena: Allocator,
    ) !rpc.HandlerReply {
        if (std.mem.eql(u8, method, "$registerCommand")) {
            const id = stringArg(args, 0) orelse return error.InvalidArguments;
            if (!self.registrations.contains(id)) {
                const owned = try self.allocator.dupe(u8, id);
                errdefer self.allocator.free(owned);
                try self.registrations.ensureUnusedCapacity(1);
                self.registrations.putAssumeCapacity(owned, try self.registerRuntime(owned));
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$unregisterCommand")) {
            const id = stringArg(args, 0) orelse return error.InvalidArguments;
            if (self.registrations.fetchRemove(id)) |entry| {
                self.disposeCommand(entry.value);
                self.allocator.free(entry.key);
            }
            return .empty;
        }
        if (std.mem.eql(u8, method, "$fireCommandActivationEvent")) {
            const id = stringArg(args, 0) orelse return error.InvalidArguments;
            var buffer: [256]u8 = undefined;
            const event = std.fmt.bufPrint(&buffer, "onCommand:{s}", .{id}) catch return error.InvalidArguments;
            try self.activate(event);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$executeCommand")) {
            const id = stringArg(args, 0) orelse return error.InvalidArguments;
            const command_args = if (args.len > 1) args[1].jsonValue() orelse .null else .null;
            if (self.window != null) {
                const declared = if (self.declarations) |*point| point.declarations.contains(id) else false;
                const runtime = if (self.registrations.get(id)) |binding| binding != null else false;
                if (declared or runtime) {
                    const values = if (command_args == .array) command_args.array.items else &.{};
                    const registered = self.registrations.contains(id);
                    const retry = !registered and values.len > 0 and args.len > 2 and args[2] == .json and args[2].json == .bool and args[2].json.bool;
                    if (args.len > 1 and args[1] == .json_buffers and !retry) return error.UnsupportedCommandBuffers;
                    const request = try ActivationRequest.create(self, id, if (retry) &.{} else values, retry);
                    return .{ .deferred = .{ .context = request, .start = ActivationRequest.start } };
                }
            }
            const result = self.command_host.execute(self.command_host.context, id, command_args, arena) catch return error.RequestFailed;
            if (result) |value| return .{ .json = value };
            return .empty;
        }
        if (std.mem.eql(u8, method, "$getCommands")) {
            var list = std.json.Array.init(arena);
            var commands_iter = self.registry.platform.iterator();
            while (commands_iter.next()) |command| {
                if (!self.registrations.contains(command.id)) try list.append(.{ .string = try arena.dupe(u8, command.id) });
            }
            var iterator = self.registrations.keyIterator();
            while (iterator.next()) |key| try list.append(.{ .string = try arena.dupe(u8, key.*) });
            return .{ .json = .{ .array = list } };
        }
        if (methodKind(method) == .request) {
            return .{ .err = .{ .name = "Unsupported", .message = method } };
        }
        return .empty;
    }

    fn activate(self: *MainThreadCommands, event: []const u8) !void {
        try self.host.activateByEvent(event, 0);
    }
};

fn methodKind(method: []const u8) protocol.MethodKind {
    for (protocol.MainThreadCommands.methods) |candidate| {
        if (std.mem.eql(u8, candidate.name, method)) return candidate.kind;
    }
    return .notification;
}

fn stringArg(args: []const rpc.Arg, index: usize) ?[]const u8 {
    if (index >= args.len or args[index] != .json or args[index].json != .string) return null;
    return args[index].json.string;
}

test "MainThreadCommands: tracks registrations and dispatches" {
    const allocator = std.testing.allocator;
    // The test never sends a request, so a null host is enough.
    const Fake = struct {
        fn execute(_: *anyopaque, id: []const u8, args: std.json.Value, _: Allocator) anyerror!?std.json.Value {
            _ = args;
            if (std.mem.eql(u8, id, "echo")) return .{ .string = "echo" };
            return null;
        }
    };
    var registry = CommandRegistry.init(allocator);
    defer registry.deinit();
    var description = try manager.readExtensionDescription(allocator, std.testing.io, "host/test-fixtures/language-features");
    defer description.deinit(allocator);
    var actor = try MainThreadCommands.init(allocator, undefined, .{ .context = undefined, .execute = Fake.execute }, &registry, &.{description}, null);
    defer actor.deinit();
    try actor.attachDeclarations(null);
    try actor.syncDeclarations(actor.extensions);
    try std.testing.expectEqualStrings("Fixture Echo", registry.getRegistration("echo").?.descriptor.title);
    try std.testing.expect(!actor.registrations.contains("echo"));
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var register = [_]rpc.Arg{.{ .json = .{ .string = "echo" } }};
    try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$registerCommand", &register, arena.allocator()));
    try std.testing.expectEqualStrings("Fixture Echo", registry.getRegistration("echo").?.descriptor.title);
    const commands = try actor.invoke("$getCommands", &.{}, arena.allocator());
    try std.testing.expect(commands == .json);
    try std.testing.expect(for (commands.json.array.items) |command| {
        if (command == .string and std.mem.eql(u8, command.string, "echo")) break true;
    } else false);

    var execute_args = [_]rpc.Arg{
        .{ .json = .{ .string = "echo" } },
        .{ .json = .{ .array = std.json.Array.init(arena.allocator()) } },
    };
    const reply = try actor.invoke("$executeCommand", &execute_args, arena.allocator());
    try std.testing.expect(reply == .json);
    try std.testing.expectEqualStrings("echo", reply.json.string);

    try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$unregisterCommand", &register, arena.allocator()));
    try std.testing.expect(registry.get("echo") != null);
    try std.testing.expect(!actor.registrations.contains("echo"));
}
