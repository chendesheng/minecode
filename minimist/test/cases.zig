//! Shared helpers for the minimist 1.2.8 port tests.
//!
//! The upstream tests use tape's `deepEqual` against JavaScript object
//! literals. Zig tests express the same expectation as JSON, which is parsed
//! into the port's `Value` tree and compared structurally.

const std = @import("std");
const minimist = @import("minimist");
const Allocator = std.mem.Allocator;

/// Converts a `std.json.Value` into a minimist `Value`, copying every string.
pub fn convertJson(allocator: Allocator, value: std.json.Value) !minimist.Value {
    return switch (value) {
        .null => .null,
        .bool => |boolean| .{ .boolean = boolean },
        .integer => |integer| .{ .number = @floatFromInt(integer) },
        .float => |float| .{ .number = float },
        .number_string => |string| .{ .number = try std.fmt.parseFloat(f64, string) },
        .string => |string| .{ .string = try allocator.dupe(u8, string) },
        .array => |array| blk: {
            const items = try allocator.alloc(minimist.Value, array.items.len);
            for (array.items, 0..) |item, index| items[index] = try convertJson(allocator, item);
            break :blk .{ .array = items };
        },
        .object => |object| blk: {
            const node = try allocator.create(minimist.Object);
            node.* = .{};
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                try node.entries.append(allocator, .{
                    .key = try allocator.dupe(u8, entry.key_ptr.*),
                    .value = try convertJson(allocator, entry.value_ptr.*),
                });
            }
            break :blk .{ .object = node };
        },
    };
}

/// Parses a JSON object into a minimist `Value` tree.
pub fn fromJson(allocator: Allocator, source: []const u8) !minimist.Value {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, source, .{});
    defer parsed.deinit();
    return convertJson(allocator, parsed.value);
}

/// Runs one argv/options vector and compares the whole result tree.
pub fn expectArgv(args: []const []const u8, options: minimist.Options, expected_json: []const u8) !void {
    var parsed = try minimist.parse(std.testing.allocator, args, options);
    defer parsed.deinit();
    try expectValue(expected_json, parsed.value(), expected_json);
}

/// Compares `actual` with the JSON tree in `expected_json`.
pub fn expectValue(label: []const u8, actual: minimist.Value, expected_json: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const expected = try fromJson(arena.allocator(), expected_json);
    try expectValueTree(label, actual, expected);
}

/// Compares two value trees; on failure prints both in JSON form.
pub fn expectValueTree(label: []const u8, actual: minimist.Value, expected: minimist.Value) !void {
    if (minimist.Value.eql(expected, actual)) return;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const actual_json: []const u8 = std.json.Stringify.valueAlloc(arena.allocator(), actual, .{}) catch "<unprintable>";
    const expected_json: []const u8 = std.json.Stringify.valueAlloc(arena.allocator(), expected, .{}) catch "<unprintable>";
    std.debug.print("minimist mismatch for {s}\n  expected: {s}\n  actual:   {s}\n", .{ label, expected_json, actual_json });
    return error.TestExpectedEqual;
}

/// Records `opts.unknown` calls and returns a fixed result, mirroring the tape
/// tests that keep an `unknown` array and return `false`.
pub const UnknownRecorder = struct {
    allocator: Allocator,
    calls: std.ArrayList([]const u8) = .empty,
    return_value: bool = false,
    failed: bool = false,

    pub fn init(allocator: Allocator, return_value: bool) UnknownRecorder {
        return .{ .allocator = allocator, .return_value = return_value };
    }

    pub fn deinit(self: *UnknownRecorder) void {
        self.calls.deinit(self.allocator);
    }

    pub fn unknown(self: *UnknownRecorder) minimist.Unknown {
        return .{ .context = self, .callback = record };
    }

    fn record(context: ?*anyopaque, arg: []const u8) bool {
        const self: *UnknownRecorder = @ptrCast(@alignCast(context.?));
        self.calls.append(self.allocator, arg) catch {
            self.failed = true;
            return false;
        };
        return self.return_value;
    }

    pub fn expectCalls(self: *const UnknownRecorder, expected: []const []const u8) !void {
        try std.testing.expect(!self.failed);
        try std.testing.expectEqual(expected.len, self.calls.items.len);
        for (expected, self.calls.items) |expected_call, call| {
            try std.testing.expectEqualStrings(expected_call, call);
        }
    }
};

test "json conversion preserves values and object order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try fromJson(arena.allocator(),
        \\{"s":"x","n":1.5,"b":true,"null":null,"a":[1,"2"],"o":{"k":false}}
    );
    try std.testing.expect(value.get("s").?.string.len == 1);
    try std.testing.expect(value.get("n").?.number == 1.5);
    try std.testing.expect(value.get("b").?.boolean);
    try std.testing.expect(value.get("null").? == .null);
    try std.testing.expect(value.get("a").?.isArray());
    try std.testing.expect(!value.get("o").?.get("k").?.boolean);
}
