// Portable DTO contracts from src/vs/workbench/contrib/testing/common/testTypes.ts.
const std = @import("std");
pub const Value = std.json.Value;
pub const TestResultState = enum(u8) { unset = 0, queued = 1, running = 2, passed = 3, failed = 4, skipped = 5, errored = 6 };
pub const TestRunProfileBitset = enum(u8) { run = 2, debug = 4, coverage = 8 };
pub const TestDiffOpType = enum(u8) { add = 0, update, document_synced, remove, increment_pending_ext_hosts, retire, add_tag, remove_tag };
pub const TestItemExpandState = enum(u8) { not_expandable = 0, expandable, busy_expanding, expanded };

pub fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
pub fn string(value: Value, key: []const u8) ?[]const u8 {
    const entry = field(value, key);
    return if (entry == .string) entry.string else null;
}
pub fn integer(value: Value, key: []const u8) ?i64 {
    const entry = field(value, key);
    return if (entry == .integer) entry.integer else null;
}
pub fn boolean(value: Value, key: []const u8) ?bool {
    const entry = field(value, key);
    return if (entry == .bool) entry.bool else null;
}

pub fn clone(a: std.mem.Allocator, value: Value) !Value {
    return switch (value) {
        .string => |text| .{ .string = try a.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try a.dupe(u8, text) },
        .object => |object| blk: {
            var result: std.json.ObjectMap = .empty;
            for (object.keys(), object.values()) |key, entry| try result.put(a, try a.dupe(u8, key), try clone(a, entry));
            break :blk .{ .object = result };
        },
        .array => |array| blk: {
            var result = std.json.Array.init(a);
            for (array.items) |entry| try result.append(try clone(a, entry));
            break :blk .{ .array = result };
        },
        else => value,
    };
}
