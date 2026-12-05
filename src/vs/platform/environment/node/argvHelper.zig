// Port of `src/vs/platform/environment/node/argvHelper.ts`.
//
// `parseMainProcessArgv`/`parseCLIProcessProcessArgv` include Electron
// launcher-path stripping that has no terminal equivalent; Minecode strips its
// own executable before calling `parseAndValidate`. `addArg` keeps the
// upstream `--`-marker rule. Warnings go to the supplied writer instead of
// `console.warn`, and the unknown-option text drops the Electron/Chromium
// forwarding clause because Minecode does not forward unknown switches.
const std = @import("std");
const Allocator = std.mem.Allocator;
const argv = @import("argv.zig");
const common = @import("../common/argv.zig");

pub const goto_validation_message = "Arguments in `--goto` mode should be in the format of `FILE(:LINE(:CHARACTER))`.";

const WarningContext = struct {
    allocator: Allocator,
    writer: ?*std.Io.Writer,
    command: ?[]const u8 = null,
    children: std.ArrayListUnmanaged(*WarningContext) = .empty,

    fn deinit(self: *WarningContext) void {
        for (self.children.items) |child| {
            child.deinit();
            self.allocator.destroy(child);
        }
        self.children.deinit(self.allocator);
    }
};

fn report(context: *anyopaque, comptime fmt: []const u8, args: anytype) void {
    const state: *WarningContext = @ptrCast(@alignCast(context));
    const writer = state.writer orelse return;
    writer.print(fmt, args) catch {};
    writer.print("\n", .{}) catch {};
}

fn isNativeCliCommand(command: []const u8) bool {
    for (argv.NATIVE_CLI_COMMANDS) |known| if (std.mem.eql(u8, known, command)) return true;
    return false;
}

fn onUnknownOption(context: *anyopaque, id: []const u8) void {
    const state: *WarningContext = @ptrCast(@alignCast(context));
    if (state.command) |command| {
        if (isNativeCliCommand(command)) return;
        report(context, "Warning: '{s}' is not in the list of known options for subcommand '{s}'", .{ id, command });
        return;
    }
    report(context, "Warning: '{s}' is not in the list of known options.", .{id});
}

fn onMultipleValues(context: *anyopaque, id: []const u8, used_value: []const u8) void {
    report(context, "Option '{s}' is defined more than once. Using value '{s}'.", .{ id, used_value });
}

fn onEmptyValue(context: *anyopaque, id: []const u8) void {
    report(context, "Option '{s}' requires a non empty value. Ignoring the option.", .{id});
}

fn onDeprecatedOption(context: *anyopaque, deprecated_id: []const u8, message: []const u8) void {
    report(context, "Option '{s}' is deprecated: {s}", .{ deprecated_id, message });
}

fn getSubcommandReporter(context: *anyopaque, command: []const u8) ?argv.ErrorReporter {
    const state: *WarningContext = @ptrCast(@alignCast(context));
    const child = state.allocator.create(WarningContext) catch return null;
    child.* = .{
        .allocator = state.allocator,
        .writer = state.writer,
        .command = command,
    };
    state.children.append(state.allocator, child) catch {
        state.allocator.destroy(child);
        return null;
    };
    return .{
        .context = child,
        .on_unknown_option = onUnknownOption,
        .on_multiple_values = onMultipleValues,
        .on_empty_value = onEmptyValue,
        .on_deprecated_option = onDeprecatedOption,
        .get_subcommand_reporter = getSubcommandReporter,
    };
}

fn reporterFor(context: *WarningContext) argv.ErrorReporter {
    return .{
        .context = context,
        .on_unknown_option = onUnknownOption,
        .on_multiple_values = onMultipleValues,
        .on_empty_value = onEmptyValue,
        .on_deprecated_option = onDeprecatedOption,
        .get_subcommand_reporter = getSubcommandReporter,
    };
}

/// Port of `parseAndValidate`: parse the raw argument strings, report the
/// upstream warnings through `warning_writer`, then validate `--goto`
/// operands. Invalid goto syntax returns `error.InvalidGotoArgument`; the
/// caller prints `goto_validation_message` like the CLI's `console.error`.
pub fn parseAndValidate(
    allocator: Allocator,
    args: []const []const u8,
    report_warnings: bool,
    warning_writer: ?*std.Io.Writer,
) !common.NativeParsedArgs {
    var context = WarningContext{ .allocator = allocator, .writer = warning_writer };
    defer context.deinit();

    const reporter: ?argv.ErrorReporter = if (report_warnings) reporterFor(&context) else null;
    var parsed = try argv.parseNativeArgs(allocator, args, reporter);
    errdefer parsed.deinit();

    if (parsed.goto) {
        for (parsed.positionals) |arg| {
            if (!isValidGotoArgument(arg)) return error.InvalidGotoArgument;
        }
    }
    return parsed;
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// Equivalent of upstream's `^(\w:)?[^:]+(:\d*){0,2}:?$` assertion.
pub fn isValidGotoArgument(text: []const u8) bool {
    var index: usize = 0;
    if (text.len >= 2 and isWordChar(text[0]) and text[1] == ':') index = 2;

    const path_start = index;
    while (index < text.len and text[index] != ':') index += 1;
    // `[^:]+`: the path segment must be non-empty and contain no colon. A
    // Windows drive letter consumed above is part of the preceding pattern.
    if (index == path_start) return false;

    var groups: usize = 0;
    while (groups < 2 and index < text.len and text[index] == ':') {
        index += 1;
        while (index < text.len and std.ascii.isDigit(text[index])) index += 1;
        groups += 1;
    }
    // The regex allows one final optional colon after the digit groups.
    if (index < text.len and text[index] == ':') index += 1;
    return index == text.len;
}

/// Port of upstream `addArg`: insert before the `--` marker when present so
/// added switches remain options instead of operands.
pub fn addArg(allocator: std.mem.Allocator, argv_list: *std.ArrayList([]const u8), new_args: []const []const u8) !void {
    var marker: ?usize = null;
    for (argv_list.items, 0..) |item, index| {
        if (std.mem.eql(u8, item, "--")) {
            marker = index;
            break;
        }
    }
    if (marker) |index| {
        try argv_list.insertSlice(allocator, index, new_args);
    } else {
        try argv_list.appendSlice(allocator, new_args);
    }
}

/// Upstream `isLaunchedFromCli`.
pub fn isLaunchedFromCli(environ: *const std.process.Environ.Map) bool {
    const value = environ.get("VSCODE_CLI") orelse return false;
    return std.mem.eql(u8, value, "1");
}

test "argvHelper: goto validation matches the upstream assertion" {
    try std.testing.expect(isValidGotoArgument("file"));
    try std.testing.expect(isValidGotoArgument("file:12"));
    try std.testing.expect(isValidGotoArgument("file:12:3"));
    try std.testing.expect(isValidGotoArgument("file:"));
    try std.testing.expect(isValidGotoArgument("file::"));
    try std.testing.expect(isValidGotoArgument("C:\\file.txt:12:3"));
    try std.testing.expect(isValidGotoArgument("/dir/file"));
    try std.testing.expect(isValidGotoArgument("a:b"));

    try std.testing.expect(!isValidGotoArgument(""));
    try std.testing.expect(!isValidGotoArgument(":12"));
    try std.testing.expect(!isValidGotoArgument("file:12a"));
    try std.testing.expect(!isValidGotoArgument("file:1:2:3:4"));
    try std.testing.expect(!isValidGotoArgument("dir/file:line"));
}

test "argvHelper: addArg inserts before the end-of-arguments marker" {
    const allocator = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(allocator);
    try addArg(allocator, &list, &.{"bar"});
    try std.testing.expectEqualSlices([]const u8, &.{"bar"}, list.items);
    try addArg(allocator, &list, &.{"baz"});
    try std.testing.expectEqualSlices([]const u8, &.{ "bar", "baz" }, list.items);

    var marked: std.ArrayList([]const u8) = .empty;
    defer marked.deinit(allocator);
    try marked.appendSlice(allocator, &.{ "--wait", "--", "--foo" });
    try addArg(allocator, &marked, &.{"bar"});
    try std.testing.expectEqualSlices([]const u8, &.{ "--wait", "bar", "--", "--foo" }, marked.items);
}

test "argvHelper: parseAndValidate reports unknown options and rejects bad goto" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();

    var parsed = try parseAndValidate(std.testing.allocator, &.{ "file.txt", "--unknown-switch" }, true, &output.writer);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("file.txt", parsed.positionals[0]);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "'unknown-switch'") != null);

    try std.testing.expectError(
        error.InvalidGotoArgument,
        parseAndValidate(std.testing.allocator, &.{ "--goto", "file:line" }, false, null),
    );
}
