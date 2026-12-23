// Port of src/vs/workbench/contrib/commands/common/commands.contribution.ts.
// Native commands complete inline. Extension RPCs resume the sequence on
// completion, with an owned copy of the possibly reloaded user arguments.
const std = @import("std");
const commands = @import("../../../../platform/commands/common/commands.zig");
const registry = @import("../../../browser/commands.zig");
const notification = @import("../../../../platform/notification/common/notification.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Value = std.json.Value;

pub const run_commands = @import("../../../../platform/actions/common/actions.zig").Action2{
    .command = .{ .id = "runCommands", .title = "Run Commands" },
    .context = @constCast(&{}),
    .run_fn = run,
    .run_with_argument_fn = runWithArgument,
    .run_async_fn = runAsync,
};

fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
    try start(accessor, &.{}, null);
}

fn runWithArgument(_: *anyopaque, accessor: ServicesAccessor, argument: commands.CommandArgument) !void {
    try start(accessor, argument.jsonArguments() orelse &.{}, null);
}

fn runAsync(_: *anyopaque, accessor: ServicesAccessor, args: []const Value, completion: commands.Completion) !void {
    try start(accessor, args, completion);
}

fn start(accessor: ServicesAccessor, args: []const Value, completion: ?commands.Completion) !void {
    const notifications = try accessor.get(notification.notification_service_id);
    const list = commandList(args) orelse {
        notifications.err(.{ .text = "'runCommands' has received an argument with incorrect type. Please, review the argument passed to the command." });
        if (completion) |done| done.finish(done.context, null);
        return;
    };
    if (list.array.items.len == 0) {
        notifications.warn(.{ .text = "'runCommands' has not received commands to run. Did you forget to pass commands in the 'runCommands' argument?" });
        if (completion) |done| done.finish(done.context, null);
        return;
    }
    const service = try accessor.get(registry.commands_id);
    try Sequence.begin(service, notifications, list, completion);
}

fn commandList(args: []const Value) ?Value {
    if (args.len == 0 or args[0] != .object) return null;
    const list = args[0].object.get("commands") orelse return null;
    if (list != .array) return null;
    for (list.array.items) |item| {
        if (item == .string) continue;
        if (item != .object or (item.object.get("command") orelse return null) != .string) return null;
    }
    return list;
}

const Sequence = struct {
    arena: std.heap.ArenaAllocator,
    service: *registry.CommandRegistry,
    notifications: *notification.INotificationService,
    items: []const Value,
    index: usize = 0,
    completion: ?commands.Completion,

    fn begin(service: *registry.CommandRegistry, notifications: *notification.INotificationService, list: Value, completion: ?commands.Completion) !void {
        const self = try service.allocator.create(Sequence);
        errdefer service.allocator.destroy(self);
        self.* = .{ .arena = .init(service.allocator), .service = service, .notifications = notifications, .items = undefined, .completion = completion };
        errdefer self.arena.deinit();
        const owned = try @import("../../../services/extensions/common/rpcProtocol.zig").cloneJsonValue(self.arena.allocator(), list);
        self.items = owned.array.items;
        self.advance();
    }

    fn completed(context: *anyopaque, failure: ?anyerror) void {
        const self: *Sequence = @ptrCast(@alignCast(context));
        if (failure) |err| return self.finish(err);
        self.advance();
    }

    fn advance(self: *Sequence) void {
        while (self.index < self.items.len) {
            const item = self.items[self.index];
            self.index += 1;
            const id = if (item == .string) item.string else item.object.get("command").?.string;
            const cmd = self.service.get(id) orelse return self.finish(error.UnknownCommand);
            const args: []const Value = if (item == .object and item.object.contains("args")) blk: {
                const value = item.object.getPtr("args").?;
                break :blk if (value.* == .array) value.array.items else value[0..1];
            } else &.{};
            if (cmd.run_async) |execute| {
                execute(cmd.context, args, .{ .context = self, .finish = completed }) catch |err| self.finish(err);
                return;
            }
            cmd.executeJson(self.service.allocator, args) catch |err| return self.finish(err);
        }
        self.finish(null);
    }

    fn finish(self: *Sequence, failure: ?anyerror) void {
        const completion = self.completion;
        if (failure) |err| if (err != error.Canceled) self.notifications.err(.{ .error_message = @errorName(err) });
        self.arena.deinit();
        self.service.allocator.destroy(self);
        // Like the upstream action, command errors are reported here.
        if (completion) |done| done.finish(done.context, if (failure != null and failure.? == error.Canceled) failure else null);
    }
};
