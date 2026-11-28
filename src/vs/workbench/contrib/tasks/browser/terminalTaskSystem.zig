// Port of the process/shell launch portion of
// src/vs/workbench/contrib/tasks/browser/terminalTaskSystem.ts.
// Local processes use the same TerminalService launch configuration as native
// extension terminals. Variable resolution and the problem collector are
// owned by the task configuration/service; dependency graphs and reuse
// policy remain separate task-system work.
const std = @import("std");
const terminal_service = @import("../../terminal/browser/terminalService.zig");
const terminal = @import("../../../../platform/terminal/common/terminal.zig");
const profiles = @import("../../../../platform/terminal/common/terminalProfiles.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn launchConfig(a: Allocator, task: Value, default_shell: []const u8) !terminal_service.LaunchConfig {
    const execution = field(task, "execution");
    if (execution != .object) return error.UnsupportedTask;
    const options = field(execution, "options");
    var env: std.ArrayList(terminal.EnvVar) = .empty;
    const environment = field(options, "env");
    if (environment == .object) {
        for (environment.object.keys(), environment.object.values()) |key, value| {
            if (value == .string or value == .null) try env.append(a, .{ .key = key, .value = if (value == .string) value.string else null });
        }
    }
    var config: terminal_service.LaunchConfig = .{
        .name = string(task, "name") orelse return error.InvalidTask,
        .cwd = string(options, "cwd"),
        .env = env.items,
    };
    const args = field(execution, "args");
    if (string(execution, "process")) |process| {
        // ProcessExecution has an executable and exact argv, never a shell
        // wrapper or /usr/bin/env. TerminalService resolves PATH on each OS.
        config.shell = process;
        var argv: std.ArrayList([]const u8) = .empty;
        if (args == .array) for (args.array.items) |arg| {
            if (arg != .string) return error.InvalidTask;
            try argv.append(a, arg.string);
        };
        config.args = argv.items;
        return config;
    }
    const shell = string(options, "executable") orelse default_shell;
    config.shell = shell;
    const cmd = std.ascii.eqlIgnoreCase(profiles.shellName(shell), "cmd");
    const powershell = profiles.isPowerShell(shell);
    const quote_options = QuotingOptions.from(field(options, "shellQuoting"), cmd, powershell);
    const command = string(execution, "commandLine") orelse blk: {
        var line: std.ArrayList(u8) = .empty;
        const word = field(execution, "command");
        if (word == .null) return error.UnsupportedTask;
        if (word == .string and (args != .array or args.array.items.len == 0)) break :blk word.string;
        const command_quoted = try appendShellWord(a, &line, word, quote_options);
        var arg_quoted = false;
        if (args == .array) for (args.array.items) |arg| {
            try line.append(a, ' ');
            if (try appendShellWord(a, &line, arg, quote_options)) arg_quoted = true;
        };
        if (terminal.is_windows and cmd and command_quoted and arg_quoted) {
            try line.insert(a, 0, '"');
            try line.append(a, '"');
        } else if (terminal.is_windows and powershell and command_quoted) {
            try line.insertSlice(a, 0, "& ");
        }
        break :blk try line.toOwnedSlice(a);
    };
    var argv: std.ArrayList([]const u8) = .empty;
    const shell_args = field(options, "shellArgs");
    if (shell_args == .array) {
        for (shell_args.array.items) |arg| {
            if (arg != .string) return error.InvalidTask;
            try argv.append(a, arg.string);
        }
    } else if (cmd) {
        try argv.appendSlice(a, &.{ "/d", "/c" });
    } else if (powershell) {
        try argv.append(a, "-Command");
    } else {
        try argv.append(a, "-c");
    }
    const shell_name = profiles.shellName(shell);
    if (terminal.is_windows and !std.ascii.eqlIgnoreCase(shell_name, "bash") and !std.ascii.eqlIgnoreCase(shell_name, "zsh")) {
        // Upstream passes Windows-native shell argument lists as a raw
        // command line because these shells interpret the command themselves.
        try argv.append(a, command);
        config.raw_args = try std.mem.join(a, " ", argv.items);
        config.args = &.{};
    } else {
        try argv.append(a, command);
        config.args = argv.items;
    }
    return config;
}

const QuotingOptions = struct {
    strong: ?[]const u8 = null,
    weak: ?[]const u8 = null,
    escape: ?[]const u8 = null,
    escape_chars: []const u8 = " ",

    fn from(value: Value, cmd: bool, powershell: bool) QuotingOptions {
        if (value == .object) {
            const escape = field(value, "escape");
            return .{
                .strong = string(value, "strong"),
                .weak = string(value, "weak"),
                .escape = if (escape == .string) escape.string else string(escape, "escapeChar"),
                .escape_chars = string(escape, "charsToEscape") orelse " ",
            };
        }
        if (cmd) return .{ .strong = "\"" };
        return .{ .strong = "'", .weak = "\"", .escape = if (powershell) "`" else "\\", .escape_chars = if (powershell) " \"'()" else " \"'" };
    }

    fn needsQuotes(self: QuotingOptions, text: []const u8) bool {
        var quote: ?u8 = null;
        const strong = if (self.strong) |value| if (value.len == 1) value[0] else null else null;
        const weak = if (self.weak) |value| if (value.len == 1) value[0] else null else null;
        if (text.len >= 2 and (text[0] == strong or text[0] == weak) and text[0] == text[text.len - 1]) return false;
        for (text) |ch| {
            if (quote) |active| {
                if (ch == active) quote = null;
                continue;
            }
            if (ch == strong or ch == weak) {
                quote = ch;
            } else if (ch == ' ') return true;
        }
        return false;
    }
};

fn appendShellWord(a: Allocator, line: *std.ArrayList(u8), item: Value, options: QuotingOptions) !bool {
    const text = if (item == .string) item.string else string(item, "value") orelse return error.InvalidTask;
    const quoting = field(item, "quoting");
    if (item == .string and !options.needsQuotes(text)) {
        try line.appendSlice(a, text);
        return false;
    }
    const mode = if (quoting == .integer) quoting.integer else 2;
    const wrap = if (mode == 2) options.strong else if (mode == 3) options.weak else null;
    if (wrap) |mark| {
        try line.appendSlice(a, mark);
        try line.appendSlice(a, text);
        try line.appendSlice(a, mark);
        return true;
    }
    if (mode == 1) if (options.escape) |escape| {
        for (text) |ch| {
            if (std.mem.indexOfScalar(u8, options.escape_chars, ch) != null) try line.appendSlice(a, escape);
            try line.append(a, ch);
        }
        return true;
    };
    try line.appendSlice(a, text);
    return false;
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}
fn string(value: Value, key: []const u8) ?[]const u8 {
    const item = field(value, key);
    return if (item == .string) item.string else null;
}

test "TerminalTaskSystem: ProcessExecution preserves arguments, environment and cwd" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const task = try std.json.parseFromSliceLeaky(Value, a,
        \\{"name":"Build","execution":{"process":"zig","args":["build","a b"],"options":{"cwd":"/work","env":{"MODE":"test"}}}}
    , .{});
    const launch = try launchConfig(a, task, "/bin/sh");
    try std.testing.expectEqualStrings("zig", launch.shell.?);
    try std.testing.expectEqual(@as(usize, 2), launch.args.?.len);
    try std.testing.expectEqualStrings("build", launch.args.?[0]);
    try std.testing.expectEqualStrings("a b", launch.args.?[1]);
    try std.testing.expectEqualStrings("/work", launch.cwd.?);
    try std.testing.expectEqualStrings("test", launch.env[0].value.?);
}

test "TerminalTaskSystem: shell command line and structured arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const task = try std.json.parseFromSliceLeaky(Value, a,
        \\{"name":"Run","execution":{"command":"printf","args":["two words",{"value":"another word","quoting":1}]}}
    , .{});
    const launch = try launchConfig(a, task, "/bin/bash");
    try std.testing.expectEqualStrings("-c", launch.args.?[0]);
    try std.testing.expectEqualStrings("printf 'two words' another\\ word", launch.args.?[1]);
}
