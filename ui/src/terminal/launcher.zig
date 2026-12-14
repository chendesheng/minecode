//! Platform terminal launcher for opening a new independent terminal window
//! running the current executable on a target path.

const std = @import("std");
const builtin = @import("builtin");

pub fn openFileInNewTerminal(a: std.mem.Allocator, io: std.Io, path: []const u8) !void {
    const exe = try std.process.executablePathAlloc(io, a);
    defer a.free(exe);
    const apple = "on run argv\ntell application \"Terminal\"\ndo script (\"exec \" & quoted form of (item 1 of argv) & \" \" & quoted form of (item 2 of argv))\nactivate\nend tell\nend run";
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "/usr/bin/osascript", "-e", apple, "--", exe, path },
        .windows => &.{ "conhost.exe", exe, path },
        .linux => &.{ "x-terminal-emulator", "-e", exe, path },
        else => return error.TerminalLauncherUnavailable,
    };
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    if (builtin.os.tag == .macos) {
        const status = try child.wait(io);
        if (status != .exited or status.exited != 0) return error.TerminalLaunchFailed;
    } else {
        const waiter = std.Thread.spawn(.{}, waitForTerminal, .{child}) catch |err| {
            child.kill(io);
            return err;
        };
        waiter.detach();
    }
}

fn waitForTerminal(process: std.process.Child) void {
    var child = process;
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    _ = child.wait(threaded.io()) catch {};
}
