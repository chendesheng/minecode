// Port of the process/shell launch portion of
// src/vs/workbench/contrib/tasks/browser/terminalTaskSystem.ts.
// Local processes use the same TerminalService launch configuration as native
// extension terminals. Workspace/env/user-home variables are resolved at the
// terminal boundary; ${input:} and ${config:} are resolved by the task service,
// while contributed variable resolvers and terminal reuse policy remain open.
const std = @import("std");
const terminal_service = @import("../../terminal/browser/terminalService.zig");
const terminal = @import("../../../../platform/terminal/common/terminal.zig");
const profiles = @import("../../../../platform/terminal/common/terminalProfiles.zig");
const configuration_variables = @import("../../../../platform/configuration/common/configurationVariables.zig");
const tasks = @import("../common/tasks.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

fn envValue(a: Allocator, name: []const u8) !?[]const u8 {
    const key = try a.dupeSentinel(u8, name, 0);
    defer a.free(key);
    const raw = std.c.getenv(key.ptr) orelse return null;
    return try a.dupe(u8, std.mem.span(raw));
}

/// Resolves the workspace/env/user-home variable subset at the terminal
/// boundary. Unknown variables are preserved verbatim so the shell/task
/// service can report them rather than silently receiving an empty value.
fn resolveText(a: Allocator, text: []const u8, folder_path: ?[]const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '$') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var offset: usize = 0;
    while (offset < text.len) {
        const parsed = configuration_variables.parseConfigurationVariable(text, offset) orelse {
            try out.append(a, text[offset]);
            offset += 1;
            continue;
        };
        const variable = parsed.replacement;
        var replacement: ?[]const u8 = null;
        if (std.mem.eql(u8, variable.name, "workspaceFolder") or std.mem.eql(u8, variable.name, "cwd")) {
            replacement = folder_path;
        } else if (std.mem.eql(u8, variable.name, "workspaceFolderBasename") or std.mem.eql(u8, variable.name, "workspaceRootFolderName")) {
            if (folder_path) |path| replacement = std.fs.path.basename(path);
        } else if (std.mem.eql(u8, variable.name, "pathSeparator") or std.mem.eql(u8, variable.name, "/")) {
            replacement = std.fs.path.sep_str;
        } else if (std.mem.eql(u8, variable.name, "userHome")) {
            replacement = (try envValue(a, "HOME")) orelse (try envValue(a, "USERPROFILE"));
        } else if (std.mem.eql(u8, variable.name, "env")) {
            if (variable.arg) |name| replacement = try envValue(a, name);
        }
        if (replacement) |value| {
            try out.appendSlice(a, value);
            if (std.mem.eql(u8, variable.name, "userHome") or std.mem.eql(u8, variable.name, "env")) a.free(value);
        } else {
            try out.appendSlice(a, variable.id);
        }
        offset = parsed.end + 1;
    }
    return out.toOwnedSlice(a);
}

fn resolvedString(a: Allocator, value: Value, key: []const u8, folder_path: ?[]const u8) !?[]const u8 {
    const text = string(value, key) orelse return null;
    return try resolveText(a, text, folder_path);
}

/// Human-readable command line used by `presentation.echo` in the terminal.
pub fn commandDisplay(a: Allocator, task: Value) !?[]const u8 {
    const typed = tasks.Task.fromJson(a, task) catch return null;
    var line: std.ArrayList(u8) = .empty;
    switch (typed.execution) {
        .process => |execution| {
            try line.appendSlice(a, execution.process);
            for (execution.args) |arg| {
                if (arg != .string) continue;
                try line.append(a, ' ');
                try line.appendSlice(a, arg.string);
            }
        },
        .shell => |execution| {
            if (execution.command_line) |command_line| {
                try line.appendSlice(a, command_line);
            } else {
                const command = if (execution.command_value == .string) execution.command_value.string else tasks.string(execution.command_value, "value") orelse "";
                try line.appendSlice(a, command);
                for (execution.args) |arg| {
                    if (arg != .string) continue;
                    try line.append(a, ' ');
                    try line.appendSlice(a, arg.string);
                }
            }
        },
        else => return null,
    }
    return line.items;
}

pub fn launchConfig(a: Allocator, task: Value, default_shell: []const u8) !terminal_service.LaunchConfig {
    const typed = try tasks.Task.fromJson(a, task);
    const folder_path = typed.source.scope_path orelse workspaceFolder(task);
    const execution_options = switch (typed.execution) {
        .process => |execution| execution.options,
        .shell => |execution| execution.options,
        else => return error.UnsupportedTask,
    };
    var env: std.ArrayList(terminal.EnvVar) = .empty;
    for (execution_options.env) |entry| try env.append(a, .{
        .key = entry.key,
        .value = if (entry.value) |value| try resolveText(a, value, folder_path) else null,
    });
    var config: terminal_service.LaunchConfig = .{
        .name = typed.name,
        .cwd = if (execution_options.cwd) |cwd| try resolveText(a, cwd, folder_path) else null,
        .env = env.items,
    };
    switch (typed.execution) {
        .process => |execution| {
            // ProcessExecution has an executable and exact argv, never a shell
            // wrapper or /usr/bin/env. TerminalService resolves PATH on each OS.
            config.shell = try resolveText(a, execution.process, folder_path);
            var argv: std.ArrayList([]const u8) = .empty;
            for (execution.args) |arg| {
                if (arg != .string) return error.InvalidTask;
                try argv.append(a, try resolveText(a, arg.string, folder_path));
            }
            config.args = argv.items;
            return config;
        },
        .shell => |execution| {
            const shell = if (execution.options.executable) |executable| try resolveText(a, executable, folder_path) else default_shell;
            config.shell = shell;
            const cmd = std.ascii.eqlIgnoreCase(profiles.shellName(shell), "cmd");
            const powershell = profiles.isPowerShell(shell);
            const quote_options = QuotingOptions.from(if (execution.options.shell_quoting) |value| value else .null, cmd, powershell);
            const command = if (execution.command_line) |line| try resolveText(a, line, folder_path) else blk: {
                var line: std.ArrayList(u8) = .empty;
                const word = execution.command_value;
                if (word == .null) return error.UnsupportedTask;
                if (word == .string and execution.args.len == 0) break :blk try resolveText(a, word.string, folder_path);
                const command_quoted = try appendShellWordResolved(a, &line, word, quote_options, folder_path);
                var arg_quoted = false;
                for (execution.args) |arg| {
                    try line.append(a, ' ');
                    if (try appendShellWordResolved(a, &line, arg, quote_options, folder_path)) arg_quoted = true;
                }
                if (terminal.is_windows and cmd and command_quoted and arg_quoted) {
                    try line.insert(a, 0, '"');
                    try line.append(a, '"');
                } else if (terminal.is_windows and powershell and command_quoted) {
                    try line.insertSlice(a, 0, "& ");
                }
                break :blk try line.toOwnedSlice(a);
            };
            var argv: std.ArrayList([]const u8) = .empty;
            for (execution.options.shell_args) |arg| {
                if (arg != .string) return error.InvalidTask;
                try argv.append(a, try resolveText(a, arg.string, folder_path));
            }
            if (!execution.options.has_shell_args) {
                if (cmd) {
                    try argv.appendSlice(a, &.{ "/d", "/c" });
                } else if (powershell) {
                    try argv.appendSlice(a, &.{"-c"});
                } else {
                    try argv.appendSlice(a, &.{"-c"});
                }
            }
            try argv.append(a, command);
            config.args = argv.items;
            return config;
        },
        else => unreachable,
    }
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

fn appendShellWordResolved(a: Allocator, line: *std.ArrayList(u8), item: Value, options: QuotingOptions, folder_path: ?[]const u8) !bool {
    if (item == .string) return appendShellWord(a, line, .{ .string = try resolveText(a, item.string, folder_path) }, options);
    if (item == .object) {
        const value = string(item, "value") orelse return error.InvalidTask;
        var copy: std.json.ObjectMap = .empty;
        for (item.object.keys(), item.object.values()) |key, entry| try copy.put(a, key, entry);
        try copy.put(a, "value", .{ .string = try resolveText(a, value, folder_path) });
        return appendShellWord(a, line, .{ .object = copy }, options);
    }
    return error.InvalidTask;
}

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

fn workspaceFolder(task: Value) ?[]const u8 {
    const scope = field(field(task, "source"), "scope");
    if (scope == .string) return scope.string;
    if (scope == .object) return string(scope, "path");
    return null;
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

test "TerminalTaskSystem: workspace and env variables resolve; unknown variables remain literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const task = try std.json.parseFromSliceLeaky(Value, a,
        \\{"name":"Vars","source":{"scope":{"scheme":"file","path":"/workspace"}},
        \\ "execution":{"command":"echo ${workspaceFolder} ${env:PATH} ${input:name}","options":{"cwd":"${workspaceFolder}/sub"}}}
    , .{});
    const launch = try launchConfig(a, task, "/bin/sh");
    try std.testing.expectEqualStrings("/workspace/sub", launch.cwd.?);
    try std.testing.expectEqual(@as(usize, 2), launch.args.?.len);
    try std.testing.expect(std.mem.indexOf(u8, launch.args.?[1], "/workspace") != null);
    try std.testing.expect(std.mem.indexOf(u8, launch.args.?[1], "${input:name}") != null);
    const path: []const u8 = if (std.c.getenv("PATH")) |raw| std.mem.span(raw) else "";
    if (path.len > 0) try std.testing.expect(std.mem.indexOf(u8, launch.args.?[1], path) != null);
}
