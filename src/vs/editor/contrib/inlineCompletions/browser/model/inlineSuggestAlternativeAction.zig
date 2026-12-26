// Port of
// `src/vs/editor/contrib/inlineCompletions/browser/model/InlineSuggestAlternativeAction.ts`.
//
// Theme icons are presentation data; the portable contract keeps the label,
// command identity and arguments used by the action and by telemetry/toString.
const std = @import("std");

pub const Command = struct {
    id: []const u8,
    title: []const u8 = "",
    arguments: ?std.json.Value = null,
};

pub const InlineSuggestAlternativeAction = struct {
    label: []const u8,
    command: Command,
    /// The browser action resolves this asynchronously; callers that only need
    /// the label may leave it unresolved.
    count: ?usize = null,

    /// Decodes the portable JSON shape used by inline completion item data.
    pub fn fromJson(allocator: std.mem.Allocator, value: std.json.Value) !?@This() {
        if (value != .object) return null;
        const object = value.object;
        const label_value = object.get("label") orelse return null;
        if (label_value != .string) return null;
        const command_value = object.get("command") orelse return null;
        if (command_value != .object) return null;
        const id_value = command_value.object.get("id") orelse return null;
        if (id_value != .string) return null;
        const title_value = command_value.object.get("title");
        const title = if (title_value) |entry| if (entry == .string) entry.string else "" else "";
        const arguments: ?std.json.Value = if (command_value.object.get("arguments")) |raw|
            try cloneJson(allocator, raw)
        else
            null;
        errdefer if (arguments) |raw| freeJson(allocator, raw);
        const label = try allocator.dupe(u8, label_value.string);
        errdefer allocator.free(label);
        const id = try allocator.dupe(u8, id_value.string);
        errdefer allocator.free(id);
        const title_copy = try allocator.dupe(u8, title);
        errdefer allocator.free(title_copy);
        var count: ?usize = null;
        if (object.get("count")) |entry| {
            if (entry == .integer and entry.integer >= 0) count = @intCast(entry.integer);
        }
        return .{
            .label = label,
            .command = .{ .id = id, .title = title_copy, .arguments = arguments },
            .count = count,
        };
    }

    pub fn clone(self: @This(), allocator: std.mem.Allocator) !@This() {
        const label = try allocator.dupe(u8, self.label);
        errdefer allocator.free(label);
        const id = try allocator.dupe(u8, self.command.id);
        errdefer allocator.free(id);
        const title = try allocator.dupe(u8, self.command.title);
        errdefer allocator.free(title);
        const arguments: ?std.json.Value = if (self.command.arguments) |raw|
            try cloneJson(allocator, raw)
        else
            null;
        return .{
            .label = label,
            .command = .{ .id = id, .title = title, .arguments = arguments },
            .count = self.count,
        };
    }

    pub fn deinit(self: @This(), allocator: std.mem.Allocator) void {
        allocator.free(self.label);
        allocator.free(self.command.id);
        allocator.free(self.command.title);
        if (self.command.arguments) |raw| freeJson(allocator, raw);
    }
};

pub fn toString(action: ?InlineSuggestAlternativeAction) ?[]const u8 {
    const value = action orelse return null;
    return value.command.id;
}

fn cloneJson(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    return switch (value) {
        .null => .null,
        .bool => |v| .{ .bool = v },
        .integer => |v| .{ .integer = v },
        .float => |v| .{ .float = v },
        .number_string => |v| .{ .number_string = try allocator.dupe(u8, v) },
        .string => |v| .{ .string = try allocator.dupe(u8, v) },
        .array => |array| blk: {
            var result = std.json.Array.init(allocator);
            errdefer {
                for (result.items) |item| freeJson(allocator, item);
                result.deinit();
            }
            try result.ensureTotalCapacity(array.items.len);
            for (array.items) |item| result.appendAssumeCapacity(try cloneJson(allocator, item));
            break :blk .{ .array = result };
        },
        .object => |object| blk: {
            var result: std.json.ObjectMap = .empty;
            errdefer {
                var iterator = result.iterator();
                while (iterator.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    freeJson(allocator, entry.value_ptr.*);
                }
                result.deinit(allocator);
            }
            try result.ensureTotalCapacity(allocator, @intCast(object.count()));
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(key);
                result.putAssumeCapacity(key, try cloneJson(allocator, entry.value_ptr.*));
            }
            break :blk .{ .object = result };
        },
    };
}

fn freeJson(allocator: std.mem.Allocator, value: std.json.Value) void {
    switch (value) {
        .null, .bool, .integer, .float => {},
        .number_string => |v| allocator.free(v),
        .string => |v| allocator.free(v),
        .array => |array| {
            for (array.items) |item| freeJson(allocator, item);
            var owned = array;
            owned.deinit();
        },
        .object => |object| {
            var owned = object;
            var iterator = owned.iterator();
            while (iterator.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                freeJson(allocator, entry.value_ptr.*);
            }
            owned.deinit(allocator);
        },
    }
}

test "alternative action stringifies by command id" {
    const action = InlineSuggestAlternativeAction{ .label = "Accept word", .command = .{ .id = "editor.action.inlineSuggest.acceptNextWord" } };
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.acceptNextWord", toString(action).?);
    try std.testing.expect(toString(null) == null);
}

test "alternative action parses, clones and releases command arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\{"label":"Rename","count":3,"command":{"id":"editor.action.inlineSuggest.renameSymbol","title":"Rename","arguments":["source",{"target":"symbol"}]}}
    , .{});
    const action = (try InlineSuggestAlternativeAction.fromJson(std.testing.allocator, value)).?;
    defer action.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Rename", action.label);
    try std.testing.expectEqualStrings("editor.action.inlineSuggest.renameSymbol", action.command.id);
    try std.testing.expectEqualStrings("Rename", action.command.title);
    try std.testing.expectEqual(@as(?usize, 3), action.count);
    try std.testing.expectEqualStrings("symbol", action.command.arguments.?.array.items[1].object.get("target").?.string);

    const copied = try action.clone(std.testing.allocator);
    defer copied.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Rename", copied.label);
    try std.testing.expectEqualStrings("source", copied.command.arguments.?.array.items[0].string);
    try std.testing.expectEqual(@as(?usize, 3), copied.count);
}
