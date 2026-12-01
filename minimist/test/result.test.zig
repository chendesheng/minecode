// Integration coverage for the `Parsed` helpers used by the argv port.
const std = @import("std");
const minimist = @import("minimist");
const cases = @import("cases.zig");

test "result accessors, positionals and top-level keys" {
    var parsed = try minimist.parse(
        std.testing.allocator,
        &.{ "file.txt", "--name", "John", "--no-flag", "--", "tail.txt" },
        .{},
    );
    defer parsed.deinit();

    try std.testing.expectEqualStrings("John", parsed.get("name").?.string);
    try std.testing.expect(!parsed.get("flag").?.boolean);
    try std.testing.expect(parsed.get("missing") == null);
    try std.testing.expect(!parsed.value().isArray());
    try std.testing.expect(parsed.get("_").?.isArray());

    const positionals = try parsed.positionals(std.testing.allocator);
    defer {
        for (positionals) |positional| std.testing.allocator.free(positional);
        std.testing.allocator.free(positionals);
    }
    try std.testing.expectEqual(@as(usize, 2), positionals.len);
    try std.testing.expectEqualStrings("file.txt", positionals[0]);
    try std.testing.expectEqualStrings("tail.txt", positionals[1]);

    const keys = try parsed.topLevelKeys(std.testing.allocator);
    defer {
        for (keys) |key| std.testing.allocator.free(key);
        std.testing.allocator.free(keys);
    }
    try std.testing.expectEqual(@as(usize, 3), keys.len);
    try std.testing.expectEqualStrings("_", keys[0]);
    try std.testing.expectEqualStrings("name", keys[1]);
    try std.testing.expectEqualStrings("flag", keys[2]);
}

test "setBoolean replaces and appends without alias propagation" {
    var parsed = try minimist.parse(
        std.testing.allocator,
        &.{"--no-sandbox"},
        .{
            .boolean = &.{"no-sandbox"},
            .alias = &.{.{ .name = "no-sandbox", .aliases = &.{"sandbox"} }},
        },
    );
    defer parsed.deinit();

    try std.testing.expect(!parsed.get("no-sandbox").?.boolean);
    try std.testing.expect(!parsed.get("sandbox").?.boolean);

    try parsed.setBoolean("no-sandbox", true);
    try std.testing.expect(parsed.get("no-sandbox").?.boolean);
    // A plain property assignment does not touch aliases.
    try std.testing.expect(!parsed.get("sandbox").?.boolean);

    try parsed.setBoolean("added", true);
    try std.testing.expect(parsed.get("added").?.boolean);
    try std.testing.expectEqual(@as(usize, 4), parsed.object().count());
}

test "aliases are applied to names and to every transitive member" {
    var parsed = try minimist.parse(
        std.testing.allocator,
        &.{ "--zoom", "55" },
        .{ .alias = &.{.{ .name = "z", .aliases = &.{ "zm", "zoom" } }} },
    );
    defer parsed.deinit();

    try std.testing.expectEqual(@as(f64, 55), parsed.get("z").?.number);
    try std.testing.expectEqual(@as(f64, 55), parsed.get("zm").?.number);
    try std.testing.expectEqual(@as(f64, 55), parsed.get("zoom").?.number);
}

test "value defaults and aliases are copied into the result arena" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const list = try allocator.alloc(minimist.Value, 2);
    list[0] = .{ .number = 1 };
    list[1] = .{ .string = "two" };

    const object = try allocator.create(minimist.Object);
    object.* = .{};
    try object.entries.append(allocator, .{ .key = "a", .value = .{ .number = 1 } });

    var parsed = try minimist.parse(std.testing.allocator, &.{}, .{
        .default = &.{
            .{ .key = "list", .value = .{ .array = list } },
            .{ .key = "obj", .value = .{ .object = object } },
        },
        .alias = &.{.{ .name = "list", .aliases = &.{"items"} }},
    });
    defer parsed.deinit();

    try cases.expectValue("defaults", parsed.value(),
        \\{"_":[],"list":[1,"two"],"items":[1,"two"],"obj":{"a":1}}
    );

    // The returned tree must not share the caller's mutable slices.
    list[0] = .{ .number = 99 };
    try std.testing.expectEqual(@as(f64, 1), parsed.get("list").?.array[0].number);
}

test "the simple unknown function pointer form is honoured" {
    const Callback = struct {
        fn unknown(arg: []const u8) bool {
            return std.mem.eql(u8, arg, "--known");
        }
    };

    var parsed = try minimist.parse(
        std.testing.allocator,
        &.{ "--known", "--dropped" },
        .{ .unknown = Callback.unknown },
    );
    defer parsed.deinit();

    try cases.expectValue("simple unknown", parsed.value(),
        \\{"_":[],"known":true}
    );
}
