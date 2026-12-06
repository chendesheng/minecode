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

    pub fn handleKey(self: *ListSettingWidget, event: *ui.KeyEvent) !ListSettingWidget.Action {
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

    pub fn changedValue(self: *ListSettingWidget, arena: Allocator, action: ListSettingWidget.Action) !Value {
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

pub const Action = enum { none, close, save };

pub const ArrayEditor = struct {
    allocator: Allocator,
    key: []const u8,
    items: std.ArrayList([]u8),
    selected: usize = 0,
    editing_item: bool = false,
    input: ui.InputBox,
    width: usize = 0,
    height: usize = 0,

    pub fn init(allocator: Allocator, key: []const u8, value: ?*const std.json.Value) !*ArrayEditor {
        const self = try allocator.create(ArrayEditor);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .key = key,
            .items = .empty,
            .input = ui.InputBox.init(allocator),
        };
        if (value) |raw| {
            if (raw.* == .array) {
                for (raw.array.items) |item| {
                    switch (item) {
                        .string => |entry| try self.items.append(self.allocator, try allocator.dupe(u8, entry)),
                        .integer => |number| try self.items.append(self.allocator, try std.fmt.allocPrint(allocator, "{d}", .{number})),
                        .float => |number| try self.items.append(self.allocator, try std.fmt.allocPrint(allocator, "{d}", .{number})),
                        .bool => |inner| try self.items.append(self.allocator, try allocator.dupe(u8, if (inner) "true" else "false")),
                        else => {},
                    }
                }
            }
        }
        self.input.placeholder = "Value";
        return self;
    }

    pub fn deinit(self: *ArrayEditor) void {
        for (self.items.items) |item| self.allocator.free(item);
        self.items.deinit(self.allocator);
        self.input.deinit();
        self.allocator.destroy(self);
    }

    pub fn handleKey(self: *ArrayEditor, event: *const ui.KeyEvent) !Action {
        if (event.mods.ctrl and std.meta.activeTag(event.key) == .enter) {
            if (self.editing_item) {
                try self.setSelectedValue(self.input.getValue());
                self.editing_item = false;
            }
            return .save;
        }
        if (self.editing_item) {
            const mutable = @constCast(event);
            switch (event.key) {
                .enter => {
                    try self.setSelectedValue(self.input.getValue());
                    self.editing_item = false;
                    return .none;
                },
                .escape => {
                    self.editing_item = false;
                    return .none;
                },
                .tab => {
                    try self.setSelectedValue(self.input.getValue());
                    self.editing_item = false;
                    return .none;
                },
                else => {},
            }
            _ = self.input.handleKey(mutable);
            return .none;
        }
        switch (event.key) {
            .up => {
                self.selected = self.selected -| 1;
                return .none;
            },
            .down => {
                if (self.selected + 1 < self.items.items.len + 1) self.selected += 1;
                return .none;
            },
            .enter => {
                if (self.selected >= self.items.items.len) {
                    try self.items.append(self.allocator, try self.allocator.dupe(u8, ""));
                }
                self.editing_item = true;
                self.input.focused = true;
                if (self.selected < self.items.items.len) {
                    try self.input.setValue(self.items.items[self.selected]);
                } else {
                    try self.input.setValue("");
                }
                return .none;
            },
            .delete, .backspace => {
                if (self.selected < self.items.items.len) {
                    self.allocator.free(self.items.orderedRemove(self.selected));
                    if (self.selected > self.items.items.len) self.selected = self.items.items.len;
                }
                return .none;
            },
            .escape => return .close,
            else => {
                if (std.meta.activeTag(event.key) == .text and event.mods.ctrl) return .save;
                return .none;
            },
        }
    }

    fn setSelectedValue(self: *ArrayEditor, value: []const u8) !void {
        if (self.selected >= self.items.items.len) return;
        const old = self.items.items[self.selected];
        self.items.items[self.selected] = try self.allocator.dupe(u8, value);
        self.allocator.free(old);
    }

    /// Builds the JSON array for the catalog's value type. Strings are used for
    /// watcher/exclude-style lists; integer lists are preserved from the
    /// existing item text when they parse as numbers.
    pub fn toJson(self: *const ArrayEditor, arena: Allocator, numbers: bool) !std.json.Value {
        var array = std.json.Array.init(arena);
        for (self.items.items) |item| {
            if (numbers) {
                if (std.fmt.parseInt(i64, item, 10)) |number| {
                    try array.append(.{ .integer = number });
                    continue;
                } else |_| {}
            }
            try array.append(.{ .string = try arena.dupe(u8, item) });
        }
        return .{ .array = array };
    }

    pub fn render(self: *ArrayEditor, doc: *ui.Document, pane_width: usize, pane_height: usize, foreground: ui.Color, background: ui.Color, dim: ui.Color, accent: ui.Color) !void {
        if (pane_width < 12 or pane_height < 6) return;
        const width = @min(pane_width -| 4, 56);
        const height = @min(pane_height -| 4, self.items.items.len + 4);
        const x = (pane_width -| width) / 2;
        const y = (pane_height -| height) / 2;
        try box(doc, x, y, width, height, background, accent);
        var title_buf: [96]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, " Edit {s} ", .{self.key}) catch " Edit setting ";
        try text(doc, x + 1, y, width -| 2, title, accent);
        var visible = height -| 4;
        if (visible > self.items.items.len) visible = self.items.items.len;
        var index: usize = 0;
        while (index < visible) : (index += 1) {
            const row_y = y + 1 + index;
            if (index == self.selected) try fill(doc, x + 1, row_y, width -| 2, 1, accent);
            try text(doc, x + 2, row_y, width -| 4, self.items.items[index], if (index == self.selected) background else foreground);
        }
        if (self.selected == self.items.items.len and visible < height -| 3) {
            try fill(doc, x + 1, y + 1 + visible, width -| 2, 1, accent);
            try text(doc, x + 2, y + 1 + visible, width -| 4, "+ Add item", background);
        }
        const footer = if (self.editing_item) "Enter accept  Esc cancel  Tab accept" else "Enter edit  Delete remove  Ctrl+Enter save  Esc close";
        try text(doc, x + 1, y + height - 1, width -| 2, footer, dim);
        if (self.editing_item) {
            const input_width = width -| 4;
            const container = try doc.createElement(.div);
            container.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(x + 2) },
                .top = .{ .cells = @floatFromInt(y + height - 2) },
                .width = .{ .cells = @floatFromInt(input_width) },
                .height = .{ .cells = 1 },
            });
            self.input.focused = true;
            self.input.color = foreground;
            self.input.background = background;
            self.input.focus_background = accent;
            const node = try self.input.build(doc, input_width);
            _ = try container.appendChild(node);
            if (doc.root) |root| _ = try root.appendChild(container);
        }
    }

    fn box(doc: *ui.Document, x: usize, y: usize, width: usize, height: usize, background: ui.Color, border: ui.Color) !void {
        const node = try doc.createElement(.div);
        node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = background,
            .border = ui.style.EdgeDecl.all(1),
            .border_color = border,
        });
        if (doc.root) |root| _ = try root.appendChild(node);
    }

    fn text(doc: *ui.Document, x: usize, y: usize, width: usize, value: []const u8, color: ui.Color) !void {
        const node = try doc.createElement(.div);
        node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = 1 },
            .overflow = .hidden,
            .white_space = .pre,
            .color = color,
        });
        if (value.len > 0) _ = try node.appendChild(try doc.createText(value));
        if (doc.root) |root| _ = try root.appendChild(node);
    }

    fn fill(doc: *ui.Document, x: usize, y: usize, width: usize, height: usize, color: ui.Color) !void {
        const node = try doc.createElement(.div);
        node.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(x) },
            .top = .{ .cells = @floatFromInt(y) },
            .width = .{ .cells = @floatFromInt(width) },
            .height = .{ .cells = @floatFromInt(height) },
            .background = color,
        });
        if (doc.root) |root| _ = try root.appendChild(node);
    }
};

test "ArrayEditor: loads strings and builds a JSON array" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const source = std.json.Value{ .array = blk: {
        var array = std.json.Array.init(arena.allocator());
        try array.append(.{ .string = "**/.git" });
        try array.append(.{ .string = "**/node_modules" });
        break :blk array;
    } };
    const editor = try ArrayEditor.init(allocator, "files.watcherInclude", &source);
    defer editor.deinit();
    try std.testing.expectEqual(@as(usize, 2), editor.items.items.len);
    const json = try editor.toJson(arena.allocator(), false);
    try std.testing.expectEqual(@as(usize, 2), json.array.items.len);
    try std.testing.expectEqualStrings("**/.git", json.array.items[0].string);
}

/// Terminal object editor for flat scalar maps such as `search.exclude` or
/// `workbench.colorCustomizations`. Nested objects fall back to the JSON editor
/// in the settings pane, so no existing value shape is silently flattened.
pub const ObjectEditor = struct {
    pub const Field = enum { none, key, value };
    pub const Entry = struct { key: []u8, value: []u8 };

    allocator: Allocator,
    key: []const u8,
    entries: std.ArrayList(Entry),
    selected: usize = 0,
    field: Field = .none,
    input: ui.InputBox,
    /// Exclude/include maps use upstream's "Add Pattern" wording.
    patterns: bool = false,

    pub fn init(allocator: Allocator, key: []const u8, value: ?*const std.json.Value, patterns: bool) !*ObjectEditor {
        const self = try allocator.create(ObjectEditor);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .key = key,
            .entries = .empty,
            .input = ui.InputBox.init(allocator),
            .patterns = patterns,
        };
        if (value) |raw| {
            if (raw.* == .object) {
                var iterator = raw.object.iterator();
                while (iterator.next()) |entry| {
                    const text = try scalarText(allocator, entry.value_ptr.*) orelse return error.UnsupportedObject;
                    errdefer allocator.free(text);
                    try self.entries.append(self.allocator, .{ .key = try allocator.dupe(u8, entry.key_ptr.*), .value = text });
                }
            }
        }
        self.input.placeholder = "Value";
        return self;
    }

    pub fn deinit(self: *ObjectEditor) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
        self.entries.deinit(self.allocator);
        self.input.deinit();
        self.allocator.destroy(self);
    }

    pub fn handleKey(self: *ObjectEditor, event: *const ui.KeyEvent) !Action {
        if (event.mods.ctrl and std.meta.activeTag(event.key) == .enter) {
            try self.acceptField();
            return .save;
        }
        if (self.field != .none) {
            const mutable = @constCast(event);
            switch (event.key) {
                .enter, .tab => {
                    const advance_to_value = self.field == .key;
                    try self.acceptField();
                    if (advance_to_value and self.selected < self.entries.items.len) {
                        self.field = .value;
                        try self.input.setValue(self.entries.items[self.selected].value);
                        self.input.focused = true;
                    }
                    return .none;
                },
                .escape => {
                    self.field = .none;
                    return .none;
                },
                else => {},
            }
            _ = self.input.handleKey(mutable);
            return .none;
        }
        switch (event.key) {
            .up => {
                self.selected = self.selected -| 1;
                return .none;
            },
            .down => {
                if (self.selected + 1 < self.entries.items.len + 1) self.selected += 1;
                return .none;
            },
            .text => |typed| {
                if (!std.mem.eql(u8, typed, " ")) return .none;
                if (self.selected < self.entries.items.len) {
                    const entry = &self.entries.items[self.selected];
                    const replacement = if (std.mem.eql(u8, entry.value, "true"))
                        try self.allocator.dupe(u8, "false")
                    else if (std.mem.eql(u8, entry.value, "false"))
                        try self.allocator.dupe(u8, "true")
                    else
                        null;
                    if (replacement) |text| {
                        self.allocator.free(entry.value);
                        entry.value = text;
                    }
                }
                return .none;
            },
            .enter => {
                if (self.selected >= self.entries.items.len) {
                    try self.entries.append(self.allocator, .{
                        .key = try self.allocator.dupe(u8, ""),
                        .value = try self.allocator.dupe(u8, ""),
                    });
                }
                self.field = .key;
                try self.input.setValue(self.entries.items[self.selected].key);
                self.input.focused = true;
                return .none;
            },
            .delete, .backspace => {
                if (self.selected < self.entries.items.len) {
                    const removed = self.entries.orderedRemove(self.selected);
                    self.allocator.free(removed.key);
                    self.allocator.free(removed.value);
                    if (self.selected > self.entries.items.len) self.selected = self.entries.items.len;
                }
                return .none;
            },
            .escape => return .close,
            else => return .none,
        }
    }

    fn acceptField(self: *ObjectEditor) !void {
        if (self.field == .none or self.selected >= self.entries.items.len) return;
        const entry = &self.entries.items[self.selected];
        const target = if (self.field == .key) &entry.key else &entry.value;
        const replacement = try self.allocator.dupe(u8, self.input.getValue());
        self.allocator.free(target.*);
        target.* = replacement;
        self.field = .none;
    }

    pub fn toJson(self: *const ObjectEditor, arena: Allocator) !std.json.Value {
        var object: std.json.ObjectMap = .empty;
        for (self.entries.items) |entry| {
            if (entry.key.len == 0) continue;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, entry.value, .{ .allocate = .alloc_always }) catch std.json.Value{ .string = try arena.dupe(u8, entry.value) };
            try object.put(arena, try arena.dupe(u8, entry.key), parsed);
        }
        return .{ .object = object };
    }

    pub fn render(self: *ObjectEditor, doc: *ui.Document, pane_width: usize, pane_height: usize, foreground: ui.Color, background: ui.Color, dim: ui.Color, accent: ui.Color) !void {
        if (pane_width < 16 or pane_height < 6) return;
        const width = @min(pane_width -| 4, 62);
        const height = @min(pane_height -| 4, self.entries.items.len + 4);
        const x = (pane_width -| width) / 2;
        const y = (pane_height -| height) / 2;
        try drawBox(doc, x, y, width, height, background, accent);
        var title_buf: [96]u8 = undefined;
        const title = std.fmt.bufPrint(&title_buf, " Edit {s} ", .{self.key}) catch " Edit setting ";
        try drawText(doc, x + 1, y, width -| 2, title, accent);
        var visible = height -| 4;
        if (visible > self.entries.items.len) visible = self.entries.items.len;
        var index: usize = 0;
        while (index < visible) : (index += 1) {
            const row_y = y + 1 + index;
            if (index == self.selected) try drawFill(doc, x + 1, row_y, width -| 2, 1, accent);
            var line: [128]u8 = undefined;
            const text = std.fmt.bufPrint(&line, "{s}: {s}", .{ self.entries.items[index].key, self.entries.items[index].value }) catch self.entries.items[index].key;
            try drawText(doc, x + 2, row_y, width -| 4, text, if (index == self.selected) background else foreground);
        }
        if (self.selected == self.entries.items.len and visible < height -| 3) {
            try drawFill(doc, x + 1, y + 1 + visible, width -| 2, 1, accent);
            try drawText(doc, x + 2, y + 1 + visible, width -| 4, if (self.patterns) "+ Add pattern" else "+ Add entry", background);
        }
        const footer = if (self.field != .none) "Enter accept  Esc cancel" else "Enter edit key/value  Delete remove  Ctrl+Enter save  Esc close";
        try drawText(doc, x + 1, y + height - 1, width -| 2, footer, dim);
        if (self.field != .none) {
            const input_width = width -| 4;
            const container = try doc.createElement(.div);
            container.setStyle(.{
                .position = .absolute,
                .left = .{ .cells = @floatFromInt(x + 2) },
                .top = .{ .cells = @floatFromInt(y + height - 2) },
                .width = .{ .cells = @floatFromInt(input_width) },
                .height = .{ .cells = 1 },
            });
            self.input.focused = true;
            self.input.color = foreground;
            self.input.background = background;
            self.input.focus_background = accent;
            const node = try self.input.build(doc, input_width);
            _ = try container.appendChild(node);
            if (doc.root) |root| _ = try root.appendChild(container);
        }
    }
};

fn scalarText(allocator: Allocator, value: std.json.Value) !?[]u8 {
    return switch (value) {
        .string => |text| try allocator.dupe(u8, text),
        .bool => |inner| try allocator.dupe(u8, if (inner) "true" else "false"),
        .integer => |number| try std.fmt.allocPrint(allocator, "{d}", .{number}),
        .float => |number| try std.fmt.allocPrint(allocator, "{d}", .{number}),
        .null => try allocator.dupe(u8, "null"),
        else => null,
    };
}

fn drawBox(doc: *ui.Document, x: usize, y: usize, width: usize, height: usize, background: ui.Color, border: ui.Color) !void {
    const node = try doc.createElement(.div);
    node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .background = background,
        .border = ui.EdgeDecl.all(1),
        .border_color = border,
    });
    if (doc.root) |root| _ = try root.appendChild(node);
}

fn drawText(doc: *ui.Document, x: usize, y: usize, width: usize, value: []const u8, color: ui.Color) !void {
    const node = try doc.createElement(.div);
    node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = 1 },
        .overflow = .hidden,
        .white_space = .pre,
        .color = color,
    });
    if (value.len > 0) _ = try node.appendChild(try doc.createText(value));
    if (doc.root) |root| _ = try root.appendChild(node);
}

fn drawFill(doc: *ui.Document, x: usize, y: usize, width: usize, height: usize, color: ui.Color) !void {
    const node = try doc.createElement(.div);
    node.setStyle(.{
        .position = .absolute,
        .left = .{ .cells = @floatFromInt(x) },
        .top = .{ .cells = @floatFromInt(y) },
        .width = .{ .cells = @floatFromInt(width) },
        .height = .{ .cells = @floatFromInt(height) },
        .background = color,
    });
    if (doc.root) |root| _ = try root.appendChild(node);
}

test "ObjectEditor: rejects nested objects and round-trips scalar values" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const source = std.json.Value{ .object = blk: {
        var object: std.json.ObjectMap = .empty;
        try object.put(arena.allocator(), "**/.git", .{ .bool = true });
        try object.put(arena.allocator(), "**/node_modules", .{ .bool = false });
        break :blk object;
    } };
    const editor = try ObjectEditor.init(allocator, "search.exclude", &source, true);
    defer editor.deinit();
    try std.testing.expectEqual(@as(usize, 2), editor.entries.items.len);
    const json = try editor.toJson(arena.allocator());
    try std.testing.expect(json.object.get("**/.git").?.bool);
    try std.testing.expect(!json.object.get("**/node_modules").?.bool);
}

test "ObjectEditor: space toggles boolean entries" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const source = std.json.Value{ .object = blk: {
        var object: std.json.ObjectMap = .empty;
        try object.put(arena.allocator(), "**/.git", .{ .bool = true });
        break :blk object;
    } };
    const editor = try ObjectEditor.init(allocator, "search.exclude", &source, true);
    defer editor.deinit();
    var event = ui.KeyEvent{ .key = .{ .text = " " } };
    _ = try editor.handleKey(&event);
    try std.testing.expectEqualStrings("false", editor.entries.items[0].value);
    const json = try editor.toJson(arena.allocator());
    try std.testing.expect(!json.object.get("**/.git").?.bool);
}
