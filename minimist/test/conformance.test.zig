//! Replays the shared vectors in `reference/cases.json` through the Zig port.
//!
//! `cases.json` is the authoritative output of the vendored minimist 1.2.8
//! release: `node test/reference/run.mjs` checks the JavaScript implementation
//! against the same file, and this test checks that the Zig port produces the
//! same tree. `convertJson` maps the JSON representation onto the port's typed
//! values; objects are compared by membership, like tape's `deepEqual`.

const std = @import("std");
const minimist = @import("minimist");
const cases = @import("cases.zig");
const Allocator = std.mem.Allocator;

const cases_json = @embedFile("reference/cases.json");

const RawDocument = struct {
    upstream: []const u8,
    cases: []const RawCase,
};

const RawCase = struct {
    name: []const u8,
    argv: []const []const u8,
    options: ?RawOptions = null,
    unknown: ?RawUnknown = null,
    expected: std.json.Value,
    unknownCalls: ?[]const []const u8 = null,
};

const RawOptions = struct {
    boolean: ?std.json.Value = null,
    string: ?[]const []const u8 = null,
    alias: ?std.json.Value = null,
    default: ?std.json.Value = null,
    stopEarly: ?bool = null,
    @"--": ?bool = null,
};

const RawUnknown = struct {
    returns: ?bool = null,
};

test "minimist 1.2.8 shared conformance cases" {
    var document = try std.json.parseFromSlice(RawDocument, std.testing.allocator, cases_json, .{
        .ignore_unknown_fields = true,
    });
    defer document.deinit();

    try std.testing.expectEqualStrings("minimist@1.2.8", document.value.upstream);
    try std.testing.expect(document.value.cases.len >= 40);

    for (document.value.cases) |case| {
        try runCase(case);
    }
}

fn runCase(case: RawCase) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var options = try buildOptions(allocator, case.options);

    var recorder = cases.UnknownRecorder.init(
        std.testing.allocator,
        if (case.unknown) |unknown| (unknown.returns orelse false) else false,
    );
    defer recorder.deinit();
    if (case.unknown != null) options.unknown_context = recorder.unknown();

    var parsed = try minimist.parse(std.testing.allocator, case.argv, options);
    defer parsed.deinit();

    const expected = try cases.convertJson(allocator, case.expected);
    try cases.expectValueTree(case.name, parsed.value(), expected);
    try recorder.expectCalls(case.unknownCalls orelse &.{});
}

fn buildOptions(allocator: Allocator, raw: ?RawOptions) !minimist.Options {
    var options = minimist.Options{};
    const raw_options = raw orelse return options;

    if (raw_options.boolean) |boolean_value| {
        switch (boolean_value) {
            .bool => |all| options.all_boolean = all,
            .string => |single| options.boolean = try stringList(allocator, .{ .string = single }),
            .array => |array| {
                const list = try allocator.alloc([]const u8, array.items.len);
                for (array.items, 0..) |item, index| {
                    list[index] = switch (item) {
                        .string => |string| try allocator.dupe(u8, string),
                        else => return error.InvalidCase,
                    };
                }
                options.boolean = list;
            },
            else => return error.InvalidCase,
        }
    }
    if (raw_options.string) |strings| {
        const list = try allocator.alloc([]const u8, strings.len);
        for (strings, 0..) |string, index| list[index] = try allocator.dupe(u8, string);
        options.string = list;
    }
    if (raw_options.alias) |alias_value| {
        if (alias_value != .object) return error.InvalidCase;
        var aliases: std.ArrayList(minimist.Alias) = .empty;
        var iterator = alias_value.object.iterator();
        while (iterator.next()) |entry| {
            try aliases.append(allocator, .{
                .name = try allocator.dupe(u8, entry.key_ptr.*),
                .aliases = try stringList(allocator, entry.value_ptr.*),
            });
        }
        options.alias = try aliases.toOwnedSlice(allocator);
    }
    if (raw_options.default) |default_value| {
        if (default_value != .object) return error.InvalidCase;
        var defaults: std.ArrayList(minimist.Default) = .empty;
        var iterator = default_value.object.iterator();
        while (iterator.next()) |entry| {
            try defaults.append(allocator, .{
                .key = try allocator.dupe(u8, entry.key_ptr.*),
                .value = try cases.convertJson(allocator, entry.value_ptr.*),
            });
        }
        options.default = try defaults.toOwnedSlice(allocator);
    }
    if (raw_options.stopEarly) |stop_early| options.stop_early = stop_early;
    if (raw_options.@"--") |double_dash| options.double_dash = double_dash;
    return options;
}

fn stringList(allocator: Allocator, value: std.json.Value) ![]const []const u8 {
    return switch (value) {
        .string => |string| blk: {
            const list = try allocator.alloc([]const u8, 1);
            list[0] = try allocator.dupe(u8, string);
            break :blk list;
        },
        .array => |array| blk: {
            const list = try allocator.alloc([]const u8, array.items.len);
            for (array.items, 0..) |item, index| {
                list[index] = switch (item) {
                    .string => |string| try allocator.dupe(u8, string),
                    else => return error.InvalidCase,
                };
            }
            break :blk list;
        },
        else => error.InvalidCase,
    };
}
