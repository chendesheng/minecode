// Port of CommandsTableRenderer in `src/vs/workbench/services/actions/common/menusExtensionPoint.ts`.
// Terminal keybindings are shown in their platform-specific manifest form;
// the graphical KeybindingLabel and context-menu DOM are not available.
const std = @import("std");
const builtin = @import("builtin");
const features = @import("../../extensionManagement/common/extensionFeatures.zig");
const Allocator = std.mem.Allocator;
const context_keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const Completion = @import("../../../../platform/commands/common/commands.zig").Completion;
const CommandRegistry = @import("../../../browser/commands.zig").CommandRegistry;
const ExtensionDescription = @import("../../extensions/common/extensionHostManager.zig").ExtensionDescription;

const Command = struct {
    id: []const u8,
    title: []const u8 = "",
    keys: std.ArrayList([]const u8) = .empty,
    menus: std.ArrayList([]const u8) = .empty,
};
fn commandFor(commands: *std.ArrayList(Command), allocator: Allocator, id: []const u8) !*Command {
    for (commands.items) |*command| if (std.mem.eql(u8, command.id, id)) return command;
    try commands.append(allocator, .{ .id = id });
    return &commands.items[commands.items.len - 1];
}
fn addUnique(list: *std.ArrayList([]const u8), allocator: Allocator, value: []const u8) !void {
    for (list.items) |entry| if (std.mem.eql(u8, entry, value)) return;
    try list.append(allocator, value);
}
fn shouldRender(manifest: std.json.Value) bool {
    return features.contribution(manifest, "commands") != .null;
}
fn keybinding(allocator: Allocator, commands: *std.ArrayList(Command), raw: std.json.Value) !void {
    const id = features.asString(features.property(raw, "command"));
    const platform_key = switch (builtin.os.tag) {
        .macos => "mac",
        .windows => "win",
        else => "linux",
    };
    const specific = features.asString(features.property(raw, platform_key));
    const key = if (specific.len > 0) specific else features.asString(features.property(raw, "key"));
    if (id.len == 0 or key.len == 0) return;
    const command = try commandFor(commands, allocator, id);
    try addUnique(&command.keys, allocator, key);
}
fn render(allocator: Allocator, manifest: std.json.Value) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var commands: std.ArrayList(Command) = .empty;
    const menus = features.contribution(manifest, "menus");
    for (features.items(features.contribution(manifest, "commands"))) |raw| {
        const id = features.asString(features.property(raw, "command"));
        if (id.len == 0) continue;
        const command = try commandFor(&commands, scratch, id);
        command.title = features.asString(features.property(raw, "title"));
        var explicit = false;
        for (features.items(features.property(menus, "commandPalette"))) |entry| if (std.mem.eql(u8, features.asString(features.property(entry, "command")), id)) {
            explicit = true;
            break;
        };
        if (!explicit) try addUnique(&command.menus, scratch, "commandPalette");
    }
    if (menus == .object) {
        var contexts = menus.object.iterator();
        while (contexts.next()) |context| for (features.items(context.value_ptr.*)) |entry| {
            if (std.mem.eql(u8, features.asString(features.property(entry, "when")), "false")) continue;
            const id = features.asString(features.property(entry, "command"));
            if (id.len == 0) continue;
            const command = try commandFor(&commands, scratch, id);
            try addUnique(&command.menus, scratch, context.key_ptr.*);
        };
    }
    const keys = features.contribution(manifest, "keybindings");
    if (keys == .array) {
        for (keys.array.items) |raw| try keybinding(scratch, &commands, raw);
    } else if (keys == .object) try keybinding(scratch, &commands, keys);
    var table: features.Table = .{ .allocator = scratch, .headers = &.{ "ID", "Title", "Keyboard Shortcuts", "Menu Contexts" } };
    for (commands.items) |command| try table.append(&.{ command.id, command.title, try std.mem.join(scratch, ", ", command.keys.items), try std.mem.join(scratch, ", ", command.menus.items) });
    table.sort();
    return table.markdown(allocator);
}

pub const commands_feature: features.Descriptor = .{ .id = "commands", .label = "Commands", .should_render = shouldRender, .render = render };

const PaletteCondition = struct { valid: bool = true, when: ?*const context_keys.Expr = null };

fn paletteCondition(a: Allocator, points: std.json.ObjectMap, id: []const u8) !PaletteCondition {
    const menus = points.get("menus") orelse return .{};
    if (menus != .object) return .{};
    const palette = menus.object.get("commandPalette") orelse return .{};
    if (palette != .array) return .{};
    var expressions: std.ArrayList(*const context_keys.Expr) = .empty;
    var found = false;
    for (palette.array.items) |entry| {
        if (entry != .object) continue;
        const command = entry.object.get("command") orelse continue;
        if (command != .string or !std.mem.eql(u8, command.string, id)) continue;
        found = true;
        const when = entry.object.get("when") orelse return .{};
        if (when != .string) continue;
        var parser = context_keys.Parser.init(a, .{});
        defer parser.deinit();
        const expression = parser.parse(try a.dupe(u8, when.string)) catch null;
        if (expression) |valid| try expressions.append(a, valid);
    }
    if (!found) return .{};
    if (expressions.items.len == 0) return .{ .valid = false };
    if (expressions.items.len == 1) return .{ .when = expressions.items[0] };
    const combined = try a.create(context_keys.Expr);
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
    var context = context_keys.ContextKeyService.init(a);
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

/// Port of the commands extension point: manifests contribute action metadata
/// independently of executable registration in MainThreadCommands. The
/// terminal CommandRegistry needs a callable entry, so the narrow host
/// callback performs upstream's activation-before-execution step.
pub const CommandsExtensionPoint = struct {
    allocator: Allocator,
    registry: *CommandRegistry,
    host: Host,
    declarations: std.StringHashMapUnmanaged(*Binding) = .empty,

    pub const Host = struct {
        context: *anyopaque,
        execute: *const fn (*anyopaque, []const u8, []const std.json.Value) anyerror!void,
        execute_async: ?*const fn (*anyopaque, []const u8, []const std.json.Value, Completion) anyerror!void = null,
    };

    const Binding = struct {
        host: Host,
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        extension_id: []const u8,
        version: []const u8,

        fn run(context: *anyopaque) !void {
            const self: *Binding = @ptrCast(@alignCast(context));
            try self.host.execute(self.host.context, self.id, &.{});
        }

        fn runAsync(context: *anyopaque, args: []const std.json.Value, completion: Completion) !void {
            const self: *Binding = @ptrCast(@alignCast(context));
            try self.host.execute_async.?(self.host.context, self.id, args, completion);
        }

        fn runWithArgument(context: *anyopaque, argument: @import("../../../../platform/commands/common/commands.zig").CommandArgument) !void {
            const self: *Binding = @ptrCast(@alignCast(context));
            const value = argument.as(std.json.Value) orelse return error.InvalidArgument;
            if (value.* != .array) return error.InvalidArgument;
            try self.host.execute(self.host.context, self.id, value.array.items);
        }
    };

    const Declaration = struct {
        extension_id: []const u8,
        version: []const u8,
        points: std.json.ObjectMap,
        item: std.json.Value,
    };

    pub fn init(a: Allocator, registry: *CommandRegistry, host: Host) CommandsExtensionPoint {
        return .{ .allocator = a, .registry = registry, .host = host };
    }

    pub fn deinit(self: *CommandsExtensionPoint) void {
        var iterator = self.declarations.valueIterator();
        while (iterator.next()) |binding| self.dispose(binding.*);
        self.declarations.deinit(self.allocator);
    }

    fn dispose(self: *CommandsExtensionPoint, binding: *Binding) void {
        if (self.registry.get(binding.id)) |command| if (command.context == @as(*anyopaque, binding)) {
            self.registry.unregister(binding.id);
        };
        binding.arena.deinit();
        self.allocator.destroy(binding);
    }

    pub fn reconcile(self: *CommandsExtensionPoint, extensions: []const ExtensionDescription) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var desired: std.StringArrayHashMapUnmanaged(Declaration) = .empty;
        for (extensions) |extension| {
            const points = features.property(extension.manifest, "contributes");
            if (points != .object) continue;
            const version = features.asString(features.property(extension.manifest, "version"));
            for (features.items(features.property(points, "commands"))) |item| {
                const id = features.asString(features.property(item, "command"));
                if (id.len == 0 or declaredText(features.property(item, "title")) == null) continue;
                if (desired.contains(id)) continue;
                try desired.put(a, id, .{ .extension_id = extension.identifier, .version = version, .points = points.object, .item = item });
            }
        }
        var removed: std.ArrayList([]const u8) = .empty;
        var iterator = self.declarations.iterator();
        while (iterator.next()) |entry| {
            const binding = entry.value_ptr.*;
            const next = desired.get(binding.id);
            if (next == null or !std.mem.eql(u8, next.?.extension_id, binding.extension_id) or !std.mem.eql(u8, next.?.version, binding.version)) try removed.append(a, binding.id);
        }
        for (removed.items) |id| self.dispose(self.declarations.fetchRemove(id).?.value);
        for (desired.keys(), desired.values()) |id, declaration| {
            if (self.declarations.contains(id) or self.registry.get(id) != null) continue;
            try self.register(id, declaration);
        }
    }

    fn register(self: *CommandsExtensionPoint, id: []const u8, declaration: Declaration) !void {
        const binding = try self.allocator.create(Binding);
        errdefer self.allocator.destroy(binding);
        binding.* = .{ .host = self.host, .arena = .init(self.allocator), .id = undefined, .extension_id = undefined, .version = undefined };
        errdefer binding.arena.deinit();
        const a = binding.arena.allocator();
        binding.id = try a.dupe(u8, id);
        binding.extension_id = try a.dupe(u8, declaration.extension_id);
        binding.version = try a.dupe(u8, declaration.version);
        var enablement: ?*const context_keys.Expr = null;
        const raw_enablement = features.property(declaration.item, "enablement");
        var valid = true;
        if (raw_enablement == .string) {
            var parser = context_keys.Parser.init(a, .{});
            defer parser.deinit();
            enablement = parser.parse(try a.dupe(u8, raw_enablement.string)) catch null;
            valid = enablement != null;
        }
        const title = try a.dupe(u8, declaredText(features.property(declaration.item, "title")).?);
        const category = try a.dupe(u8, declaredText(features.property(declaration.item, "category")) orelse "");
        const palette = try paletteCondition(a, declaration.points, id);
        try self.declarations.ensureUnusedCapacity(self.allocator, 1);
        try self.registry.registerCommand(.{ .id = binding.id, .context = binding, .run = Binding.run, .run_with_argument = Binding.runWithArgument, .run_async = if (binding.host.execute_async != null) Binding.runAsync else null }, .{
            .id = binding.id,
            .title = title,
            .category = category,
            .precondition = enablement,
        }, .{ .show_in_palette = valid and palette.valid });
        errdefer self.registry.unregister(binding.id);
        if (palette.when) |when| {
            if (self.registry.registrations.getPtr(binding.id)) |registration| {
                if (registration.palette_registration) |tracked| {
                    if (tracked.menuItemPtr()) |menu| {
                        menu.when = when;
                        self.registry.menus.on_did_change.fire(.{ .menu = actions.menu_ids.CommandPalette }) catch {};
                    }
                }
            }
        }
        self.declarations.putAssumeCapacityNoClobber(binding.id, binding);
    }
};

fn declaredText(value: std.json.Value) ?[]const u8 {
    if (value == .string) return value.string;
    const localized = features.property(value, "value");
    return if (localized == .string) localized.string else null;
}
