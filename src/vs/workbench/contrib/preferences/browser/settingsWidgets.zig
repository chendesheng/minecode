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
        return .{ .setting = setting, .value = value };
    }

    pub fn count(self: Items) usize {
        const v = self.value orelse return 0;
        return if (v.* == .array) v.array.items.len else v.object.count();
    }

    pub fn isArray(self: Items) bool {
        return self.setting.value_type == .array;
    }

    fn patterns(self: Items) bool {
        return self.setting.value_type == .include or self.setting.value_type == .exclude;
    }

    pub fn addLabel(self: Items) []const u8 {
        return if (self.patterns()) "Add Pattern" else "Add Item";
    }

    fn key(self: Items, index: usize) []const u8 {
        return self.value.?.object.keys()[index];
    }

    fn item(self: Items, index: usize) Value {
        const v = self.value.?;
        return if (self.isArray()) v.array.items[index] else v.object.values()[index];
    }

    pub fn label(self: Items, allocator: Allocator, index: usize) ![]const u8 {
        if (index == self.count()) return self.addLabel();
        const value = self.item(index);
        if (self.patterns() and value == .bool and value.bool) return self.key(index);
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
            .text => |s| if (std.mem.eql(u8, s, " ") and self.selected < self.items.count() and self.items.item(self.selected) == .bool) return .toggle,
            .tab => return .cancel,
            else => {},
        }
        return .none;
    }

    fn editedValue(self: *ListSettingWidget, arena: Allocator) !Value {
        const text = self.input.getValue();
        const old = if (self.selected < self.items.count()) self.items.item(self.selected) else null;
        if (self.items.patterns()) {
            if (text.len == 0 or std.mem.eql(u8, text, "true")) return .{ .bool = true };
            if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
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
