// Port of the user-file subset of
// `src/vs/workbench/services/keybinding/common/keybindingIO.ts`.
//
// The Keyboard Shortcuts editor is not ported. The serializer is ported for
// the read-only "Default Keyboard Shortcuts (JSON)" view.
const std = @import("std");
const Allocator = std.mem.Allocator;
const key_bindings = @import("../../../../base/common/keybindings.zig");
const keybinding_parser = @import("../../../../base/common/keybindingParser.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const resolved_item = @import("../../../../platform/keybinding/common/resolvedKeybindingItem.zig");
const ResolvedKeybindingItem = resolved_item.ResolvedKeybindingItem;

pub const UserKeybindingItem = struct {
    keybinding: ?key_bindings.Keybinding,
    command: ?[]const u8,
    /// Borrows the parsed JSON document until the user bindings reload.
    command_args: ?*const std.json.Value = null,
    when: ?*const contextkey.Expr = null,
    system_wide: bool = false,
    /// Captures the `key` field exactly as written; `keybinding != null`
    /// implies a source key.
    source_key: ?[]const u8 = null,
};

/// Reads one entry of a `keybindings.json` array. Invalid optional fields are
/// dropped exactly like upstream: a non-string `key`/`command`/`when` becomes
/// null instead of failing the whole item.
///
/// The caller owns the keybinding chords (use an arena when parsing a whole
/// file) and the arena backing the `when` expression.
pub fn readUserKeybindingItem(
    allocator: Allocator,
    expr_allocator: Allocator,
    value: std.json.Value,
) !UserKeybindingItem {
    const object = switch (value) {
        .object => |object| object,
        else => return .{ .keybinding = null, .command = null },
    };

    var item = UserKeybindingItem{ .keybinding = null, .command = null };

    if (object.get("key")) |key_value| {
        if (key_value == .string and key_value.string.len > 0) {
            item.source_key = key_value.string;
            item.keybinding = try keybinding_parser.KeybindingParser.parseKeybinding(allocator, key_value.string);
        }
    }
    if (object.get("command")) |command_value| {
        if (command_value == .string) item.command = command_value.string;
    }
    if (object.getPtr("args")) |args| {
        item.command_args = args;
    }
    if (object.get("when")) |when_value| {
        if (when_value == .string and when_value.string.len > 0) {
            var parser = contextkey.Parser.init(expr_allocator, .{});
            defer parser.deinit();
            item.when = parser.parse(when_value.string) catch null;
        }
    }
    if (object.get("systemWide")) |system_wide| {
        if (system_wide == .bool) item.system_wide = system_wide.bool;
    }
    return item;
}

test "keybindingIO: reads key, command, when and args" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const json =
        \\{ "key": "ctrl+k ctrl+f", "command": "firstcommand", "when": "editorTextFocus", "args": { "text": "theText" } }
    ;
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator, json, .{});
    const item = try readUserKeybindingItem(allocator, allocator, value);
    try std.testing.expect(item.keybinding != null);
    try std.testing.expectEqual(@as(usize, 2), item.keybinding.?.chords.len);
    try std.testing.expectEqualStrings("firstcommand", item.command.?);
    try std.testing.expect(item.when != null);
    try std.testing.expect(!item.system_wide);
    try std.testing.expectEqualStrings("ctrl+k ctrl+f", item.source_key.?);
}

test "keybindingIO: invalid command is dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{ "key": "ctrl+k ctrl+f", "command": ["firstcommand", "secondcommand"] }
    , .{});
    const item = try readUserKeybindingItem(allocator, allocator, value);
    try std.testing.expect(item.command == null);
}

test "keybindingIO: invalid when and key are dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const when_value = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{ "key": "ctrl+k ctrl+f", "command": "firstcommand", "when": [] }
    , .{});
    const when_item = try readUserKeybindingItem(allocator, allocator, when_value);
    try std.testing.expect(when_item.when == null);

    const empty_key = try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{ "key": "", "command": "firstcommand" }
    , .{});
    const key_item = try readUserKeybindingItem(allocator, allocator, empty_key);
    try std.testing.expect(key_item.keybinding == null);
    try std.testing.expect(key_item.source_key == null);
}

test "keybindingIO: systemWide defaults to false and accepts a boolean" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const absent = try readUserKeybindingItem(allocator, allocator, try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{ "key": "ctrl+cmd+a", "command": "firstcommand" }
    , .{}));
    try std.testing.expect(!absent.system_wide);

    const invalid = try readUserKeybindingItem(allocator, allocator, try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{ "key": "ctrl+cmd+a", "command": "firstcommand", "systemWide": "yes" }
    , .{}));
    try std.testing.expect(!invalid.system_wide);

    const present = try readUserKeybindingItem(allocator, allocator, try std.json.parseFromSliceLeaky(std.json.Value, allocator,
        \\{ "key": "ctrl+cmd+a", "command": "firstcommand", "systemWide": true }
    , .{}));
    try std.testing.expect(present.system_wide);
}

/// Port of upstream `OutputBuilder`.
pub const OutputBuilder = struct {
    allocator: Allocator,
    lines: std.ArrayList([]u8) = .empty,
    current: std.ArrayList(u8) = .empty,

    pub fn init(allocator: Allocator) OutputBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *OutputBuilder) void {
        for (self.lines.items) |line| self.allocator.free(line);
        self.lines.deinit(self.allocator);
        self.current.deinit(self.allocator);
    }

    pub fn write(self: *OutputBuilder, text: []const u8) !void {
        try self.current.appendSlice(self.allocator, text);
    }

    pub fn writeLine(self: *OutputBuilder, text: []const u8) !void {
        try self.current.appendSlice(self.allocator, text);
        try self.lines.append(self.allocator, try self.current.toOwnedSlice(self.allocator));
        self.current = .empty;
    }

    pub fn toString(self: *OutputBuilder) ![]u8 {
        try self.writeLine("");
        var output: std.ArrayList(u8) = .empty;
        errdefer output.deinit(self.allocator);
        for (self.lines.items, 0..) |line, index| {
            if (index > 0) try output.append(self.allocator, '\n');
            try output.appendSlice(self.allocator, line);
        }
        return output.toOwnedSlice(self.allocator);
    }
};

fn appendJsonString(list: *std.ArrayList(u8), allocator: Allocator, value: []const u8) !void {
    try list.append(allocator, '"');
    for (value) |byte| {
        switch (byte) {
            '"' => try list.appendSlice(allocator, "\\\""),
            '\\' => try list.appendSlice(allocator, "\\\\"),
            '\n' => try list.appendSlice(allocator, "\\n"),
            '\r' => try list.appendSlice(allocator, "\\r"),
            '\t' => try list.appendSlice(allocator, "\\t"),
            else => {
                if (byte < 0x20) {
                    const escaped = try std.fmt.allocPrint(allocator, "\\u{x:0>4}", .{byte});
                    defer allocator.free(escaped);
                    try list.appendSlice(allocator, escaped);
                } else {
                    try list.append(allocator, byte);
                }
            },
        }
    }
    try list.append(allocator, '"');
}

/// Port of KeybindingIO.writeKeybindingItem.
pub fn writeKeybindingItem(out: *OutputBuilder, allocator: Allocator, item: *const ResolvedKeybindingItem) !void {
    const resolved = item.resolvedKeybinding orelse return;
    const label = resolved.getUserSettingsLabel() orelse return;

    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    try line.appendSlice(allocator, "{ \"key\": ");
    const quoted = try std.fmt.allocPrint(allocator, "\"{s}\",", .{label});
    defer allocator.free(quoted);
    try appendJsonString(&line, allocator, label);
    // Upstream right-pads the key field to 25 characters for readability.
    try line.append(allocator, ',');
    if (quoted.len < 25) try line.appendNTimes(allocator, ' ', 25 - quoted.len);
    try line.appendSlice(allocator, " \"command\": ");
    if (item.command) |command| {
        try appendJsonString(&line, allocator, command);
    } else {
        try line.appendSlice(allocator, "null");
    }
    if (item.when) |when_expr| {
        const serialized = try when_expr.serialize(allocator);
        defer allocator.free(serialized);
        try line.appendSlice(allocator, ",\n                                     \"when\": ");
        try appendJsonString(&line, allocator, serialized);
    }
    if (item.commandArgs) |args| {
        const serialized = try std.json.Stringify.valueAlloc(allocator, args.*, .{});
        defer allocator.free(serialized);
        try line.appendSlice(allocator, ",\n                                     \"args\": ");
        try line.appendSlice(allocator, serialized);
    }
    if (item.systemWide) {
        try line.appendSlice(allocator, ",\n                                     \"systemWide\": true");
    }
    try line.appendSlice(allocator, " }");
    const owned = try line.toOwnedSlice(allocator);
    defer allocator.free(owned);
    try out.write(owned);
}

/// Serialize every default item as the upstream "Default Keyboard Shortcuts
/// (JSON)" array. Items without a resolved keybinding (for example removals)
/// are skipped.
pub fn writeDefaultKeybindings(allocator: Allocator, items: []const *ResolvedKeybindingItem) ![]u8 {
    var out = OutputBuilder.init(allocator);
    defer out.deinit();
    try out.writeLine("[");
    var written: usize = 0;
    for (items) |item| {
        const resolved = item.resolvedKeybinding orelse continue;
        if (resolved.getUserSettingsLabel() == null) continue;
        if (written > 0) {
            try out.write(",");
            try out.writeLine("");
        }
        try writeKeybindingItem(&out, allocator, item);
        written += 1;
    }
    try out.writeLine("");
    try out.writeLine("]");
    return out.toString();
}
