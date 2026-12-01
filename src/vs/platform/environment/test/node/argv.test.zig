// Port of `src/vs/platform/environment/test/node/argv.test.ts`.
//
// The TypeScript suite compares whole objects with `deepStrictEqual`; the Zig
// port compares the same declared fields by name, including the implicit
// `false` values minimist produces for every declared boolean.
const std = @import("std");
const argv = @import("../../node/argv.zig");
const helper = @import("../../node/argvHelper.zig");
const Entry = argv.Entry;
const Option = argv.Option;

fn o(description: []const u8, option_type: argv.OptionType) Option {
    return .{ .type = option_type, .description = description };
}

fn c(description: []const u8, options: []const Entry) argv.Subcommand {
    return .{ .description = description, .options = options };
}

const Expected = union(enum) {
    boolean: bool,
    string: []const u8,
    strings: []const []const u8,
};

const Field = struct { id: []const u8, value: Expected };

fn expectField(parsed: *const argv.Parsed, field: Field) !void {
    if (std.mem.eql(u8, field.id, "_")) {
        const expected = switch (field.value) {
            .strings => |list| list,
            else => return error.InvalidExpectation,
        };
        try expectStringSlices(expected, parsed.positionals);
        return;
    }
    const actual = parsed.get(field.id) orelse return error.MissingField;
    switch (field.value) {
        .boolean => |expected| {
            try std.testing.expect(actual == .boolean);
            try std.testing.expectEqual(expected, actual.boolean);
        },
        .string => |expected| {
            try std.testing.expect(actual == .string);
            try std.testing.expectEqualStrings(expected, actual.string);
        },
        .strings => |expected| {
            try std.testing.expect(actual == .strings);
            try expectStringSlices(expected, actual.strings);
        },
    }
}

fn expectStringSlices(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_item, actual_item| {
        try std.testing.expectEqualStrings(expected_item, actual_item);
    }
}

fn expectParsed(parsed: *const argv.Parsed, fields: []const Field) !void {
    var expected_count: usize = 0;
    for (fields) |field| if (!std.mem.eql(u8, field.id, "_")) {
        expected_count += 1;
    };
    try std.testing.expectEqual(expected_count, parsed.values.count());
    for (fields) |field| try expectField(parsed, field);
}

const RecordingReporter = struct {
    allocator: std.mem.Allocator,
    result: *std.array_list.Managed([]const u8),
    prefix: []const u8,
    children: std.array_list.Managed(*RecordingReporter),

    fn create(allocator: std.mem.Allocator, result: *std.array_list.Managed([]const u8), prefix: []const u8) !*RecordingReporter {
        const self = try allocator.create(RecordingReporter);
        self.* = .{
            .allocator = allocator,
            .result = result,
            .prefix = prefix,
            .children = std.array_list.Managed(*RecordingReporter).init(allocator),
        };
        return self;
    }

    fn deinit(self: *RecordingReporter) void {
        for (self.children.items) |child| {
            child.deinit();
            self.allocator.destroy(child);
        }
        self.children.deinit();
    }

    fn record(self: *RecordingReporter, comptime fmt: []const u8, args: anytype) !void {
        try self.result.append(try std.fmt.allocPrint(self.allocator, fmt, args));
    }

    fn onDeprecated(context: *anyopaque, id: []const u8, message: []const u8) void {
        _ = message;
        const self: *RecordingReporter = @ptrCast(@alignCast(context));
        self.record("{s}onDeprecatedOption {s}", .{ self.prefix, id }) catch {};
    }

    fn onUnknown(context: *anyopaque, id: []const u8) void {
        const self: *RecordingReporter = @ptrCast(@alignCast(context));
        self.record("{s}onUnknownOption {s}", .{ self.prefix, id }) catch {};
    }

    fn onEmpty(context: *anyopaque, id: []const u8) void {
        const self: *RecordingReporter = @ptrCast(@alignCast(context));
        self.record("{s}onEmptyValue {s}", .{ self.prefix, id }) catch {};
    }

    fn onMultiple(context: *anyopaque, id: []const u8, used: []const u8) void {
        const self: *RecordingReporter = @ptrCast(@alignCast(context));
        self.record("{s}onMultipleValues {s} {s}", .{ self.prefix, id, used }) catch {};
    }

    fn getSub(context: *anyopaque, command: []const u8) ?argv.ErrorReporter {
        const self: *RecordingReporter = @ptrCast(@alignCast(context));
        const prefix = std.fmt.allocPrint(self.allocator, "{s}{s}-", .{ self.prefix, command }) catch return null;
        const child = RecordingReporter.create(self.allocator, self.result, prefix) catch return null;
        self.children.append(child) catch return null;
        return child.reporter();
    }

    fn reporter(self: *RecordingReporter) argv.ErrorReporter {
        return .{
            .context = self,
            .on_deprecated_option = onDeprecated,
            .on_unknown_option = onUnknown,
            .on_empty_value = onEmpty,
            .on_multiple_values = onMultiple,
            .get_subcommand_reporter = getSub,
        };
    }
};

fn assertParse(
    options: []const Entry,
    input: []const []const u8,
    expected_fields: []const Field,
    expected_errors: []const []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var reporter_result = std.array_list.Managed([]const u8).init(arena.allocator());
    const recorder = try RecordingReporter.create(arena.allocator(), &reporter_result, "");
    const parsed = try argv.parseArgs(arena.allocator(), input, options, recorder.reporter());
    try expectParsed(&parsed, expected_fields);
    try expectStringSlices(expected_errors, reporter_result.items);
}

test "formatOptions: text should display small columns correctly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const single = [_]Entry{argv.string("add", .{ .description = "bar" })};
    try expectStringSlices(&.{"  --add        bar"}, try argv.formatOptions(allocator, &single, 80));

    const multiple = [_]Entry{
        argv.string("add", .{ .description = "bar" }),
        argv.string("wait", .{ .description = "ba" }),
        argv.string("trace", .{ .description = "b" }),
    };
    try expectStringSlices(
        &.{ "  --add        bar", "  --wait       ba", "  --trace      b" },
        try argv.formatOptions(allocator, &multiple, 80),
    );
}

test "formatOptions: text should wrap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const table = [_]Entry{argv.string("add", .{ .description = "bar bar bar bar bar bar bar bar bar " })};
    try expectStringSlices(
        &.{ "  --add        bar bar bar bar bar bar", "               bar bar bar" },
        try argv.formatOptions(allocator, &table, 40),
    );
}

test "formatOptions: text should revert to the condensed view when the terminal is too narrow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const table = [_]Entry{argv.string("add", .{ .description = "bar bar bar bar bar bar bar bar bar " })};
    try expectStringSlices(
        &.{ "  --add", "      bar bar bar bar bar bar bar bar bar " },
        try argv.formatOptions(allocator, &table, 30),
    );
}

test "formatOptions: addArg" {
    const allocator = std.testing.allocator;
    var list = std.array_list.Managed([]const u8).init(allocator);
    defer list.deinit();
    try helper.addArg(&list, &.{"foo"});
    try expectStringSlices(&.{"foo"}, list.items);
    try helper.addArg(&list, &.{"bar"});
    try expectStringSlices(&.{ "foo", "bar" }, list.items);

    var wait = std.array_list.Managed([]const u8).init(allocator);
    defer wait.deinit();
    try wait.append("--wait");
    try helper.addArg(&wait, &.{"bar"});
    try expectStringSlices(&.{ "--wait", "bar" }, wait.items);

    var marked = std.array_list.Managed([]const u8).init(allocator);
    defer marked.deinit();
    try marked.appendSlice(&.{ "--wait", "--", "--foo" });
    try helper.addArg(&marked, &.{"bar"});
    try expectStringSlices(&.{ "--wait", "bar", "--", "--foo" }, marked.items);

    var only_marker = std.array_list.Managed([]const u8).init(allocator);
    defer only_marker.deinit();
    try only_marker.appendSlice(&.{ "--", "--foo" });
    try helper.addArg(&only_marker, &.{"bar"});
    try expectStringSlices(&.{ "bar", "--", "--foo" }, only_marker.items);
}

test "formatOptions: subcommands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const test_options = [_]Entry{argv.string("add", .{ .description = "A test command option" })};
    const table = [_]Entry{argv.command("testcmd", "A test command", &test_options)};
    try expectStringSlices(
        &.{ "  --testcmd", "      A test command" },
        try argv.formatOptions(allocator, &table, 30),
    );
}

test "parseArgs: --no-KEY with boolean no-KEY and string KEY does not trigger empty value error" {
    const options = [_]Entry{
        argv.flag("no-proxy-server", .{}),
        argv.string("proxy-server", .{}),
        argv.strings("_", .{}),
    };
    try assertParse(&options, &.{"--no-proxy-server"}, &.{
        .{ .id = "no-proxy-server", .value = .{ .boolean = true } },
    }, &.{});
    try assertParse(&options, &.{"--proxy-server=http://proxy.example.com:8080"}, &.{
        .{ .id = "no-proxy-server", .value = .{ .boolean = false } },
        .{ .id = "proxy-server", .value = .{ .string = "http://proxy.example.com:8080" } },
    }, &.{});
    try assertParse(&options, &.{ "--no-proxy-server", "--proxy-server=http://proxy.example.com:8080" }, &.{
        .{ .id = "no-proxy-server", .value = .{ .boolean = true } },
        .{ .id = "proxy-server", .value = .{ .string = "http://proxy.example.com:8080" } },
    }, &.{});
    try assertParse(&options, &.{}, &.{
        .{ .id = "no-proxy-server", .value = .{ .boolean = false } },
    }, &.{});
}

test "parseArgs: --no-KEY with boolean no-KEY correctly sets the value to true" {
    const options = [_]Entry{
        argv.flag("no-foo", .{}),
        argv.strings("_", .{}),
    };
    try assertParse(&options, &.{"--no-foo"}, &.{
        .{ .id = "no-foo", .value = .{ .boolean = true } },
    }, &.{});
    try assertParse(&options, &.{}, &.{
        .{ .id = "no-foo", .value = .{ .boolean = false } },
    }, &.{});
}

test "parseArgs: subcommands" {
    const options1 = [_]Entry{
        argv.command("testcmd", "A test command", &[_]Entry{
            argv.string("testArg", .{ .description = "A test command option" }),
            argv.strings("_", .{}),
        }),
        argv.strings("_", .{}),
    };
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var errors = std.array_list.Managed([]const u8).init(arena.allocator());
        const recorder = try RecordingReporter.create(arena.allocator(), &errors, "");
        const parsed = try argv.parseArgs(arena.allocator(), &.{ "testcmd", "--testArg=foo" }, &options1, recorder.reporter());
        try std.testing.expectEqualStrings("testcmd", parsed.subcommand.?);
        try std.testing.expectEqual(@as(usize, 0), parsed.positionals.len);
        try std.testing.expectEqual(@as(usize, 0), parsed.values.count());
        const sub = parsed.subcommand_values.?;
        try std.testing.expectEqualStrings("foo", sub.getString("testArg").?);
        try std.testing.expectEqual(@as(usize, 0), errors.items.len);
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var errors = std.array_list.Managed([]const u8).init(arena.allocator());
        const recorder = try RecordingReporter.create(arena.allocator(), &errors, "");
        _ = try argv.parseArgs(arena.allocator(), &.{ "testcmd", "--testArg=foo", "--testX" }, &options1, recorder.reporter());
        try expectStringSlices(&.{"testcmd-onUnknownOption testX"}, errors.items);
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var errors = std.array_list.Managed([]const u8).init(arena.allocator());
        const recorder = try RecordingReporter.create(arena.allocator(), &errors, "");
        const parsed = try argv.parseArgs(arena.allocator(), &.{ "--testArg=foo", "testcmd", "--testX" }, &options1, recorder.reporter());
        try std.testing.expectEqualStrings("foo", parsed.subcommand_values.?.getString("testArg").?);
        try expectStringSlices(&.{"testcmd-onUnknownOption testX"}, errors.items);
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var errors = std.array_list.Managed([]const u8).init(arena.allocator());
        const recorder = try RecordingReporter.create(arena.allocator(), &errors, "");
        const parsed = try argv.parseArgs(arena.allocator(), &.{ "--testArg=foo", "testcmd" }, &options1, recorder.reporter());
        try std.testing.expectEqualStrings("foo", parsed.subcommand_values.?.getString("testArg").?);
        try std.testing.expectEqual(@as(usize, 0), errors.items.len);
    }
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var errors = std.array_list.Managed([]const u8).init(arena.allocator());
        const recorder = try RecordingReporter.create(arena.allocator(), &errors, "");
        const parsed = try argv.parseArgs(arena.allocator(), &.{ "--testArg", "foo", "testcmd" }, &options1, recorder.reporter());
        try std.testing.expectEqualStrings("foo", parsed.subcommand_values.?.getString("testArg").?);
        try std.testing.expectEqual(@as(usize, 0), errors.items.len);
    }

    const options2 = [_]Entry{
        argv.command("testcmd", "A test command", &[_]Entry{
            argv.string("testArg", .{ .description = "A test command option" }),
        }),
        argv.flag("testX", .{ .global = true, .description = "" }),
        argv.strings("_", .{}),
    };
    {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var errors = std.array_list.Managed([]const u8).init(arena.allocator());
        const recorder = try RecordingReporter.create(arena.allocator(), &errors, "");
        const parsed = try argv.parseArgs(arena.allocator(), &.{ "testcmd", "--testArg=foo", "--testX" }, &options2, recorder.reporter());
        const sub = parsed.subcommand_values.?;
        try std.testing.expectEqualStrings("foo", sub.getString("testArg").?);
        try std.testing.expect(sub.getBool("testX"));
        try std.testing.expectEqual(@as(usize, 0), errors.items.len);
    }
}

test "parseArgs: string lists, repeated string values, empty values and unknown options" {
    const options = [_]Entry{
        argv.strings("install-extension", .{ .args = &.{"ext-id"} }),
        argv.string("category", .{ .allow_empty_value = true }),
        argv.string("logsPath", .{}),
        argv.flag("force", .{}),
        argv.strings("_", .{}),
    };
    try assertParse(&options, &.{ "--install-extension", "a.b", "--install-extension", "c.d", "--install-extension", "e.f@1.2.3" }, &.{
        .{ .id = "install-extension", .value = .{ .strings = &.{ "a.b", "c.d", "e.f@1.2.3" } } },
        .{ .id = "force", .value = .{ .boolean = false } },
    }, &.{});

    // A repeated string option takes the last value and reports it.
    try assertParse(&options, &.{ "--logsPath", "a", "--logsPath", "b" }, &.{
        .{ .id = "logsPath", .value = .{ .string = "b" } },
        .{ .id = "force", .value = .{ .boolean = false } },
    }, &.{"onMultipleValues logsPath b"});

    // allowEmptyValue keeps the empty string; a regular string drops it.
    try assertParse(&options, &.{ "--category", "", "--logsPath", "" }, &.{
        .{ .id = "category", .value = .{ .string = "" } },
        .{ .id = "force", .value = .{ .boolean = false } },
    }, &.{"onEmptyValue logsPath"});

    try assertParse(&options, &.{ "file", "--unknown" }, &.{
        .{ .id = "force", .value = .{ .boolean = false } },
        .{ .id = "_", .value = .{ .strings = &.{"file"} } },
    }, &.{"onUnknownOption unknown"});
}

test "parseArgs: aliases and grouped short flags" {
    const options = [_]Entry{
        argv.flag("force", .{ .alias = "f" }),
        argv.flag("verbose", .{ .alias = "v" }),
        argv.string("user-data-dir", .{ .alias = "u" }),
        argv.strings("_", .{}),
    };
    try assertParse(&options, &.{ "-fv", "--user-data-dir", "/tmp/x" }, &.{
        .{ .id = "force", .value = .{ .boolean = true } },
        .{ .id = "verbose", .value = .{ .boolean = true } },
        .{ .id = "user-data-dir", .value = .{ .string = "/tmp/x" } },
    }, &.{});
    try assertParse(&options, &.{"-u=/tmp/y"}, &.{
        .{ .id = "force", .value = .{ .boolean = false } },
        .{ .id = "verbose", .value = .{ .boolean = false } },
        .{ .id = "user-data-dir", .value = .{ .string = "/tmp/y" } },
    }, &.{});
}

test "parseArgs: deprecated option spellings" {
    const options = [_]Entry{
        argv.string("extensions-dir", .{ .deprecates = &.{"extensionHomePath"}, .description = "Set the root path for extensions." }),
        argv.strings("_", .{}),
    };
    try assertParse(&options, &.{ "--extensionHomePath", "/tmp/ext" }, &.{
        .{ .id = "extensions-dir", .value = .{ .string = "/tmp/ext" } },
    }, &.{"onDeprecatedOption extensionHomePath"});
}

test "parseArgs: end-of-arguments terminator" {
    const options = [_]Entry{
        argv.flag("wait", .{ .alias = "w" }),
        argv.strings("_", .{}),
    };
    try assertParse(&options, &.{ "--wait", "--", "--not-an-option", "-x" }, &.{
        .{ .id = "wait", .value = .{ .boolean = true } },
        .{ .id = "_", .value = .{ .strings = &.{ "--not-an-option", "-x" } } },
    }, &.{});
}
