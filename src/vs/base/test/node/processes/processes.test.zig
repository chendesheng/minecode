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
    var child = try processes.spawn(io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "exit" },
        .stdin = stdio,
        .stdout = stdio,
        .stderr = stdio,
        .inherit_files = if (explicit) &.{file} else &.{},
        .start_suspended = true,
        .create_no_window = true,
    });
    defer child.killAndWait(io);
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

test "processes: Windows command timeout cancels pending pipe reads" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.Timeout, std.process.run(a, io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "ping.exe", "-n", "11", "127.0.0.1" },
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(300), .clock = .awake } },
    }));
    const elapsed = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started;
    try std.testing.expect(elapsed < 5_000);
}

test "processes: Windows spawn preserves output redirected to a file" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(io, "stdout.txt", .{});
    defer output.close(io);
    var child = try processes.spawn(io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "echo spawn-file-ok" },
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.killAndWait(io);
    try std.testing.expect((try child.wait(io)).success());
    const bytes = try tmp.dir.readFileAlloc(io, "stdout.txt", a, .limited(1024));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("spawn-file-ok", std.mem.trim(u8, bytes, "\r\n "));
}

const processes = @import("../../../node/processes.zig");
const ProcessIds = extern struct {
    assigned: u32,
    count: u32,
    ids: [16]usize,
};

extern "kernel32" fn QueryInformationJobObject(windows.HANDLE, u32, *ProcessIds, u32, ?*u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn OpenProcess(u32, windows.BOOL, u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn WaitForSingleObject(windows.HANDLE, u32) callconv(.winapi) u32;

test "processes: cancelling an owned Windows child terminates its descendants" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    // cmd -> cmd -> ping. All three stay alive until cancellation. Even a
    // broken implementation leaves only a bounded loopback ping behind.
    var child = try processes.spawn(io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "cmd.exe", "/d", "/c", "ping.exe", "-n", "31", "127.0.0.1" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer child.killAndWait(io);
    var members: ProcessIds = undefined;
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
    while (true) {
        const job_object_basic_process_id_list = 3;
        try std.testing.expect(QueryInformationJobObject(child.job.?, job_object_basic_process_id_list, &members, @sizeOf(ProcessIds), null).toBool());
        if (members.count >= 3) break;
        if (std.Io.Clock.awake.now(io).compare(.gte, deadline)) return error.DescendantsDidNotStart;
        try io.sleep(.fromMilliseconds(10), .awake);
    }

    var handles: std.ArrayList(windows.HANDLE) = .empty;
    defer {
        for (handles.items) |handle| windows.CloseHandle(handle);
        handles.deinit(std.testing.allocator);
    }
    try handles.ensureTotalCapacity(std.testing.allocator, members.count);
    for (members.ids[0..members.count]) |pid| {
        const synchronize = 0x00100000;
        const handle = OpenProcess(synchronize, .FALSE, @intCast(pid)) orelse return error.OpenProcessFailed;
        handles.appendAssumeCapacity(handle);
        try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(handle, 0)); // WAIT_TIMEOUT
    }
    try std.testing.expect(child.kill()); // Git's non-reaping cancellation path.
    for (handles.items) |handle| try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(handle, 5000));
    try std.testing.expect(!(try child.wait(io)).success());
    try std.testing.expect(!child.kill());
}
