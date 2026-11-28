// Port of `src/vs/workbench/api/browser/mainThreadCommands.ts`.
//
// Terminal adaptation: extension commands are registered with the host's
// `ExtHostCommands` actor already; this actor tracks the registered ids for
// activation, reports them from `$getCommands`, fires `onCommand:` activation
// and forwards `$executeCommand` to the terminal command dispatcher. Reviving
// marshalled arguments is a no-op in the terminal JSON path.
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const manager = @import("../../services/extensions/common/extensionHostManager.zig");

const actions = @import("../../../platform/actions/common/actions.zig");
const keys = @import("../../../platform/contextkey/common/contextkey.zig");
const CommandRegistry = @import("../../browser/commands.zig").CommandRegistry;

const ContributedCommand = struct {
    host: *manager.HostManager,
    id: []const u8,
    arena: std.heap.ArenaAllocator,
    enablement: ?*const keys.Expr = null,

    fn run(context: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        try self.host.executeContributedCommand(self.id, &.{});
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
        var iterator = self.registrations.iterator();
        while (iterator.next()) |entry| {
            self.disposeCommand(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.registrations.deinit();
    }

    fn disposeCommand(self: *MainThreadCommands, value: ?*ContributedCommand) void {
        const cmd = value orelse return;
        if (self.registry.get(cmd.id)) |info| {
            if (info.context == @as(*anyopaque, @ptrCast(cmd))) self.registry.unregister(cmd.id);
        }
        cmd.arena.deinit();
        self.allocator.destroy(cmd);
    }

    fn registerContributed(self: *MainThreadCommands, id: []const u8) !?*ContributedCommand {
        if (self.registry.get(id) != null) return null;
        for (self.extensions) |extension| {
            const points = extension.manifest.object.get("contributes") orelse continue;
            if (points != .object) continue;
            const commands = points.object.get("commands") orelse continue;
            if (commands != .array) continue;
            for (commands.array.items) |item| {
                if (item != .object) continue;
                const command = item.object.get("command") orelse continue;
                if (command != .string or !std.mem.eql(u8, command.string, id)) continue;
                const title = item.object.get("title") orelse continue;
                if (title != .string) continue;
                const binding = try self.allocator.create(ContributedCommand);
                errdefer self.allocator.destroy(binding);
                binding.* = .{ .host = self.host, .id = id, .arena = .init(self.allocator) };
                errdefer binding.arena.deinit();
                var valid = true;
                if (item.object.get("enablement")) |rule| {
                    if (rule == .string) {
                        var parser = keys.Parser.init(binding.arena.allocator(), .{});
                        defer parser.deinit();
                        binding.enablement = try parser.parse(try binding.arena.allocator().dupe(u8, rule.string));
                        valid = binding.enablement != null;
                    }
                }
                const category = item.object.get("category");
                const a = binding.arena.allocator();
                const palette = try paletteCondition(a, points.object, id);
                errdefer self.registry.unregister(id);
                try self.registry.registerCommand(.{ .id = id, .context = binding, .run = ContributedCommand.run, .run_with_argument = ContributedCommand.runWithArgument }, .{
                    .id = id,
                    .title = try a.dupe(u8, title.string),
                    .category = if (category != null and category.? == .string) try a.dupe(u8, category.?.string) else "",
                    .precondition = binding.enablement,
                }, .{ .show_in_palette = valid and palette.valid });
                // The command palette consumes the same context-key
                // expressions as other menu registrations. Conditional rows
                // remain registered and become visible on context changes.
                if (palette.when) |when| {
                    if (self.registry.menus.getMenuItemPtr(actions.menu_ids.CommandPalette, id)) |menu| {
                        menu.when = when;
                        if (self.registry.registrations.getPtr(id)) |registration| {
                            if (registration.palette_registration) |*tracked| tracked.when = when;
                        }
                        self.registry.menus.on_did_change.fire(.{ .menu = actions.menu_ids.CommandPalette }) catch {};
                    }
                }
                return binding;
            }
        }
        // Commands registered at runtime (including converted CodeLens
        // commands) are executable even without a manifest palette entry.
        const binding = try self.allocator.create(ContributedCommand);
        errdefer self.allocator.destroy(binding);
        binding.* = .{ .host = self.host, .id = id, .arena = .init(self.allocator) };
        errdefer binding.arena.deinit();
        try self.registry.registerCommand(.{ .id = id, .context = binding, .run = ContributedCommand.run, .run_with_argument = ContributedCommand.runWithArgument }, .{ .id = id, .title = id }, .{ .show_in_palette = false });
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
                self.registrations.putAssumeCapacity(owned, try self.registerContributed(owned));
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
            const command_args = if (args.len > 1 and args[1] == .json) args[1].json else std.json.Value{ .array = std.json.Array.init(arena) };
            const result = self.command_host.execute(self.command_host.context, id, command_args, arena) catch return error.RequestFailed;
            if (result) |value| return .{ .json = value };
            return .empty;
        }
        if (std.mem.eql(u8, method, "$getCommands")) {
            var list = std.json.Array.init(arena);
            for (self.registry.platform.commands.items) |command| {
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
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var register = [_]rpc.Arg{.{ .json = .{ .string = "echo" } }};
    try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$registerCommand", &register, arena.allocator()));
    try std.testing.expectEqualStrings("Fixture Echo", registry.getRegistration("echo").?.descriptor.title);
    const commands = try actor.invoke("$getCommands", &.{}, arena.allocator());
    try std.testing.expect(commands == .json);
    try std.testing.expectEqual(@as(usize, 1), commands.json.array.items.len);

    var execute_args = [_]rpc.Arg{
        .{ .json = .{ .string = "echo" } },
        .{ .json = .{ .array = std.json.Array.init(arena.allocator()) } },
    };
    const reply = try actor.invoke("$executeCommand", &execute_args, arena.allocator());
    try std.testing.expect(reply == .json);
    try std.testing.expectEqualStrings("echo", reply.json.string);

    try std.testing.expectEqual(rpc.HandlerReply.empty, try actor.invoke("$unregisterCommand", &register, arena.allocator()));
    try std.testing.expect(registry.get("echo") == null);
}

const PaletteCondition = struct { valid: bool = true, when: ?*const keys.Expr = null };

fn paletteCondition(a: Allocator, points: std.json.ObjectMap, id: []const u8) !PaletteCondition {
    const menus = points.get("menus") orelse return .{};
    if (menus != .object) return .{};
    const palette = menus.object.get("commandPalette") orelse return .{};
    if (palette != .array) return .{};
    var expressions: std.ArrayList(*const keys.Expr) = .empty;
    var found = false;
    for (palette.array.items) |entry| {
        if (entry != .object) continue;
        const command = entry.object.get("command") orelse continue;
        if (command != .string or !std.mem.eql(u8, command.string, id)) continue;
        found = true;
        const when = entry.object.get("when") orelse return .{};
        if (when != .string) continue;
        var parser = keys.Parser.init(a, .{});
        defer parser.deinit();
        const expression = parser.parse(try a.dupe(u8, when.string)) catch null;
        if (expression) |valid| try expressions.append(a, valid);
    }
    if (!found) return .{};
    if (expressions.items.len == 0) return .{ .valid = false };
    if (expressions.items.len == 1) return .{ .when = expressions.items[0] };
    const combined = try a.create(keys.Expr);
    combined.* = .{ .Or = try expressions.toOwnedSlice(a) };
    return .{ .when = combined };
}

test "MainThreadCommands: command palette conditions evaluate and multiple clauses are alternatives" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const points = try std.json.parseFromSliceLeaky(std.json.Value, scratch, "{\"menus\":{\"commandPalette\":[{\"command\":\"fixture\",\"when\":\"shellExecutionSupported && !virtualWorkspace\"},{\"command\":\"fixture\",\"when\":\"fixtureOverride\"}]}}", .{});
    const condition = try paletteCondition(scratch, points.object, "fixture");
    try std.testing.expect(condition.valid and condition.when != null);
    var context = keys.ContextKeyService.init(a);
    defer context.deinit();
    const service = context.interface();
    const shell = try service.createKey("shellExecutionSupported", .{ .boolean = false });
    defer shell.dispose();
    const override = try service.createKey("fixtureOverride", .{ .boolean = false });
    defer override.dispose();
    try std.testing.expect(!service.contextMatchesRules(condition.when));
    shell.set(.{ .boolean = true });
    try std.testing.expect(service.contextMatchesRules(condition.when));
    shell.set(.{ .boolean = false });
    override.set(.{ .boolean = true });
    try std.testing.expect(service.contextMatchesRules(condition.when));
}
