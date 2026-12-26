// Port of the portable registry subset of
// `src/vs/platform/commands/common/commands.ts`.
//
// Upstream separates registration (`CommandsRegistry`) from the service
// wrapper (`ICommandService`) and carries aliases, accessor-based injection
// and disposable registrations. The TUI has no service container, so a
// command is a value with an explicit context pointer and run callback, and
// registration lasts for the lifetime of the registry.

const std = @import("std");
const Allocator = std.mem.Allocator;
const LinkedList = @import("../../../base/common/linkedList.zig").LinkedList;

/// Typed payload for the built-in editor `"type"` and `"default:type"` commands
/// (upstream `CoreEditingCommands.Type` in `editor/browser/coreCommands.ts`).
pub const TypeCommandArgs = struct {
    text: []const u8,
};

/// A synchronously borrowed command argument, corresponding to the upstream
/// variadic JS command arguments. The terminal passes a typed object without
/// JSON serialization; handlers validate its type before reading it.
pub const CommandArgument = struct {
    type_name: []const u8,
    value: *const anyopaque,

    pub fn from(comptime T: type, value: *const T) CommandArgument {
        return .{ .type_name = @typeName(T), .value = @ptrCast(value) };
    }

    /// Both the extension RPC array and native argument slice are
    /// borrowed for the synchronous command invocation.
    pub fn jsonArguments(self: CommandArgument) ?[]const std.json.Value {
        if (self.as([]const std.json.Value)) |args| return args.*;
        const value = self.as(std.json.Value) orelse return null;
        return if (value.* == .array) value.array.items else null;
    }

    pub fn as(self: CommandArgument, comptime T: type) ?*const T {
        if (!std.mem.eql(u8, self.type_name, @typeName(T))) return null;
        return @ptrCast(@alignCast(self.value));
    }
};

/// An asynchronous handler takes ownership of completion on success. It
/// must complete once, including on cancellation. Arguments are borrowed
/// only until the handler returns.
pub const Completion = struct {
    context: *anyopaque,
    finish: *const fn (*anyopaque, ?anyerror) void,
};

pub const Command = struct {
    run_async: ?*const fn (*anyopaque, []const std.json.Value, Completion) anyerror!void = null,
    id: []const u8,
    context: *anyopaque,
    run: *const fn (context: *anyopaque) anyerror!void,
    run_with_argument: ?*const fn (context: *anyopaque, argument: CommandArgument) anyerror!void = null,

    pub fn execute(self: Command) !void {
        return self.run(self.context);
    }

    /// Keep the same argument vector as the extension-host command bridge.
    pub fn executeJson(self: Command, allocator: Allocator, values: []const std.json.Value) !void {
        if (values.len == 0) return self.execute();
        var args = std.json.Value{ .array = std.json.Array.init(allocator) };
        defer args.array.deinit();
        try args.array.appendSlice(values);
        try self.executeWithArgument(.from(std.json.Value, &args));
    }

    pub fn executeWithArgument(self: Command, argument: CommandArgument) !void {
        if (self.run_with_argument) |handler| return handler(self.context, argument);
        return self.execute();
    }
};

pub const CommandRegistry = struct {
    const HandlerNode = struct {
        id: []const u8,
        command: Command,
        next: ?*HandlerNode = null,
    };

    /// Disposable handle returned by `registerStacked`. Disposing removes only
    /// this handler from the command's LIFO stack and restores any previous
    /// handler underneath.
    pub const Registration = struct {
        registry: *CommandRegistry,
        node: ?*HandlerNode = null,

        pub fn dispose(self: *Registration) void {
            const node = self.node orelse return;
            self.node = null;
            self.registry.unregisterStacked(node);
        }
    };

    allocator: Allocator,
    by_id: std.StringHashMapUnmanaged(*LinkedList(Command).Node) = .empty,
    order: LinkedList(Command) = .empty,
    stacks: std.StringHashMapUnmanaged(*HandlerNode) = .empty,

    pub fn init(allocator: Allocator) CommandRegistry {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CommandRegistry) void {
        var stack_iter = self.stacks.valueIterator();
        while (stack_iter.next()) |head_ptr| {
            var current: ?*HandlerNode = head_ptr.*;
            while (current) |node| {
                const next = node.next;
                self.allocator.destroy(node);
                current = next;
            }
        }
        self.stacks.deinit(self.allocator);
        self.by_id.deinit(self.allocator);
        self.order.deinit(self.allocator);
    }

    pub fn count(self: *const CommandRegistry) usize {
        return self.order.size();
    }

    pub fn iterator(self: *const CommandRegistry) LinkedList(Command).Iterator {
        return self.order.iterator();
    }

    pub fn register(self: *CommandRegistry, command: Command) !void {
        if (self.by_id.getEntry(command.id)) |existing| {
            existing.key_ptr.* = command.id;
            existing.value_ptr.*.element = command;
            if (self.stacks.getPtr(command.id)) |head_ptr| {
                head_ptr.*.command = command;
            }
            return;
        }
        try self.by_id.ensureUnusedCapacity(self.allocator, 1);
        const node = try self.order.push(self.allocator, command);
        self.by_id.putAssumeCapacityNoClobber(command.id, node);
    }

    /// True when at least one stacked override sits on top of the base handler
    /// for `id` (for example a modal extension overriding `"type"`).
    pub fn hasStackedOverride(self: *const CommandRegistry, id: []const u8) bool {
        const head = self.stacks.get(id) orelse return false;
        return head.next != null;
    }

    /// Upstream `CommandsRegistry.registerCommand` LIFO stacking: pushes a new
    /// handler on top of any existing handler for `command.id`. Disposing the
    /// returned registration restores the previous handler underneath.
    pub fn registerStacked(self: *CommandRegistry, command: Command) !Registration {
        const new_node = try self.allocator.create(HandlerNode);
        errdefer self.allocator.destroy(new_node);
        new_node.* = .{ .id = command.id, .command = command };

        if (self.stacks.getEntry(command.id)) |entry| {
            new_node.next = entry.value_ptr.*;
            entry.key_ptr.* = new_node.id;
            entry.value_ptr.* = new_node;
            if (self.by_id.getEntry(command.id)) |order_entry| {
                order_entry.key_ptr.* = new_node.id;
                order_entry.value_ptr.*.element = command;
            }
            return .{ .registry = self, .node = new_node };
        }

        if (self.by_id.getEntry(command.id)) |order_entry| {
            const base_node = try self.allocator.create(HandlerNode);
            errdefer self.allocator.destroy(base_node);
            base_node.* = .{ .id = order_entry.value_ptr.*.element.id, .command = order_entry.value_ptr.*.element };
            new_node.next = base_node;
            try self.stacks.put(self.allocator, new_node.id, new_node);
            order_entry.key_ptr.* = new_node.id;
            order_entry.value_ptr.*.element = command;
            return .{ .registry = self, .node = new_node };
        }

        try self.by_id.ensureUnusedCapacity(self.allocator, 1);
        try self.stacks.ensureUnusedCapacity(self.allocator, 1);
        const order_node = try self.order.push(self.allocator, command);
        self.by_id.putAssumeCapacityNoClobber(new_node.id, order_node);
        self.stacks.putAssumeCapacityNoClobber(new_node.id, new_node);
        return .{ .registry = self, .node = new_node };
    }

    fn unregisterStacked(self: *CommandRegistry, target: *HandlerNode) void {
        const id = target.id;
        const entry = self.stacks.getEntry(id) orelse {
            self.allocator.destroy(target);
            return;
        };
        if (entry.value_ptr.* == target) {
            const next = target.next;
            if (next) |promoted| {
                entry.key_ptr.* = promoted.id;
                entry.value_ptr.* = promoted;
                if (self.by_id.getEntry(id)) |order_entry| {
                    order_entry.key_ptr.* = promoted.id;
                    order_entry.value_ptr.*.element = promoted.command;
                }
            } else {
                _ = self.stacks.remove(id);
                if (self.by_id.fetchRemove(id)) |removed| {
                    self.order.remove(self.allocator, removed.value);
                }
            }
            self.allocator.destroy(target);
            return;
        }
        var prev = entry.value_ptr.*;
        while (prev.next) |curr| {
            if (curr == target) {
                prev.next = curr.next;
                self.allocator.destroy(target);
                return;
            }
            prev = curr;
        }
        self.allocator.destroy(target);
    }

    /// Upstream CommandsRegistry.registerCommandAlias. Static Zig command
    /// IDs bind a forwarding callback at compile time, avoiding a separate
    /// alias heap object or a copied target handler.
    pub fn registerCommandAlias(self: *CommandRegistry, comptime alias: []const u8, comptime target: []const u8) !void {
        try self.register(.{
            .id = alias,
            .context = self,
            .run = struct {
                fn run(context: *anyopaque) !void {
                    const registry: *CommandRegistry = @ptrCast(@alignCast(context));
                    _ = try registry.execute(target);
                }
            }.run,
            .run_with_argument = struct {
                fn run(context: *anyopaque, argument: CommandArgument) !void {
                    const registry: *CommandRegistry = @ptrCast(@alignCast(context));
                    _ = try registry.executeWithArgument(target, argument);
                }
            }.run,
        });
    }

    pub fn get(self: *const CommandRegistry, id: []const u8) ?Command {
        const node = self.by_id.get(id) orelse return null;
        return node.element;
    }

    /// Removes a command registration. Used by built-in extension disposal;
    /// command ids are unique, so a single match is removed in O(1).
    pub fn unregister(self: *CommandRegistry, id: []const u8) void {
        if (self.stacks.fetchRemove(id)) |removed_stack| {
            var current: ?*HandlerNode = removed_stack.value;
            while (current) |node| {
                const next = node.next;
                self.allocator.destroy(node);
                current = next;
            }
        }
        const removed = self.by_id.fetchRemove(id) orelse return;
        self.order.remove(self.allocator, removed.value);
    }

    /// Runs the command with `id`; returns false when it is not registered.
    pub fn execute(self: *const CommandRegistry, id: []const u8) !bool {
        const command = self.get(id) orelse return false;
        try command.execute();
        return true;
    }
    pub fn executeWithArgument(self: *const CommandRegistry, id: []const u8, argument: CommandArgument) !bool {
        const command = self.get(id) orelse return false;
        try command.executeWithArgument(argument);
        return true;
    }
};

test "commands: register, replace and execute" {
    const State = struct {
        hits: usize = 0,
        fn run(context: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.hits += 1;
        }
    };

    var state = State{};
    var registry = CommandRegistry.init(std.testing.allocator);
    defer registry.deinit();

    try registry.register(.{ .id = "test.run", .context = &state, .run = State.run });
    try std.testing.expect(try registry.execute("test.run"));
    try std.testing.expectEqual(@as(usize, 1), state.hits);

    // Registering the same id replaces the handler instead of duplicating it.
    try registry.register(.{ .id = "test.run", .context = &state, .run = State.run });
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expect(try registry.execute("test.run"));
    try std.testing.expectEqual(@as(usize, 2), state.hits);

    try std.testing.expect(!try registry.execute("test.missing"));
}

test "commands: JSON arguments borrow the native slice or RPC array" {
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "[3,false]", .{});
    defer parsed.deinit();
    const items: []const std.json.Value = parsed.value.array.items;
    const native = CommandArgument.from([]const std.json.Value, &items);
    const rpc_args = CommandArgument.from(std.json.Value, &parsed.value);
    try std.testing.expectEqual(items.ptr, native.jsonArguments().?.ptr);
    try std.testing.expectEqual(items.ptr, rpc_args.jsonArguments().?.ptr);
    try std.testing.expectEqual(items.len, rpc_args.jsonArguments().?.len);
    try std.testing.expect(CommandArgument.from(std.json.Value, &items[0]).jsonArguments() == null);
}

test "commands: forwards borrowed typed argument to registered handler" {
    const State = struct {
        result: u32 = 0,
        fn run(_: *anyopaque) !void {}
        fn runWithArgument(context: *anyopaque, argument: CommandArgument) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.result = (argument.as(u32) orelse return error.InvalidArgument).*;
        }
    };
    var state: State = .{};
    var registry = CommandRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.register(.{ .id = "test.context", .context = &state, .run = State.run, .run_with_argument = State.runWithArgument });
    const value: u32 = 42;
    try std.testing.expect(try registry.executeWithArgument("test.context", .from(u32, &value)));
    try std.testing.expectEqual(value, state.result);
    try registry.registerCommandAlias("test.alias", "test.context");
    const other_value: u32 = 7;
    try std.testing.expect(try registry.executeWithArgument("test.alias", .from(u32, &other_value)));
    try std.testing.expectEqual(other_value, state.result);
    try std.testing.expect(try registry.execute("test.alias"));
    const wrong: u8 = 1;
    try std.testing.expectError(error.InvalidArgument, registry.executeWithArgument("test.context", .from(u8, &wrong)));
}

test "commands: replacement and unregister preserve insertion order" {
    const State = struct {
        value: usize = 0,
        fn run(context: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.value += 1;
        }
    };
    var first = State{};
    var second = State{};
    var registry = CommandRegistry.init(std.testing.allocator);
    defer registry.deinit();

    try registry.register(.{ .id = "cmd.a", .context = &first, .run = State.run });
    try registry.register(.{ .id = "cmd.b", .context = &first, .run = State.run });
    try registry.register(.{ .id = "cmd.c", .context = &first, .run = State.run });

    // Replacing cmd.b updates the handler without changing insertion order.
    try registry.register(.{ .id = "cmd.b", .context = &second, .run = State.run });
    try std.testing.expectEqual(@as(usize, 3), registry.count());
    try std.testing.expect(try registry.execute("cmd.b"));
    try std.testing.expectEqual(@as(usize, 0), first.value);
    try std.testing.expectEqual(@as(usize, 1), second.value);

    // Unregistering cmd.b preserves [cmd.a, cmd.c].
    registry.unregister("cmd.b");
    try std.testing.expectEqual(@as(usize, 2), registry.count());
    try std.testing.expect(registry.get("cmd.b") == null);
    var iter = registry.iterator();
    try std.testing.expectEqualStrings("cmd.a", iter.next().?.id);
    try std.testing.expectEqualStrings("cmd.c", iter.next().?.id);
    try std.testing.expect(iter.next() == null);
}

test "commands: LIFO stacked handlers support out-of-order disposal and fallback" {
    const State = struct {
        calls: std.ArrayList([]const u8) = .empty,
        allocator: std.mem.Allocator,
    };
    const Base = struct {
        fn run(ctx: *anyopaque) !void {
            const s: *State = @ptrCast(@alignCast(ctx));
            try s.calls.append(s.allocator, "base");
        }
    };
    const First = struct {
        fn run(ctx: *anyopaque) !void {
            const s: *State = @ptrCast(@alignCast(ctx));
            try s.calls.append(s.allocator, "first");
        }
    };
    const Second = struct {
        fn run(ctx: *anyopaque) !void {
            const s: *State = @ptrCast(@alignCast(ctx));
            try s.calls.append(s.allocator, "second");
        }
    };

    var state = State{ .allocator = std.testing.allocator };
    defer state.calls.deinit(std.testing.allocator);
    var registry = CommandRegistry.init(std.testing.allocator);
    defer registry.deinit();

    try registry.register(.{ .id = "type", .context = &state, .run = Base.run });
    try std.testing.expect(!registry.hasStackedOverride("type"));

    var h1 = try registry.registerStacked(.{ .id = "type", .context = &state, .run = First.run });
    try std.testing.expect(registry.hasStackedOverride("type"));
    try std.testing.expect(try registry.execute("type"));
    try std.testing.expectEqualStrings("first", state.calls.items[0]);

    var h2 = try registry.registerStacked(.{ .id = "type", .context = &state, .run = Second.run });
    try std.testing.expect(try registry.execute("type"));
    try std.testing.expectEqualStrings("second", state.calls.items[1]);

    // Disposing the earlier override out-of-order keeps the top override active.
    h1.dispose();
    try std.testing.expect(registry.hasStackedOverride("type"));
    try std.testing.expect(try registry.execute("type"));
    try std.testing.expectEqualStrings("second", state.calls.items[2]);

    // Disposing the top override restores the original base handler.
    h2.dispose();
    try std.testing.expect(!registry.hasStackedOverride("type"));
    try std.testing.expect(try registry.execute("type"));
    try std.testing.expectEqualStrings("base", state.calls.items[3]);
}
