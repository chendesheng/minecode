// Windows implementation of the upstream node-pty boundary. Native ConPTY
// worker threads signal the owner's window dispatcher; reads/writes on the
// Zig window thread are non-blocking queue operations.
const std = @import("std");
const pty = @import("pty.zig");
const Allocator = std.mem.Allocator;
const windows = std.os.windows;

const WideEnv = extern struct { key: [*:0]const u16, value: ?[*:0]const u16 };
const Ready = *const fn (*anyopaque) callconv(.c) void;
extern fn minecode_conpty_spawn([*:0]const u16, [*:0]u16, ?[*:0]const u16, [*]const WideEnv, usize, windows.BOOL, u16, u16, *u32) ?*anyopaque;
extern fn minecode_conpty_destroy(*anyopaque) void;
extern fn minecode_conpty_terminate(*anyopaque) void;
extern fn minecode_conpty_ready(*anyopaque, ?Ready, ?*anyopaque) void;
extern fn minecode_conpty_read(*anyopaque, [*]u8, usize) usize;
extern fn minecode_conpty_write(*anyopaque, [*]const u8, usize) windows.BOOL;
extern fn minecode_conpty_resize(*anyopaque, u16, u16) windows.BOOL;
extern fn minecode_conpty_wait(*anyopaque, u32) windows.BOOL;
extern fn minecode_conpty_exit_code(*anyopaque) u32;

pub const WindowsPtyProcess = struct {
    state: *anyopaque,
    pid: u32,
    exit: ?pty.Exit = null,

    pub fn spawn(allocator: Allocator, options: pty.SpawnOptions) !WindowsPtyProcess {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const executable = try std.unicode.utf8ToUtf16LeAllocZ(a, options.executable);
        const cwd = if (options.cwd) |path| try std.unicode.utf8ToUtf16LeAllocZ(a, path) else null;
        const env = try a.alloc(WideEnv, options.env.len);
        for (options.env, env) |value, *wide| wide.* = .{
            .key = (try std.unicode.utf8ToUtf16LeAllocZ(a, value.key)).ptr,
            .value = if (value.value) |text| (try std.unicode.utf8ToUtf16LeAllocZ(a, text)).ptr else null,
        };
        var command: std.ArrayList(u8) = .empty;
        try appendArgument(a, &command, options.executable);
        if (options.raw_args) |args| {
            try command.append(a, ' ');
            try command.appendSlice(a, args);
        } else for (options.args) |arg| {
            try command.append(a, ' ');
            try appendArgument(a, &command, arg);
        }
        const command_line = try std.unicode.utf8ToUtf16LeAllocZ(a, command.items);
        var pid: u32 = 0;
        const state = minecode_conpty_spawn(executable.ptr, command_line.ptr, if (cwd) |path| path.ptr else null, env.ptr, env.len, if (options.inherit_env) .TRUE else .FALSE, options.cols, options.rows, &pid) orelse return error.PtyOpenFailed;
        return .{ .state = state, .pid = pid };
    }

    pub fn attachReady(self: *WindowsPtyProcess, context: *anyopaque, callback: Ready) void {
        minecode_conpty_ready(self.state, callback, context);
    }

    pub fn detachReady(self: *WindowsPtyProcess) void {
        minecode_conpty_ready(self.state, null, null);
    }

    pub fn deinit(self: *WindowsPtyProcess) void {
        minecode_conpty_destroy(self.state);
        self.* = undefined;
    }

    /// Wakes the ConPTY worker and terminates the child without freeing the
    /// context, so the host can join its reader thread before `deinit`.
    pub fn terminate(self: *WindowsPtyProcess) void {
        minecode_conpty_terminate(self.state);
    }

    pub fn isRunning(self: *const WindowsPtyProcess) bool {
        return self.exit == null and !self.waitForExit(0);
    }

    pub fn fd(_: *const WindowsPtyProcess) ?std.posix.fd_t {
        return null;
    }

    pub fn read(self: *WindowsPtyProcess, buffer: []u8) !usize {
        return minecode_conpty_read(self.state, buffer.ptr, buffer.len);
    }

    pub fn write(self: *WindowsPtyProcess, bytes: []const u8) !void {
        if (self.exit != null or bytes.len == 0) return;
        if (minecode_conpty_write(self.state, bytes.ptr, bytes.len) == .FALSE) return error.WriteFailed;
    }

    // The native writer drains its own blocking pipe queue.
    pub fn hasPendingWrite(_: *const WindowsPtyProcess) bool {
        return false;
    }
    pub fn flush(_: *WindowsPtyProcess) !void {}

    pub fn resize(self: *WindowsPtyProcess, cols: u16, rows: u16) !void {
        if (minecode_conpty_resize(self.state, cols, rows) == .FALSE) return error.WriteFailed;
    }

    /// ConPTY exposes only cell dimensions; pixel extents are a POSIX
    /// TIOCGWINSZ feature and are ignored here.
    pub fn resizeWithPixels(self: *WindowsPtyProcess, cols: u16, rows: u16, _: u16, _: u16) !void {
        return self.resize(cols, rows);
    }

    pub fn waitForExit(self: *const WindowsPtyProcess, timeout_ms: i32) bool {
        const timeout: u32 = if (timeout_ms < 0) std.math.maxInt(u32) else @intCast(timeout_ms);
        return minecode_conpty_wait(self.state, timeout) != .FALSE;
    }

    pub fn reap(self: *WindowsPtyProcess) pty.Exit {
        if (self.exit == null) self.exit = .{ .code = @bitCast(minecode_conpty_exit_code(self.state)) };
        return self.exit.?;
    }

    pub fn closeMaster(_: *WindowsPtyProcess) void {}
};

/// CommandLineToArgvW/CRT quoting: quote each argument and double backslashes
/// before a quote or the closing quote. Shell strings remain a separate
/// Windows-only launch-config path.
fn appendArgument(a: Allocator, command: *std.ArrayList(u8), arg: []const u8) !void {
    // Match Windows argv serialization: only quote when necessary. In
    // particular, cmd.exe recognizes bare /d, /q and /c as switches, not
    // quoted command tokens.
    if (arg.len != 0 and std.mem.indexOfAny(u8, arg, " \t\"") == null) {
        try command.appendSlice(a, arg);
        return;
    }
    try command.append(a, '"');
    var slashes: usize = 0;
    for (arg) |byte| {
        if (byte == '\\') {
            slashes += 1;
            continue;
        }
        const count = if (byte == '"') slashes * 2 + 1 else slashes;
        try command.appendNTimes(a, '\\', count);
        slashes = 0;
        try command.append(a, byte);
    }
    try command.appendNTimes(a, '\\', slashes * 2);
    try command.append(a, '"');
}

test "ConPTY: command-line quoting preserves spaces, quotes and trailing backslashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var command: std.ArrayList(u8) = .empty;
    try appendArgument(a, &command, "C:\\Program Files\\cmd.exe");
    try std.testing.expectEqualStrings("\"C:\\Program Files\\cmd.exe\"", command.items);
    command.clearRetainingCapacity();
    try appendArgument(a, &command, "a\\\"b\\");
    try std.testing.expectEqualStrings("\"a\\\\\\\"b\\\\\"", command.items);
    command.clearRetainingCapacity();
    try appendArgument(a, &command, "/d");
    try command.append(a, ' ');
    try appendArgument(a, &command, "/c");
    try command.append(a, ' ');
    try appendArgument(a, &command, "echo fixture-task & exit /b 7");
    try std.testing.expectEqualStrings("/d /c \"echo fixture-task & exit /b 7\"", command.items);
}

test "ConPTY: native shell receives environment and input and reports exit" {
    if (comptime @import("builtin").os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const shell = if (std.c.getenv("COMSPEC")) |value| std.mem.span(value) else "C:\\Windows\\System32\\cmd.exe";
    var process = try WindowsPtyProcess.spawn(a, .{
        .executable = shell,
        .args = &.{ "/d", "/q" },
        .env = &.{.{ .key = "MINECODE_CONPTY_TEST", .value = "native-shell" }},
    });
    defer process.deinit();
    try process.resize(100, 40);
    try process.write("echo %MINECODE_CONPTY_TEST% & exit /b 7\r");
    try std.testing.expect(process.waitForExit(10000));
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(a);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const count = try process.read(&buffer);
        if (count == 0) break;
        try output.appendSlice(a, buffer[0..count]);
    }
    try std.testing.expect(std.mem.indexOf(u8, output.items, "native-shell") != null);
    try std.testing.expectEqual(@as(?i32, 7), process.reap().code);
}
