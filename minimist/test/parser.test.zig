// Unit coverage for the parser internals, exercised through the public API.
const std = @import("std");
const minimist = @import("minimist");
const cases = @import("cases.zig");

test "number detection follows the upstream regular expressions" {
    const numbers = [_][]const u8{
        "0",   "1234", "5.",   ".5",   "+5",         "-5",
        "1e7", "1e-7", "1e+7", "5.67", "0xdeadbeef", "0XDEAD",
    };
    for (numbers) |number| try std.testing.expect(minimist.isNumberString(number));

    const strings = [_][]const u8{
        "",    "  ",  "10f", "1E7", "-0x10", "0x",
        "abc", "5 .", "1e",  "1e+", "--5",
    };
    for (strings) |string| try std.testing.expect(!minimist.isNumberString(string));
}

test "short attached values use the upstream unanchored numeric suffix" {
    // `/-?\d+(\.\d*)?(e-?\d+)?$/` has no start anchor, so any numeric suffix
    // turns the rest of the short flag into a value.
    try cases.expectArgv(&.{"-n-5"}, .{},
        \\{"n":-5,"_":[]}
    );
    try cases.expectArgv(&.{"-xabc123"}, .{},
        \\{"x":"abc123","_":[]}
    );
    // `10f` does not end in a number, so the letters stay grouped flags.
    try cases.expectArgv(&.{"-x10f"}, .{},
        \\{"x":true,"1":true,"0":true,"f":true,"_":[]}
    );
}

test "toStrings formats values like JavaScript String()" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try expectStrings(allocator, &.{"--n=789"}, &.{"789"});
    try expectStrings(allocator, &.{"--n=5.67"}, &.{"5.67"});
    try expectStrings(allocator, &.{"--n=1e7"}, &.{"10000000"});
    try expectStrings(allocator, &.{"--n=1e21"}, &.{"1e+21"});
    try expectStrings(allocator, &.{"--n=1e-7"}, &.{"1e-7"});
    try expectStrings(allocator, &.{"--n=-0"}, &.{"0"});
    try expectStrings(allocator, &.{"--b"}, &.{"true"});
    try expectStrings(allocator, &.{ "--a", "x", "--a", "y" }, &.{ "x", "y" });

    var defaulted = try minimist.parse(
        std.testing.allocator,
        &.{},
        .{ .default = &.{.{ .key = "n", .value = .null }} },
    );
    defer defaulted.deinit();
    try expectValueStrings(allocator, defaulted.get("n").?, &.{"null"});
}

test "toStrings rejects objects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const object = try allocator.create(minimist.Object);
    object.* = .{};
    var value = try minimist.parse(
        std.testing.allocator,
        &.{},
        .{ .default = &.{.{ .key = "obj", .value = .{ .object = object } }} },
    );
    defer value.deinit();

    try std.testing.expectError(error.UnsupportedValue, value.get("obj").?.toStrings(allocator));
}

fn expectStrings(allocator: std.mem.Allocator, args: []const []const u8, expected: []const []const u8) !void {
    var parsed = try minimist.parse(std.testing.allocator, args, .{});
    defer parsed.deinit();
    const key = if (args.len > 0 and std.mem.startsWith(u8, args[0], "--")) blk: {
        const raw = args[0][2..];
        const end = std.mem.indexOfScalar(u8, raw, '=') orelse raw.len;
        break :blk raw[0..end];
    } else "_";
    try expectValueStrings(allocator, parsed.get(key).?, expected);
}

fn expectValueStrings(allocator: std.mem.Allocator, value: minimist.Value, expected: []const []const u8) !void {
    const strings = try value.toStrings(allocator);
    try std.testing.expectEqual(expected.len, strings.len);
    for (expected, strings) |expected_string, string| {
        try std.testing.expectEqualStrings(expected_string, string);
    }
}
