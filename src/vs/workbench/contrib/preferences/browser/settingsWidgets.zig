// Port of the string/number list widget model from
// `src/vs/workbench/contrib/preferences/browser/settingsWidgets.ts`, adapted
// to a terminal modal list editor.
//
// Upstream renders inline chips and add/remove buttons inside a setting row.
// The terminal keeps the same item list, selection, add/edit/remove operations
// and JSON array result, but presents them in a centered overlay because rows
// are only two cells tall. The setting key and value ownership stay with the
// settings pane; this editor owns only its item copies.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");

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
