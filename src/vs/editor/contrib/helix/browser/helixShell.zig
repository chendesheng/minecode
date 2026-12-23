// Native process boundary for Helix helix-term/src/commands.rs shell_impl.
// Keep selected text out of the shell command. Drain both output streams
// while writing stdin, including when the child closes its input early.
const std = @import("std");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const windows = @import("builtin").os.tag == .windows;

pub fn run(a: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, command: []const u8, input: ?[]const u8) !std.process.RunResult {
    return dispatch.workerCall(io, runProcess, .{ a, dispatch.backingIo(io), cwd, command, input });
}

fn writeInput(io: std.Io, file: std.Io.File, input: []const u8) void {
    defer file.close(io);
    file.writeStreamingAll(io, input) catch {};
}

fn runProcess(a: std.mem.Allocator, io: std.Io, cwd: ?[]const u8, command: []const u8, input: ?[]const u8) !std.process.RunResult {
    var child = try std.process.spawn(io, .{
        .argv = if (windows) &.{ "cmd.exe", "/D", "/S", "/C", command } else &.{ "/bin/sh", "-c", command },
        .cwd = if (cwd) |path| .{ .path = path } else .inherit,
        .stdin = if (input != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    defer child.kill(io);
    var writer: ?std.Io.Future(void) = null;
    if (input) |data| {
        writer = try io.concurrent(writeInput, .{ io, child.stdin.?, data });
        child.stdin = null;
    }
    defer if (writer) |*task| task.cancel(io);
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(a, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (reader.fill(4096, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    try reader.checkAnyError();
    const term = try child.wait(io);
    const stdout = try reader.toOwnedSlice(0);
    errdefer a.free(stdout);
    return .{ .term = term, .stdout = stdout, .stderr = try reader.toOwnedSlice(1) };
}
