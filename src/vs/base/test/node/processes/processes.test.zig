// Windows spawn-boundary regression supplement to
// `src/vs/base/test/node/processes/processes.test.ts`. Zig supplies process
// creation rather than Node; the unrelated pipe must not be inherited.
const std = @import("std");
const builtin = @import("builtin");
const windows = std.os.windows;

extern "kernel32" fn CreatePipe(*windows.HANDLE, *windows.HANDLE, *const windows.SECURITY_ATTRIBUTES, windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn PeekNamedPipe(windows.HANDLE, ?*anyopaque, windows.DWORD, ?*windows.DWORD, ?*windows.DWORD, ?*windows.DWORD) callconv(.winapi) windows.BOOL;

fn checkInheritance(explicit: bool, stdio: std.process.SpawnOptions.StdIo) !void {
    const io = std.testing.io;
    var reader: windows.HANDLE = undefined;
    var writer: windows.HANDLE = undefined;
    const attributes: windows.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(windows.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = .TRUE,
    };
    try std.testing.expect(CreatePipe(&reader, &writer, &attributes, 0).toBool());
    defer windows.CloseHandle(reader);
    var writer_open = true;
    defer if (writer_open) windows.CloseHandle(writer);
    const file: std.Io.File = .{ .handle = writer, .flags = .{ .nonblocking = false } };

    // A suspended child cannot exit before the assertion and needs no timing
    // or sleeps. PeekNamedPipe never blocks, even if the regression returns.
    var child = try std.process.spawn(io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "exit" },
        .stdin = stdio,
        .stdout = stdio,
        .stderr = stdio,
        .inherit_files = if (explicit) &.{file} else &.{},
        .start_suspended = true,
        .create_no_window = true,
    });
    defer child.kill(io);
    windows.CloseHandle(writer);
    writer_open = false;

    const open = PeekNamedPipe(reader, null, 0, null, null, null).toBool();
    if (explicit) {
        try std.testing.expect(open);
    } else {
        const err = windows.GetLastError();
        try std.testing.expect(!open);
        try std.testing.expectEqual(windows.Win32Error.BROKEN_PIPE, err);
    }
}

test "processes: Windows spawn excludes unrelated inheritable pipes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try checkInheritance(false, .ignore);
}

test "processes: Windows spawn retains explicitly inherited files" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try checkInheritance(true, .ignore);
}

test "processes: Windows spawn with no handles does not inherit pipes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try checkInheritance(false, .close);
}

test "processes: Windows spawn preserves inherited standard handles only" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try checkInheritance(false, .inherit);
}

test "processes: Windows spawn preserves redirected standard output" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const result = try std.process.run(a, std.testing.io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "echo spawn-ok" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualStrings("spawn-ok", std.mem.trim(u8, result.stdout, "\r\n "));
}

test "processes: Windows spawn preserves output redirected to a file" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(io, "stdout.txt", .{});
    defer output.close(io);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "echo spawn-file-ok" },
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.kill(io);
    try std.testing.expect((try child.wait(io)).success());
    const bytes = try tmp.dir.readFileAlloc(io, "stdout.txt", a, .limited(1024));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("spawn-file-ok", std.mem.trim(u8, bytes, "\r\n "));
}
