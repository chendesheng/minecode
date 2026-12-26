// Port of `src/vs/platform/keybinding/common/keybindingsRegistry.ts`.
//
// Terminal adaptations:
// - There is no platform `Registry` extension point or global singleton; the
//   terminal owns one `KeybindingsRegistry` instance. Command+keybinding rules
//   can register into an explicit `CommandRegistry`.
// - Disposables become `Registration.dispose`, removing every item/rule with
//   the registration's group id.
// - Decoded keybindings are owned by the registry items (`IKeybindingItem.deinit`).
const std = @import("std");
const support_sort = @import("../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const key_codes = @import("../../../base/common/keyCodes.zig");
const key_bindings = @import("../../../base/common/keybindings.zig");
const LinkedList = @import("../../../base/common/linkedList.zig").LinkedList;
const platform = @import("../../../base/common/platform.zig");
const contextkey = @import("../../contextkey/common/contextkey.zig");
const commands = @import("../../commands/common/commands.zig");

const Keybinding = key_bindings.Keybinding;
const KeybindingAlias = @import("keybindingResolver.zig").KeybindingAlias;

pub const KeybindingWeight = enum(i64) {
    EditorCore = 0,
    EditorContrib = 100,
    WorkbenchContrib = 200,
    SessionsContrib = 250,
    BuiltinExtension = 300,
    ExternalExtension = 400,
};

pub const PlatformBinding = struct {
    primary: u32,
    secondary: ?[]const u32 = null,
};

pub const IKeybindings = struct {
    primary: ?u32 = null,
    secondary: ?[]const u32 = null,
    win: ?PlatformBinding = null,
    linux: ?PlatformBinding = null,
    mac: ?PlatformBinding = null,
};

pub const IKeybindingRule = struct {
    /// Owning command id. Action2 and editor-command registration fill this
    /// from the command, so declarations placed next to a command may omit it.
    id: []const u8 = "",
    weight: i64,
    args: ?*const std.json.Value = null,
    when: ?*const contextkey.Expr = null,
    bindings: IKeybindings = .{},
};

pub const IKeybindingItem = struct {
    keybinding: ?Keybinding,
    command: ?[]const u8,
    commandArgs: ?*const std.json.Value,
    when: ?*const contextkey.Expr,
    weight1: i64,
    weight2: i64,
    extensionId: ?[]const u8 = null,
    isBuiltinExtension: bool = false,
    owned_chords: bool = true,

    pub fn deinit(self: *IKeybindingItem, allocator: Allocator) void {
        if (self.owned_chords) {
            if (self.keybinding) |keybinding| key_bindings.freeChords(allocator, keybinding);
        }
        self.keybinding = null;
    }
};

pub const IExtensionKeybindingRule = struct {
    keybinding: ?Keybinding,
    id: []const u8,
    args: ?*const std.json.Value = null,
    weight: i64,
    when: ?*const contextkey.Expr = null,
    extension_id: ?[]const u8 = null,
    is_builtin_extension: bool = false,
};

pub const Registration = struct {
    registry: *KeybindingsRegistry,
    rule_node: ?*RuleList.Node = null,

    pub fn dispose(self: *Registration) void {
        const node = self.rule_node orelse return;
        self.rule_node = null;
        self.registry.unregisterRuleNode(node);
    }
};

const ItemEntry = struct {
    item: *IKeybindingItem,
    next_in_rule: ?*ItemList.Node = null,
};
const ItemList = LinkedList(ItemEntry);

const RuleEntry = struct {
    rule: IKeybindingRule,
    first_item: ?*ItemList.Node = null,
};
const RuleList = LinkedList(RuleEntry);

pub const KeybindingsRegistry = struct {
    allocator: Allocator,
    target_os: platform.OperatingSystem = platform.OS,
    items: ItemList = .empty,
    rules: RuleList = .empty,
    extension_items: std.ArrayList(*IKeybindingItem),
    builtin_extension_items: std.ArrayList(*IKeybindingItem),
    aliases: std.ArrayList(KeybindingAlias),
    cached_merged: ?[]*const IKeybindingItem = null,
    commands: ?*commands.CommandRegistry = null,

    pub fn init(allocator: Allocator) KeybindingsRegistry {
        return initForOS(allocator, platform.OS);
    }

    pub fn initForOS(allocator: Allocator, os: platform.OperatingSystem) KeybindingsRegistry {
        return .{
            .allocator = allocator,
            .target_os = os,
            .extension_items = .empty,
            .builtin_extension_items = .empty,
            .aliases = .empty,
        };
    }

    pub fn deinit(self: *KeybindingsRegistry) void {
        self.invalidateCache();
        var item_iter = self.items.iterator();
        while (item_iter.next()) |entry| {
            entry.item.deinit(self.allocator);
            self.allocator.destroy(entry.item);
        }
        self.items.deinit(self.allocator);
        for (self.extension_items.items) |item| {
            item.deinit(self.allocator);
            self.allocator.destroy(item);
        }
        self.extension_items.deinit(self.allocator);
        for (self.builtin_extension_items.items) |item| {
            item.deinit(self.allocator);
            self.allocator.destroy(item);
        }
        self.builtin_extension_items.deinit(self.allocator);
        self.rules.deinit(self.allocator);
        self.aliases.deinit(self.allocator);
    }

    fn invalidateCache(self: *KeybindingsRegistry) void {
        if (self.cached_merged) |cached| {
            self.allocator.free(cached);
            self.cached_merged = null;
        }
    }

    pub fn rulesIterator(self: *const KeybindingsRegistry) RuleList.Iterator {
        return self.rules.iterator();
    }

    pub fn setCommandRegistry(self: *KeybindingsRegistry, registry: *commands.CommandRegistry) void {
        self.commands = registry;
    }

    fn bindToPlatform(rule: IKeybindingRule, os: platform.OperatingSystem) struct { primary: ?u32, secondary: ?[]const u32 } {
        const binding: ?PlatformBinding = switch (os) {
            .Windows => rule.bindings.win,
            .Macintosh => rule.bindings.mac,
            .Linux => rule.bindings.linux,
        };
        if (binding) |value| {
            return .{ .primary = value.primary, .secondary = value.secondary };
        }
        return .{ .primary = rule.bindings.primary, .secondary = rule.bindings.secondary };
    }

    /// Registers the rule for the registry's target OS (decoding primary and
    /// secondary bindings) and keeps the rule for other platforms.
    pub fn registerKeybindingRule(self: *KeybindingsRegistry, rule: IKeybindingRule) !Registration {
        const rule_node = try self.rules.push(self.allocator, .{ .rule = rule });
        errdefer self.unregisterRuleNode(rule_node);

        try self.registerRule(rule_node, rule, self.target_os);
        self.invalidateCache();
        return .{ .registry = self, .rule_node = rule_node };
    }

    pub fn registerCommandAndKeybindingRule(
        self: *KeybindingsRegistry,
        rule: IKeybindingRule,
        command: commands.Command,
    ) !Registration {
        const registration = try self.registerKeybindingRule(rule);
        errdefer {
            var mutable = registration;
            mutable.dispose();
        }
        if (self.commands) |registry| {
            try registry.register(command);
        }
        return registration;
    }

    fn registerRule(self: *KeybindingsRegistry, rule_node: *RuleList.Node, rule: IKeybindingRule, os: platform.OperatingSystem) !void {
        const actual = bindToPlatform(rule, os);

        if (actual.primary) |primary| {
            if (try key_bindings.decodeKeybinding(self.allocator, .{ .single = primary }, os)) |keybinding| {
                errdefer key_bindings.freeChords(self.allocator, keybinding);
                try self.appendItem(rule_node, keybinding, rule, 0);
            }
        }

        if (actual.secondary) |secondary| {
            for (secondary, 0..) |encoded, index| {
                if (try key_bindings.decodeKeybinding(self.allocator, .{ .single = encoded }, os)) |keybinding| {
                    errdefer key_bindings.freeChords(self.allocator, keybinding);
                    try self.appendItem(rule_node, keybinding, rule, -@as(i64, @intCast(index)) - 1);
                }
            }
        }
    }

    fn appendItem(self: *KeybindingsRegistry, rule_node: *RuleList.Node, keybinding: Keybinding, rule: IKeybindingRule, weight2: i64) !void {
        const item = try self.allocator.create(IKeybindingItem);
        errdefer self.allocator.destroy(item);
        item.* = .{
            .keybinding = keybinding,
            .command = rule.id,
            .commandArgs = rule.args,
            .when = rule.when,
            .weight1 = rule.weight,
            .weight2 = weight2,
        };
        const item_node = try self.items.push(self.allocator, .{
            .item = item,
            .next_in_rule = rule_node.element.first_item,
        });
        rule_node.element.first_item = item_node;
    }

    /// Replaces the extension keybindings. The registry takes ownership of the
    /// decoded chords (`keybinding` must be allocated).
    pub fn setExtensionKeybindings(self: *KeybindingsRegistry, rules: []const IExtensionKeybindingRule) !void {
        for (self.extension_items.items) |item| {
            item.deinit(self.allocator);
            self.allocator.destroy(item);
        }
        self.extension_items.clearRetainingCapacity();

        for (rules) |rule| {
            const keybinding = rule.keybinding orelse continue;
            const item = try self.allocator.create(IKeybindingItem);
            errdefer self.allocator.destroy(item);
            item.* = .{
                .keybinding = keybinding,
                .command = rule.id,
                .commandArgs = rule.args,
                .when = rule.when,
                .weight1 = rule.weight,
                .weight2 = 0,
                .extensionId = rule.extension_id,
                .isBuiltinExtension = rule.is_builtin_extension,
            };
            try self.extension_items.append(self.allocator, item);
        }
        self.invalidateCache();
    }

    /// Registers a keybinding owned by a compiled built-in extension. The
    /// caller keeps the rule metadata alive until the returned registration is
    /// disposed; the registry owns the decoded keybinding.
    pub fn registerBuiltinExtensionKeybindingRule(self: *KeybindingsRegistry, rule: IExtensionKeybindingRule) !BuiltinExtensionRegistration {
        const keybinding = rule.keybinding orelse return error.InvalidKeybinding;
        const item = try self.allocator.create(IKeybindingItem);
        errdefer self.allocator.destroy(item);
        item.* = .{
            .keybinding = keybinding,
            .command = rule.id,
            .commandArgs = rule.args,
            .when = rule.when,
            .weight1 = rule.weight,
            .weight2 = 0,
            .extensionId = rule.extension_id,
            .isBuiltinExtension = true,
        };
        try self.builtin_extension_items.append(self.allocator, item);
        self.invalidateCache();
        return .{ .registry = self, .item = item };
    }

    pub const BuiltinExtensionRegistration = struct {
        registry: *KeybindingsRegistry,
        item: *IKeybindingItem,

        pub fn dispose(self: *BuiltinExtensionRegistration) void {
            for (self.registry.builtin_extension_items.items, 0..) |entry, index| {
                if (entry != self.item) continue;
                _ = self.registry.builtin_extension_items.orderedRemove(index);
                self.item.deinit(self.registry.allocator);
                self.registry.allocator.destroy(self.item);
                self.registry.invalidateCache();
                return;
            }
        }
    };

    pub fn registerKeybindingAlias(self: *KeybindingsRegistry, alias: KeybindingAlias) !void {
        try self.aliases.append(self.allocator, alias);
    }

    pub fn getKeybindingAliases(self: *const KeybindingsRegistry) []const KeybindingAlias {
        return self.aliases.items;
    }

    fn unregisterRuleNode(self: *KeybindingsRegistry, rule_node: *RuleList.Node) void {
        var current = rule_node.element.first_item;
        while (current) |item_node| {
            const next = item_node.element.next_in_rule;
            item_node.element.item.deinit(self.allocator);
            self.allocator.destroy(item_node.element.item);
            self.items.remove(self.allocator, item_node);
            current = next;
        }
        self.rules.remove(self.allocator, rule_node);
        self.invalidateCache();
    }

    /// Returns the cached merged default keybindings sorted by weight/command.
    /// Borrowed until the next mutation or `deinit`.
    pub fn getDefaultKeybindingsBorrowed(self: *KeybindingsRegistry) ![]const *const IKeybindingItem {
        if (self.cached_merged) |cached| return cached;
        var result = try ArrayList(*const IKeybindingItem).initCapacity(
            self.allocator,
            self.items.size() + self.extension_items.items.len + self.builtin_extension_items.items.len,
        );
        errdefer result.deinit(self.allocator);
        var item_iter = self.items.iterator();
        while (item_iter.next()) |entry| result.appendAssumeCapacity(entry.item);
        for (self.extension_items.items) |item| result.appendAssumeCapacity(item);
        for (self.builtin_extension_items.items) |item| result.appendAssumeCapacity(item);
        support_sort.stable(*const IKeybindingItem, result.items, {}, itemLessThan);
        const owned = try result.toOwnedSlice(self.allocator);
        self.cached_merged = owned;
        return owned;
    }

    /// Returns the merged default keybindings sorted by weight/command.
    /// Items are borrowed; the caller frees only the outer slice.
    pub fn getDefaultKeybindings(self: *KeybindingsRegistry, allocator: Allocator) ![]const *const IKeybindingItem {
        const cached = try self.getDefaultKeybindingsBorrowed();
        return allocator.dupe(*const IKeybindingItem, cached);
    }

    /// Resolves the rules for a specific OS (used by tests and other hosts).
    /// The caller owns the returned items and calls `deinitKeybindings`.
    pub fn getDefaultKeybindingsForOS(
        self: *KeybindingsRegistry,
        allocator: Allocator,
        os: platform.OperatingSystem,
    ) ![]const IKeybindingItem {
        var result: ArrayList(IKeybindingItem) = .empty;
        errdefer {
            for (result.items) |*item| item.deinit(allocator);
            result.deinit(allocator);
        }

        var rule_iter = self.rules.iterator();
        while (rule_iter.next()) |entry| {
            const rule = entry.rule;
            const actual = bindToPlatform(rule, os);
            if (actual.primary) |primary| {
                if (try key_bindings.decodeKeybinding(allocator, .{ .single = primary }, os)) |keybinding| {
                    try result.append(allocator, .{
                        .keybinding = keybinding,
                        .command = rule.id,
                        .commandArgs = rule.args,
                        .when = rule.when,
                        .weight1 = rule.weight,
                        .weight2 = 0,
                    });
                }
            }
            if (actual.secondary) |secondary| {
                for (secondary, 0..) |encoded, index| {
                    if (try key_bindings.decodeKeybinding(allocator, .{ .single = encoded }, os)) |keybinding| {
                        try result.append(allocator, .{
                            .keybinding = keybinding,
                            .command = rule.id,
                            .commandArgs = rule.args,
                            .when = rule.when,
                            .weight1 = rule.weight,
                            .weight2 = -@as(i64, @intCast(index)) - 1,
                        });
                    }
                }
            }
        }

        support_sort.stable(IKeybindingItem, result.items, {}, itemValueLessThan);
        return result.toOwnedSlice(allocator);
    }
};

/// Frees a list returned by `getDefaultKeybindingsForOS`.
pub fn deinitKeybindings(allocator: Allocator, keybindings: []const IKeybindingItem) void {
    for (@constCast(keybindings)) |*item| item.deinit(allocator);
    allocator.free(keybindings);
}

fn itemLessThan(_: void, a: *const IKeybindingItem, b: *const IKeybindingItem) bool {
    return itemOrder(a, b) < 0;
}

fn itemValueLessThan(_: void, a: IKeybindingItem, b: IKeybindingItem) bool {
    return itemOrder(&a, &b) < 0;
}

fn itemOrder(a: *const IKeybindingItem, b: *const IKeybindingItem) i32 {
    if (a.weight1 != b.weight1) return if (a.weight1 < b.weight1) -1 else 1;
    if (a.command != null and b.command != null) {
        const order = std.mem.order(u8, a.command.?, b.command.?);
        if (order != .eq) return if (order == .lt) -1 else 1;
    }
    if (a.weight2 != b.weight2) return if (a.weight2 < b.weight2) -1 else 1;
    return 0;
}

test "registerKeybindingRule decodes primary and secondary and disposes" {
    const allocator = std.testing.allocator;
    var registry = KeybindingsRegistry.init(allocator);
    defer registry.deinit();

    var registration = try registry.registerKeybindingRule(.{
        .id = "test.command",
        .weight = @backingInt(KeybindingWeight.WorkbenchContrib),
        .bindings = .{
            .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyA),
            .secondary = &.{@backingInt(key_codes.KeyCode.KeyB)},
        },
    });
    defer registration.dispose();

    const all = try registry.getDefaultKeybindings(allocator);
    defer allocator.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqualStrings("test.command", all[0].command.?);

    registration.dispose();
    const after = try registry.getDefaultKeybindings(allocator);
    defer allocator.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "platform-specific binding overrides the generic one" {
    const allocator = std.testing.allocator;
    var registry = KeybindingsRegistry.init(allocator);
    defer registry.deinit();

    var registration = try registry.registerKeybindingRule(.{
        .id = "test.platform",
        .weight = 0,
        .bindings = .{
            .primary = @backingInt(key_codes.KeyCode.KeyA),
            .win = .{ .primary = @backingInt(key_codes.KeyCode.KeyB) },
        },
    });
    defer registration.dispose();

    const windows = try registry.getDefaultKeybindingsForOS(allocator, .Windows);
    defer deinitKeybindings(allocator, windows);
    try std.testing.expectEqual(@as(usize, 1), windows.len);
    try std.testing.expectEqualStrings("B", switch (windows[0].keybinding.?.chords[0]) {
        .key_code => |chord| key_codes.KeyCodeUtils.toString(chord.key_code),
        .scan_code => unreachable,
    });

    const linux = try registry.getDefaultKeybindingsForOS(allocator, .Linux);
    defer deinitKeybindings(allocator, linux);
    try std.testing.expectEqualStrings("A", switch (linux[0].keybinding.?.chords[0]) {
        .key_code => |chord| key_codes.KeyCodeUtils.toString(chord.key_code),
        .scan_code => unreachable,
    });
}

test "disposing one keybinding rule preserves sibling rules and is idempotent" {
    const allocator = std.testing.allocator;
    var registry = KeybindingsRegistry.init(allocator);
    defer registry.deinit();

    var first = try registry.registerKeybindingRule(.{
        .id = "cmd.first",
        .weight = 100,
        .bindings = .{
            .primary = @backingInt(key_codes.KeyCode.KeyA),
            .secondary = &.{@backingInt(key_codes.KeyCode.KeyB)},
        },
    });
    var second = try registry.registerKeybindingRule(.{
        .id = "cmd.second",
        .weight = 100,
        .bindings = .{ .primary = @backingInt(key_codes.KeyCode.KeyC) },
    });
    defer second.dispose();

    first.dispose();
    first.dispose();

    const remaining = try registry.getDefaultKeybindings(allocator);
    defer allocator.free(remaining);
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("cmd.second", remaining[0].command.?);
}
