// Port of KeyedTaskIdentifier and TaskDefinition from
// src/vs/workbench/contrib/tasks/common/tasks.ts.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn createTaskIdentifier(a: Allocator, external: Value, schema: ?Value) ![]const u8 {
    const kind = string(external, "type") orelse return error.InvalidTaskDefinition;
    var literal: std.json.ObjectMap = .empty;
    if (schema) |definition| {
        try literal.put(a, "type", .{ .string = kind });
        const required = field(definition, "required");
        const properties = field(definition, "properties");
        if (properties == .object) for (properties.object.keys(), properties.object.values()) |key, property| {
            const value = field(external, key);
            if (value != .null) {
                try literal.put(a, key, value);
            } else if (contains(required, key)) {
                const fallback = field(property, "default");
                if (fallback != .null) {
                    try literal.put(a, key, fallback);
                } else {
                    const property_type = string(property, "type") orelse return error.MissingTaskProperty;
                    const entry: Value = if (std.mem.eql(u8, property_type, "boolean")) .{ .bool = false } else if (std.mem.eql(u8, property_type, "number") or std.mem.eql(u8, property_type, "integer")) .{ .integer = 0 } else if (std.mem.eql(u8, property_type, "string")) .{ .string = "" } else return error.MissingTaskProperty;
                    try literal.put(a, key, entry);
                }
            }
        };
    } else {
        for (external.object.keys(), external.object.values()) |key, value| {
            if (!std.mem.eql(u8, key, "_key")) try literal.put(a, key, value);
        }
    }
    var result: std.ArrayList(u8) = .empty;
    try sortedStringify(a, &result, .{ .object = literal });
    return try result.toOwnedSlice(a);
}

fn sortedStringify(a: Allocator, out: *std.ArrayList(u8), value: Value) !void {
    const object = if (value == .array) blk: {
        var map: std.json.ObjectMap = .empty;
        for (value.array.items, 0..) |entry, index| {
            try map.put(a, try std.fmt.allocPrint(a, "{d}", .{index}), entry);
        }
        break :blk map;
    } else if (value == .object) value.object else return error.InvalidTaskDefinition;
    const keys = try a.dupe([]const u8, object.keys());
    std.mem.sort([]const u8, keys, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    for (keys) |key| {
        try out.appendSlice(a, key);
        try out.append(a, ',');
        const entry = object.get(key).?;
        switch (entry) {
            .object, .array => try sortedStringify(a, out, entry),
            .string => |text| for (text) |byte| {
                try out.append(a, byte);
                if (byte == ',') try out.append(a, byte);
            },
            else => {
                const text = try std.json.Stringify.valueAlloc(a, entry, .{});
                try out.appendSlice(a, text);
            },
        }
        try out.append(a, ',');
    }
}

pub fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

pub fn string(value: Value, key: []const u8) ?[]const u8 {
    const entry = field(value, key);
    return if (entry == .string) entry.string else null;
}

fn contains(value: Value, key: []const u8) bool {
    if (value != .array) return false;
    for (value.array.items) |entry| if (entry == .string and std.mem.eql(u8, entry.string, key)) return true;
    return false;
}

test "TaskDefinition: sorted key escapes commas and ignores _key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"swift","_key":"ignored","command":"a,b","nested":{"z":5,"a":true}}
    , .{});
    try std.testing.expectEqualStrings("command,a,,b,nested,a,true,z,5,,type,swift,", try createTaskIdentifier(a, value, null));
}

test "TaskDefinition: contributed schema filters properties and fills required defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"build","extra":"ignored","name":"Run"}
    , .{});
    const schema = try std.json.parseFromSliceLeaky(Value, a,
        \\{"type":"build","required":["name","enabled","count"],"properties":{"name":{"type":"string"},"enabled":{"type":"boolean"},"count":{"type":"integer","default":3},"optional":{"type":"string"}}}
    , .{});
    try std.testing.expectEqualStrings("count,3,enabled,false,name,Run,type,build,", try createTaskIdentifier(a, value, schema));
}
