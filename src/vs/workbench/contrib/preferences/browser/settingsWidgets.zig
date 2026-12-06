// Port of the list and object widgets in
// `src/vs/workbench/contrib/preferences/browser/settingsWidgets.ts`.
// Entries, the add button and the active field occupy cells within the setting
// row. Edits emit a single item change. Untouched JSON values retain their type.
const std = @import("std");
const ui = @import("ui");
const preferences = @import("../../../services/preferences/common/preferences.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Items = struct {
    setting: *const preferences.ISetting,
    value: ?*const Value,

    scope_value: ?*const Value = null,
    defaults: ?*const Value = null,

    /// Include/exclude rows display enabled defaults overlaid with this scope.
    /// Edits persist only overrides, including false for a removed default.
    pub fn fromSetting(arena: Allocator, setting: *const preferences.ISetting, value: ?*const Value, defaults: ?*const Value, configured: bool) !?Items {
        if (setting.value_type != .include and setting.value_type != .exclude) return from(setting, value);
        const scope = if (configured) value else null;
        var entries: std.json.ObjectMap = .empty;
        for ([_]?*const Value{ defaults, scope }) |source| {
            const object = source orelse continue;
            if (object.* != .object) return null;
            var it = object.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* == .bool and !entry.value_ptr.bool) {
                    _ = entries.orderedRemove(entry.key_ptr.*);
                } else try entries.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            }
        }
        const display = try arena.create(Value);
        display.* = .{ .object = entries };
        var items = from(setting, display) orelse return null;
        items.scope_value = scope;
        items.defaults = defaults;
        return items;
    }

    pub fn from(setting: *const preferences.ISetting, value: ?*const Value) ?Items {
        switch (setting.value_type) {
            .array => if (value) |v| {
                if (v.* != .array) return null;
                for (v.array.items) |entry| switch (entry) {
                    .string, .integer, .float, .bool, .number_string => {},
                    else => return null,
                };
            },
            .object, .boolean_object, .include, .exclude => if (value) |v| {
                if (v.* != .object) return null;
                for (v.object.values()) |entry| switch (entry) {
                    .array => return null,
                    .object => if (sibling(entry) == null or (setting.value_type != .include and setting.value_type != .exclude)) return null,
                    else => {},
                };
            },
            else => return null,
        }
        return .{ .setting = setting, .value = value, .scope_value = value };
    }

    fn isDefaultPattern(self: Items, name: []const u8) bool {
        const defaults = self.defaults orelse return false;
        return defaults.* == .object and defaults.object.contains(name);
    }

    pub fn count(self: Items) usize {
        const v = self.value orelse return 0;
        return if (v.* == .array) v.array.items.len else v.object.count();
    }

    pub fn isArray(self: Items) bool {
        return self.setting.value_type == .array;
    }

    pub fn hasHeader(self: Items) bool {
        return self.setting.value_type == .object;
    }

    pub fn itemValueText(self: Items, allocator: Allocator, index: usize) ![]const u8 {
        return valueText(allocator, self.item(index));
    }

    pub fn patterns(self: Items) bool {
        return self.setting.value_type == .include or self.setting.value_type == .exclude;
    }

    pub fn addLabel(self: Items) []const u8 {
        return if (self.patterns()) "Add Pattern" else "Add Item";
    }

    pub fn key(self: Items, index: usize) []const u8 {
        return self.value.?.object.keys()[index];
    }

    fn item(self: Items, index: usize) Value {
        const v = self.value.?;
        return if (self.isArray()) v.array.items[index] else v.object.values()[index];
    }

    pub fn label(self: Items, allocator: Allocator, index: usize) ![]const u8 {
        if (index == self.count()) return self.addLabel();
        const value = self.item(index);
        if (self.patterns()) {
            if (sibling(value)) |when| return std.fmt.allocPrint(allocator, "{s}   when: {s}", .{ self.key(index), when });
            return self.key(index);
        }
        const text = try valueText(allocator, value);
        return if (self.isArray()) text else try std.fmt.allocPrint(allocator, "{s}   {s}", .{ self.key(index), text });
    }

    fn sibling(value: Value) ?[]const u8 {
        if (value != .object or value.object.count() != 1) return null;
        const when = value.object.get("when") orelse return null;
        return if (when == .string) when.string else null;
    }

    fn valueText(allocator: Allocator, value: Value) ![]const u8 {
        if (value == .string) return value.string;
        if (sibling(value)) |when| return when;
        return std.json.Stringify.valueAlloc(allocator, value, .{});
    }
};

pub const ListSettingWidget = struct {
    items: Items,
    selected: usize = 0,
    field: enum { none, key, value } = .none,
    input: ui.InputBox,
    key_input: ui.InputBox,

    pub const Action = enum { none, cancel, accept, remove, toggle };

    pub fn init(allocator: Allocator, items: Items) ListSettingWidget {
        return .{ .items = items, .input = ui.InputBox.init(allocator), .key_input = ui.InputBox.init(allocator) };
    }

    pub fn deinit(self: *ListSettingWidget) void {
        self.input.deinit();
        self.key_input.deinit();
    }

    pub fn activeInput(self: *ListSettingWidget) ?*ui.InputBox {
        return switch (self.field) {
            .key => &self.key_input,
            .value => &self.input,
            .none => null,
        };
    }

    pub fn edit(self: *ListSettingWidget, index: usize) !void {
        self.selected = index;
        var scratch = std.heap.ArenaAllocator.init(self.input.allocator);
        defer scratch.deinit();
        const exists = index < self.items.count();
        const value = if (exists) self.items.item(index) else null;
        const text = if (value) |v| try Items.valueText(scratch.allocator(), v) else "";
        try self.input.setValue(if (self.items.patterns() and value != null and value.? == .bool and value.?.bool) "" else text);
        if (self.items.isArray()) {
            self.field = .value;
        } else {
            try self.key_input.setValue(if (exists) self.items.key(index) else "");
            self.field = .key;
        }
        self.input.focused = true;
        self.key_input.focused = true;
        self.input.placeholder = if (self.items.patterns()) "When Pattern Is Present..." else "Value";
        self.key_input.placeholder = if (self.items.patterns()) "Pattern" else "Key";
    }

    pub fn handleKey(self: *ListSettingWidget, event: *ui.KeyEvent) !Action {
        if (event.key == .escape) return .cancel;
        if (self.activeInput()) |input| {
            switch (event.key) {
                .enter, .tab => {
                    if (self.field == .key and !event.mods.ctrl) {
                        self.field = .value;
                        return .none;
                    }
                    return .accept;
                },
                else => _ = input.handleKey(event),
            }
        } else switch (event.key) {
            .up => self.selected -|= 1,
            .down => self.selected = @min(self.selected + 1, self.items.count()),
            .enter => try self.edit(self.selected),
            .backspace, .delete => if (self.selected < self.items.count()) return .remove,
            .char, .text => {
                const space = switch (event.key) {
                    .char => |ch| ch == ' ',
                    .text => |s| std.mem.eql(u8, s, " "),
                    else => unreachable,
                };
                if (space) {
                    if (self.selected == self.items.count()) try self.edit(self.selected) else if (!self.items.patterns() and self.items.item(self.selected) == .bool) return .toggle;
                }
            },
            .tab => return .cancel,
            else => {},
        }
        return .none;
    }

    fn editedValue(self: *ListSettingWidget, arena: Allocator) !Value {
        const text = self.input.getValue();
        const old = if (self.selected < self.items.count()) self.items.item(self.selected) else null;
        if (self.items.patterns()) {
            if (text.len == 0) return .{ .bool = true };
            var value: std.json.ObjectMap = .empty;
            try value.put(arena, "when", .{ .string = text });
            return .{ .object = value };
        }
        const kind: []const u8 = if (self.items.isArray() and self.items.setting.array_item_type != null)
            self.items.setting.array_item_type.?
        else if (self.items.setting.all_keys_are_boolean or self.items.setting.value_type == .boolean_object)
            "boolean"
        else if (old) |v| switch (v) {
            .integer => "integer",
            .number_string, .float => "number",
            .bool => "boolean",
            .null => "null",
            else => "string",
        } else "string";
        if (std.mem.eql(u8, kind, "integer")) return .{ .integer = std.fmt.parseInt(i64, text, 10) catch return error.InvalidItem };
        if (std.mem.eql(u8, kind, "number") or std.mem.eql(u8, kind, "boolean") or std.mem.eql(u8, kind, "null")) {
            const parsed = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return error.InvalidItem;
            if (std.mem.eql(u8, kind, "number") and (parsed == .integer or parsed == .float or parsed == .number_string)) return parsed;
            if (std.mem.eql(u8, kind, "boolean") and parsed == .bool) return parsed;
            if (std.mem.eql(u8, kind, "null") and parsed == .null) return parsed;
            return error.InvalidItem;
        }
        return .{ .string = text };
    }

    pub fn changedValue(self: *ListSettingWidget, arena: Allocator, action: Action) !Value {
        const items = self.items;
        const replacement: ?Value = switch (action) {
            .accept => try self.editedValue(arena),
            .toggle => .{ .bool = !items.item(self.selected).bool },
            .remove => null,
            else => unreachable,
        };
        if (items.isArray()) {
            var array = std.json.Array.init(arena);
            for (0..items.count()) |i| {
                if (i == self.selected) {
                    if (replacement) |new| try array.append(new);
                } else try array.append(items.item(i));
            }
            if (self.selected == items.count()) try array.append(replacement.?);
            return .{ .array = array };
        }
        var object: std.json.ObjectMap = .empty;
        const new_key = if (action == .accept) self.key_input.getValue() else items.key(self.selected);
        if (action == .accept and (new_key.len == 0 or (items.value != null and items.value.?.object.contains(new_key) and
            (self.selected == items.count() or !std.mem.eql(u8, items.key(self.selected), new_key))))) return error.InvalidKey;
        if (items.patterns()) {
            if (items.scope_value) |scope| if (scope.* == .object) {
                var iter = scope.object.iterator();
                while (iter.next()) |entry| try object.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            };
            if (self.selected < items.count()) {
                const old_key = items.key(self.selected);
                if (items.isDefaultPattern(old_key)) try object.put(arena, old_key, .{ .bool = false }) else _ = object.orderedRemove(old_key);
            }
            if (replacement) |new| {
                if (items.isDefaultPattern(new_key) and new == .bool and new.bool) {
                    _ = object.orderedRemove(new_key);
                } else try object.put(arena, new_key, new);
            }
            const ByPattern = struct {
                keys: []const []const u8,
                pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                    return std.ascii.lessThanIgnoreCase(ctx.keys[a], ctx.keys[b]);
                }
            };
            object.sort(ByPattern{ .keys = object.keys() });
            return .{ .object = object };
        }
        for (0..items.count()) |i| {
            if (i == self.selected) {
                if (replacement) |new| try object.put(arena, new_key, new);
            } else try object.put(arena, items.key(i), items.item(i));
        }
        if (self.selected == items.count()) try object.put(arena, new_key, replacement.?);
        return .{ .object = object };
    }
};

test "Settings inline items preserve scalar types and reject invalid numeric edits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try std.json.parseFromSliceLeaky(Value, a, "[1,2.5]", .{});
    const setting = preferences.ISetting{ .key = "test.numbers", .value_type = .array, .array_item_type = "number" };
    var widget = ListSettingWidget.init(std.testing.allocator, Items.from(&setting, &source).?);
    defer widget.deinit();
    try widget.edit(1);
    try widget.input.setValue("3.75");
    const changed = try widget.changedValue(a, .accept);
    try std.testing.expectEqual(@as(i64, 1), changed.array.items[0].integer);
    try std.testing.expectEqual(@as(f64, 3.75), changed.array.items[1].float);
    try widget.input.setValue("abc");
    try std.testing.expectError(error.InvalidItem, widget.changedValue(a, .accept));
    try std.testing.expectEqual(@as(f64, 2.5), source.array.items[1].float);
}

test "Settings object edits preserve string values, toggle booleans and keep unrelated entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try std.json.parseFromSliceLeaky(Value, a, "{\"first\":\"true\",\"enabled\":true}", .{});
    const setting = preferences.ISetting{ .key = "test.map", .value_type = .object };
    var widget = ListSettingWidget.init(std.testing.allocator, Items.from(&setting, &source).?);
    defer widget.deinit();
    try widget.edit(0);
    try widget.input.setValue("123");
    const changed = try widget.changedValue(a, .accept);
    try std.testing.expectEqualStrings("123", changed.object.get("first").?.string);
    try widget.key_input.setValue("enabled");
    try std.testing.expectError(error.InvalidKey, widget.changedValue(a, .accept));
    widget.selected = 1;
    const toggled = try widget.changedValue(a, .toggle);
    try std.testing.expect(!toggled.object.get("enabled").?.bool);
    try std.testing.expectEqualStrings("true", toggled.object.get("first").?.string);
    const nested = try std.json.parseFromSliceLeaky(Value, a, "{\"first\":true,\"other\":[1]}", .{});
    try std.testing.expect(Items.from(&setting, &nested) == null);
}

test "Settings pattern editor round trips sibling conditions and removes a pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try std.json.parseFromSliceLeaky(Value, a, "{\"**/*.js\":{\"when\":\"$(basename).ts\"},\"tmp\":true}", .{});
    const setting = preferences.ISetting{ .key = "files.exclude", .value_type = .exclude };
    var widget = ListSettingWidget.init(std.testing.allocator, Items.from(&setting, &source).?);
    defer widget.deinit();
    try widget.edit(0);
    try std.testing.expectEqualStrings("$(basename).ts", widget.input.getValue());
    try widget.input.setValue("$(basename).tsx");
    const changed = try widget.changedValue(a, .accept);
    try std.testing.expectEqualStrings("$(basename).tsx", changed.object.get("**/*.js").?.object.get("when").?.string);
    const removed = try widget.changedValue(a, .remove);
    try std.testing.expect(!removed.object.contains("**/*.js"));
    try std.testing.expect(removed.object.get("tmp").?.bool);
}

test "Settings patterns show enabled defaults and persist only scope overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const defaults = try std.json.parseFromSliceLeaky(Value, a,
        \\{"one":true,"two":true}
    , .{});
    const scope = try std.json.parseFromSliceLeaky(Value, a,
        \\{"two":false,"three":true}
    , .{});
    const setting = preferences.ISetting{ .key = "files.exclude", .value_type = .exclude };
    const items = (try Items.fromSetting(a, &setting, &scope, &defaults, true)).?;
    try std.testing.expectEqual(@as(usize, 2), items.count());
    try std.testing.expectEqualStrings("one", items.key(0));
    var widget = ListSettingWidget.init(std.testing.allocator, items);
    defer widget.deinit();
    const removed = try widget.changedValue(a, .remove);
    try std.testing.expect(!removed.object.get("one").?.bool);
    try widget.edit(items.count());
    try widget.key_input.setValue("two");
    const restored = try widget.changedValue(a, .accept);
    try std.testing.expectEqual(@as(usize, 1), restored.object.count());
    try std.testing.expect(restored.object.get("three").?.bool);
}
